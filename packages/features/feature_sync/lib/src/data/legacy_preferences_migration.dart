import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'legacy_backup_validation.dart';
import 'prefs_sync_slice.dart';
import 'sync_models.dart';

/// 冻结的旧版偏好协议适配器，逐字段校验并保留目标端未涉及的设置。
abstract final class LegacyPreferencesMigration {
  /// 将旧版扁平偏好按实际命名空间合并；未出现的字段不得覆盖新版设置。
  static List<Map<String, Object?>> convert(
    Map<String, Object?> values,
    List<PortablePrefEntry> localPrefs,
    int updatedAtMs,
    String device, {
    List<LegacyPreferenceMigrationContribution> contributions = const [],
  }) {
    const appearance = {
      'konata_v2_theme_mode': 'themeMode',
      'konata_v2_window_material': 'windowMaterial',
      'konata_v2_ambient_canvas_enabled': 'ambientBackdropEnabled',
    };
    const network = {
      'konata_v2_tmdb_backup_api': 'tmdbBackupApiBase',
      'konata_v2_tmdb_backup_image': 'tmdbBackupImageBase',
      'konata_v2_bangumi_backup_api': 'bangumiBackupApiBase',
      'konata_v2_bangumi_backup_image': 'bangumiBackupImageBase',
      'konata_v2_fanart_backup_api': 'fanartBackupApiBase',
      'konata_v2_fanart_backup_image': 'fanartBackupImageBase',
      'konata_v2_proxy_mode': 'proxyMode',
      'konata_v2_proxy_url': 'proxyUrl',
    };
    const playbackKey = 'konata.playback.preferences.v1';
    final flatContributions = contributions
        .where((item) => item.section == LegacyPreferenceSection.flat)
        .toList();
    final namespaces = {
      'feature_settings.appearance',
      'feature_settings.network',
    };
    final claimedKeys = <String>{
      ...appearance.keys,
      ...network.keys,
      playbackKey,
    };
    for (final item in flatContributions) {
      if (item.schemaVersion < 1 ||
          !const PrefsSyncSlice.unbound().isNamespaceAllowed(item.namespace) ||
          !namespaces.add(item.namespace) ||
          item.keys.isEmpty ||
          item.keys.any(claimedKeys.contains)) {
        failLegacyBackup('旧偏好迁移声明冲突或不合法：${item.namespace}');
      }
    }
    final contributedKeys = {
      for (final item in flatContributions) ...item.keys,
    };
    for (final entry in values.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key == playbackKey) {
        if (value is! String) failLegacyBackup('旧播放偏好必须是 JSON 字符串');
        continue;
      }
      if (contributedKeys.contains(key)) continue;
      if (!appearance.containsKey(key) && !network.containsKey(key)) {
        failLegacyBackup('旧偏好含未映射项目：$key');
      }
      final valid = switch (key) {
        'konata_v2_theme_mode' => {'dark', 'light', 'system'}.contains(value),
        'konata_v2_window_material' => {
          'acrylic',
          'mica',
          'tabbed',
        }.contains(value),
        'konata_v2_proxy_mode' => ProxyMode.values.any(
          (mode) => mode.name == value,
        ),
        _ =>
          network.containsKey(key)
              ? value is String &&
                    _safeLegacyNetworkUrl(
                          value,
                          proxy: key == 'konata_v2_proxy_url',
                        ) !=
                        null
              : value is bool,
      };
      if (!valid) failLegacyBackup('旧偏好字段类型或值不合法：$key');
    }

