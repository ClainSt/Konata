import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'video_playback_preferences.dart';

/// 旧视频播放与画质偏好迁移由视频切片认领，不导入设备及上传授权。
final legacyVideoPreferenceMigration = LegacyPreferenceMigrationContribution(
  namespace: videoPlaybackPrefsSlice.namespace,
  schemaVersion: videoPlaybackPrefsSlice.schemaVersion,
  syncPolicy: videoPlaybackPrefsSlice.syncPolicy,
  section: LegacyPreferenceSection.playback,
  keys: const {
    'defaultVideoEngine',
    'autoNextEpisode',
    'autoSkipChapter',
    'autoEnterPip',
    'defaultVolume',
    'cloudSubsetEnabled',
    'cloudSubsetEndpoint',
    'hardwareDecode',
    'debandEnabled',
    'keepPitch',
    'preset',
    'demuxerMaxBytesMiB',
    'demuxerMaxBackBytesMiB',
    'cacheSecs',
    'subFontSize',
    'subBottomMargin',
    'audioResamplerPrecision',
    'defaultSpeed',
    'subFontName',
    'subOverrideMode',
    'subColorHex',
    'promptChapterSkip',
    'videoFloatingMiniEnabled',
    'bitstreamPassthrough',
    'androidBitPerfectUsb',
    'preferredRelayKindKey',
    'outputPipelineMode',
    'outputPipelineSchemaVersion',
    'activeShaderPaths',
    'exclusiveAudioOutput',
    'audioDevice',
  },
  migrate: _migrate,
);

Map<String, Object?>? _migrate(
  Map<String, Object?> values,
  Map<String, Object?>? previous,
  int? previousSchemaVersion,
) {
  final imported = <String, Object?>{};
  final quality = <String, Object?>{};
  for (final entry in values.entries) {
    final key = entry.key;
    final value = entry.value;
    void require(bool valid) {
      if (!valid) {
        throw FormatException('旧视频偏好字段类型或值不合法：$key');
      }
    }

    switch (key) {
      case 'defaultVideoEngine':
        require(
          PreferredPlaybackEngine.values.any((item) => item.name == value),
        );
        imported['preferredEngine'] = value;
      case 'autoNextEpisode':
      case 'autoSkipChapter':
      case 'autoEnterPip':
        require(value is bool);
        imported[switch (key) {
              'autoNextEpisode' => 'autoPlayNextEpisode',
              'autoSkipChapter' => 'autoSkipChapters',
              _ => key,
            }] =
            value;
      case 'defaultVolume':
        require(value is num && value.isFinite && value >= 0 && value <= 100);
        imported['volume'] = (value as num) / 100;
      case 'cloudSubsetEnabled':
        require(value is bool);
        // 旧开关不是当前设备向云端发送字幕的授权。
        imported['enableCloudSubset'] = false;
      case 'cloudSubsetEndpoint':
        final endpoint = value is String ? _safeEndpoint(value) : null;
        require(endpoint != null);
        imported['fontInAssEndpoint'] = endpoint!.isEmpty
            ? FontInAssCloudClient.defaultEndpointUrl
            : endpoint;
        imported['enableCloudSubset'] = false;
      case 'hardwareDecode':
      case 'debandEnabled':
      case 'keepPitch':
        require(value is bool);
        quality[key] = value;
      case 'preset':
        require(VideoQualityPreset.values.any((item) => item.name == value));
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
        if ({20, 24, 28, 32}.contains(value)) {
          quality[key] = value;
        }
      case 'defaultSpeed':
        require(value is num && value.isFinite && value >= 0.25 && value <= 4);
        quality[key] = value;
      case 'subFontName':
        require(value is String);
        quality[key] = value;
      case 'subOverrideMode':
        require({'preserveAss', 'scaleOnly', 'forceStyle'}.contains(value));
        quality[key] = value;
      case 'subColorHex':
        require(
          value is String &&
              RegExp(r'^#?[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$').hasMatch(value),
        );
        quality[key] = value;
      case 'promptChapterSkip':
      case 'videoFloatingMiniEnabled':
      case 'bitstreamPassthrough':
      case 'androidBitPerfectUsb':
      case 'exclusiveAudioOutput':
        require(value is bool);
      case 'preferredRelayKindKey':
      case 'outputPipelineMode':
      case 'audioDevice':
        require(value is String);
      case 'activeShaderPaths':
        require(value is List && value.every((item) => item is String));
      case 'outputPipelineSchemaVersion':
        require(value is int && value >= 1 && value <= 2);
      default:
        throw const FormatException('旧视频偏好含未认领字段');
    }
  }
  if (imported.isEmpty && quality.isEmpty) return null;
  if (previousSchemaVersion != null &&
      (previousSchemaVersion < 1 ||
          previousSchemaVersion > videoPlaybackPrefsSlice.schemaVersion)) {
    throw const FormatException('新版视频偏好结构版本未知');
  }
  final merged = <String, Object?>{...?previous, ...imported};
  final currentQuality = merged['qualityConfig'];
  if (currentQuality != null && currentQuality is! Map) {
    throw const FormatException('本机视频画质配置结构无效');
  }
  final combined = <String, Object?>{
    if (currentQuality is Map)
      for (final entry in currentQuality.entries)
        if (entry.key != null) entry.key.toString(): entry.value,
    ...quality,
  };
  // 空着色器列表无需同步；非空本机路径保留给通用便携性校验拒绝。
  if (combined['activeShaderPaths'] is List &&
      (combined['activeShaderPaths'] as List).isEmpty) {
    combined.remove('activeShaderPaths');
  }
  if (combined.isNotEmpty) merged['qualityConfig'] = combined;
  return merged;
}

/// 旧字体服务仅接受无认证信息、查询及片段的 HTTP 地址。
String? _safeEndpoint(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  if (RegExp(r'[\x00-\x20\x7f\\]').hasMatch(value)) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment ||
      !{'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
      (uri.hasPort && (uri.port <= 0 || uri.port > 65535))) {
    return null;
  }
  return value;
}