    final entries = <Map<String, Object?>>[];
    void addDomain(
      String namespace,
      Map<String, String> mapping,
      Map<String, Object?> defaults,
    ) {
      final imported = <String, Object?>{
        for (final key in mapping.keys)
          if (values.containsKey(key)) mapping[key]!: values[key],
      };
      if (imported.isEmpty) return;
      final previous = localPrefs
          .where((entry) => entry.namespace == namespace)
          .firstOrNull;
      if (previous != null && previous.schemaVersion != 1) {
        failLegacyBackup('新版偏好结构版本未知，无法安全迁移 $namespace');
      }
      final merged = <String, Object?>{
        ...defaults,
        ...?previous?.payload,
        ...imported,
      };
      if (namespace == 'feature_settings.network') {
        for (final key in imported.keys) {
          if (key == 'proxyMode') continue;
          final normalized = _safeLegacyNetworkUrl(
            imported[key] as String,
            proxy: key == 'proxyUrl',
          )!;
          final retired = switch (key) {
            'bangumiBackupApiBase' =>
              KonataNetworkConfig.retiredBangumiBackupApiBases,
            'bangumiBackupImageBase' =>
              KonataNetworkConfig.retiredBangumiBackupImageBases,
            _ => const <String>{},
          };
          merged[key] =
              retired.contains(normalized.replaceAll(RegExp(r'/+$'), ''))
              ? (key == 'bangumiBackupApiBase'
                    ? KonataNetworkConfig.defaultBangumiBackupApiBase
                    : KonataNetworkConfig.defaultBangumiBackupImageBase)
              : normalized;
        }
        if (merged['proxyMode'] == 'custom' &&
            (merged['proxyUrl'] is! String ||
                (_safeLegacyNetworkUrl(
                          merged['proxyUrl'] as String,
                          proxy: true,
                        ) ??
                        '')
                    .isEmpty)) {
          failLegacyBackup('旧版自定义代理缺少有效地址');
        }
      }
      // 禁止把本机敏感或不可移植字段带入迁移后的归档，也不能静默丢弃它们。
      if (SyncSanitizer.canonicalJsonEncode(
            PrefsSyncSlice.sanitizePayloadMap(merged),
          ) !=
          SyncSanitizer.canonicalJsonEncode(merged)) {
        failLegacyBackup('目标偏好含不可移植字段，无法安全合并 $namespace');
      }
      entries.add({
        'namespace': namespace,
        'schemaVersion': 1,
        'payload': merged,
        'updatedAtMs': updatedAtMs,
        'sourceDeviceId': device,
      });
    }

    addDomain('feature_settings.appearance', appearance, {
      'themeMode': 'dark',
      'windowMaterial': 'acrylic',
      'ambientBackdropEnabled': false,
    });
    for (final item in flatContributions) {
      final owned = <String, Object?>{
        for (final key in item.keys)
          if (values.containsKey(key)) key: values[key],
      };
      if (owned.isEmpty) continue;
      final previous = localPrefs
          .where((entry) => entry.namespace == item.namespace)
          .firstOrNull;
      final merged = item.migrate(
        owned,
        previous?.payload,
        previous?.schemaVersion,
      );
      if (merged == null) continue;
      if (item.syncPolicy != SyncPolicy.portable ||
          SyncSanitizer.canonicalJsonEncode(
                PrefsSyncSlice.sanitizePayloadMap(merged),
              ) !=
              SyncSanitizer.canonicalJsonEncode(merged)) {
        failLegacyBackup('目标偏好含不可移植字段，无法安全合并 ${item.namespace}');
      }
      entries.add({
        'namespace': item.namespace,
        'schemaVersion': item.schemaVersion,
        'payload': merged,
        'updatedAtMs': updatedAtMs,
        'sourceDeviceId': device,
      });
    }
    addDomain('feature_settings.network', network, {
      'tmdbBackupApiBase': '',
      'tmdbBackupImageBase': '',
      'bangumiBackupApiBase': '',
      'bangumiBackupImageBase': '',
      'fanartBackupApiBase': '',
      'fanartBackupImageBase': '',
      'proxyMode': 'system',
      'proxyUrl': '',
    });
    final rawPlayback = values[playbackKey];
    if (rawPlayback is String) {
      entries.addAll(
        _convertPlaybackPreferences(
          rawPlayback,
          localPrefs,
          updatedAtMs,
          device,
        ),
      );
    }
    return entries;
  }

  /// 旧播放 JSON 只迁移已验证的跨设备语义，本机权限及设备选择不导入。
  static List<Map<String, Object?>> _convertPlaybackPreferences(
    String raw,
    List<PortablePrefEntry> localPrefs,
    int updatedAtMs,
    String device,
  ) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      failLegacyBackup('旧播放偏好 JSON 损坏');
    }
    final old = requireLegacyBackupObject(decoded, '旧播放偏好');
    final video = <String, Object?>{};
    final audio = <String, Object?>{};
    final lyrics = <String, Object?>{};
    final quality = <String, Object?>{};
    const boolVideo = {
      'autoNextEpisode': 'autoPlayNextEpisode',
      'autoSkipChapter': 'autoSkipChapters',
      'autoEnterPip': 'autoEnterPip',
    };
    const boolLyrics = {
      'lyricSourceNeteaseEnabled': 'neteaseEnabled',
      'lyricSourceAmllEnabled': 'amllEnabled',
      'lyricSourceLrclibEnabled': 'lrclibEnabled',
      'showLyricRomaji': 'showRomaji',
    };
    const ignoredBool = {
      'promptChapterSkip',
      'videoFloatingMiniEnabled',
      'bitstreamPassthrough',
      'androidBitPerfectUsb',
      'skipFoobarBeefwebPrompt',
      'qqLyricDisclaimerAccepted',
      'exclusiveAudioOutput',
    };
    const ignoredString = {
      'preferredRelayKindKey',
      'audioDevice',
      'outputPipelineMode',
    };
    for (final entry in old.entries) {
      final key = entry.key;
      final value = entry.value;
      void require(bool valid) {
        if (!valid) failLegacyBackup('旧播放偏好字段类型或值不合法：$key');
      }

      if (boolVideo.containsKey(key)) {
        require(value is bool);
        video[boolVideo[key]!] = value;
      } else if (boolLyrics.containsKey(key)) {
        require(value is bool);
        lyrics[boolLyrics[key]!] = value;
      } else if (ignoredBool.contains(key)) {
        require(value is bool);
      } else if (ignoredString.contains(key)) {
        require(value is String);
      } else {
        switch (key) {
          case 'defaultVideoEngine':
          case 'defaultAudioEngine':
            require({'builtinLibmpv', 'desktopRelay'}.contains(value));
            if (key == 'defaultVideoEngine') {
              video['preferredEngine'] = value;
            } else {
              audio['preferredAudioEngine'] = value;
            }
          case 'audioFloatingMiniEnabled':
            require(value is bool);
            audio[key] = value;
          case 'defaultVolume':
            require(
              value is num && value.isFinite && value >= 0 && value <= 100,
            );
            audio[key] = (value as num).toDouble();
            video['volume'] = value / 100;
          case 'cloudSubsetEnabled':
            require(value is bool);
            // 旧开关不代表本机同意向目标服务发送字幕。
            video['enableCloudSubset'] = false;
          case 'cloudSubsetEndpoint':
            require(
              value is String &&
                  _safeLegacyNetworkUrl(value, proxy: false) != null,
            );
            final endpoint = _safeLegacyNetworkUrl(
              value as String,
              proxy: false,
            )!;
            video['fontInAssEndpoint'] = endpoint.isEmpty
                ? defaultFontSubsetEndpoint
                : endpoint;
            video['enableCloudSubset'] = false;
          case 'lyricSourceQqEnabled':
            require(value is bool);
            // 允许关闭，但不得将旧免责声明当成本机的新授权。
            if (value == false) lyrics['qqEnabled'] = false;
          case 'lyricWiredOffsetMillis':
          case 'lyricBluetoothOffsetMillis':
            require(value is int && value >= -5000 && value <= 5000);
            lyrics[key == 'lyricWiredOffsetMillis'
                    ? 'wiredOffsetMillis'
                    : 'bluetoothOffsetMillis'] =
                value;
          case 'hardwareDecode':
          case 'debandEnabled':
          case 'keepPitch':
            require(value is bool);
            quality[key] = value;
            if (key == 'keepPitch') audio[key] = value;
          case 'preset':
            require(
              {
                'highFidelity',
                'standard',
                'lightweight',
                'softwareFallback',
              }.contains(value),
            );
            quality[key] = value;
          case 'demuxerMaxBytesMiB':
          case 'demuxerMaxBackBytesMiB':
          case 'cacheSecs':
          case 'subFontSize':
          case 'subBottomMargin':
            final (min, max) = switch (key) {
              'demuxerMaxBytesMiB' => (4, 512),
              'demuxerMaxBackBytesMiB' => (2, 256),
              'cacheSecs' => (10, 600),
              'subFontSize' => (12, 140),
              _ => (0, 200),
            };
            require(value is int && value >= min && value <= max);
            quality[key] = value;
          case 'audioResamplerPrecision':
            require(value is int && value >= 16 && value <= 33);
            // 新版音频只接受四种精度，超出共同范围时保留本机默认。
            if ({20, 24, 28, 32}.contains(value)) {
              quality[key] = value;
              audio[key] = value;
            }
          case 'defaultSpeed':
            require(
              value is num && value.isFinite && value >= 0.25 && value <= 4,
            );
            quality[key] = value;
          case 'subFontName':
            require(
              value is String && !SyncSanitizer.isUnsafePrefStringValue(value),
            );
            quality[key] = value;
          case 'subOverrideMode':
            require({'preserveAss', 'scaleOnly', 'forceStyle'}.contains(value));
            quality[key] = value;
          case 'subColorHex':
            require(
              value is String &&
                  RegExp(
                    r'^#?[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$',
                  ).hasMatch(value),
            );
            quality[key] = value;
          case 'activeShaderPaths':
            require(value is List && value.every((item) => item is String));
          case 'foobarBeefwebPort':
            require(value is int && value >= 1 && value <= 65535);
          case 'outputPipelineSchemaVersion':
            require(value is int && value >= 1 && value <= 2);
          default:
            failLegacyBackup('旧播放偏好含未映射项目：$key');
        }
      }
    }
    final result = <Map<String, Object?>>[];
    void merge(String namespace, int schema, Map<String, Object?> imported) {
      if (imported.isEmpty &&
          (namespace != 'playback_video' || quality.isEmpty)) {
        return;
      }
      final previous = localPrefs
          .where((entry) => entry.namespace == namespace)
          .firstOrNull;
      if (previous != null &&
          (previous.schemaVersion < 1 || previous.schemaVersion > schema)) {
        failLegacyBackup('新版播放偏好结构版本未知：$namespace');
      }
      final merged = <String, Object?>{...?previous?.payload, ...imported};
      if (namespace == 'playback_video') {
        final currentQuality = merged['qualityConfig'];
        if (currentQuality != null && currentQuality is! Map) {
          failLegacyBackup('本机视频画质配置结构无效');
        }
        final combined = <String, Object?>{
          if (currentQuality is Map)
            ...requireLegacyBackupObject(currentQuality, '本机画质配置'),
          ...quality,
        };
        // 默认空着色器列表无需进入便携归档；非空本机路径则拒绝以免被清除。
        if (combined['activeShaderPaths'] is List &&
            (combined['activeShaderPaths'] as List).isEmpty) {
          combined.remove('activeShaderPaths');
        }
        if (combined.isNotEmpty) merged['qualityConfig'] = combined;
      }
      if (SyncSanitizer.canonicalJsonEncode(
            PrefsSyncSlice.sanitizePayloadMap(merged),
          ) !=
          SyncSanitizer.canonicalJsonEncode(merged)) {
        failLegacyBackup('本机播放偏好含不可移植字段，无法安全合并 $namespace');
      }
      result.add({
        'namespace': namespace,
        'schemaVersion': schema,
        'payload': merged,
        'updatedAtMs': updatedAtMs,
        'sourceDeviceId': device,
      });
    }

    merge('playback_video', 2, video);
    merge('playback_audio', 1, audio);
    merge('lyrics', 1, lyrics);
    return result;
  }

  /// 仅迁移非敏感地址；不接受认证信息、查询参数、片段或本地文件。
  static String? _safeLegacyNetworkUrl(String raw, {required bool proxy}) {
    final value = raw.trim();
    if (value.isEmpty) return '';
    if (SyncSanitizer.isUnsafePrefStringValue(value) ||
        RegExp(r'[\x00-\x20\x7f\\]').hasMatch(value)) {
      return null;
    }
    final candidate = proxy && !value.contains('://') ? 'http://$value' : value;
    final uri = Uri.tryParse(candidate);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    final schemes = proxy
        ? {'http', 'https', 'socks', 'socks5'}
        : {'http', 'https'};
    if (!schemes.contains(uri.scheme.toLowerCase())) return null;
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) return null;
    if (proxy && (!uri.hasPort || (uri.path.isNotEmpty && uri.path != '/'))) {
      return null;
    }
    return candidate;
  }
}
