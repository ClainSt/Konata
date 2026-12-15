import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 非敏感网络镜像与代理配置分片模型。
final class _NonSecretNetworkPrefs {
  const _NonSecretNetworkPrefs({
    this.tmdbBackupApiBase = '',
    this.tmdbBackupImageBase = '',
    this.bangumiBackupApiBase = '',
    this.bangumiBackupImageBase = '',
    this.fanartBackupApiBase = '',
    this.fanartBackupImageBase = '',
    this.proxyMode = ProxyMode.system,
    this.proxyUrl = '',
  });

  factory _NonSecretNetworkPrefs.fromConfig(KonataNetworkConfig config) =>
      _NonSecretNetworkPrefs(
        tmdbBackupApiBase: config.tmdbBackupApiBase.trim(),
        tmdbBackupImageBase: config.tmdbBackupImageBase.trim(),
        bangumiBackupApiBase: config.bangumiBackupApiBase.trim(),
        bangumiBackupImageBase: config.bangumiBackupImageBase.trim(),
        fanartBackupApiBase: config.fanartBackupApiBase.trim(),
        fanartBackupImageBase: config.fanartBackupImageBase.trim(),
        proxyMode: config.proxyMode,
        proxyUrl: config.proxyUrl.trim(),
      );

  final String tmdbBackupApiBase;
  final String tmdbBackupImageBase;
  final String bangumiBackupApiBase;
  final String bangumiBackupImageBase;
  final String fanartBackupApiBase;
  final String fanartBackupImageBase;
  final ProxyMode proxyMode;
  final String proxyUrl;

  Map<String, Object?> toJson() => <String, Object?>{
    'tmdbBackupApiBase': tmdbBackupApiBase,
    'tmdbBackupImageBase': tmdbBackupImageBase,
    'bangumiBackupApiBase': bangumiBackupApiBase,
    'bangumiBackupImageBase': bangumiBackupImageBase,
    'fanartBackupApiBase': fanartBackupApiBase,
    'fanartBackupImageBase': fanartBackupImageBase,
    'proxyMode': proxyMode.name,
    'proxyUrl': proxyUrl,
  };

  static const addressLabels = {
    'tmdbBackupApiBase': 'TMDB 备用接口',
    'tmdbBackupImageBase': 'TMDB 备用图片',
    'bangumiBackupApiBase': 'Bangumi 备用接口',
    'bangumiBackupImageBase': 'Bangumi 备用图片',
    'fanartBackupApiBase': 'Fanart 备用接口',
    'fanartBackupImageBase': 'Fanart 备用图片',
    'proxyUrl': '代理服务器',
  };

  // 先校验整份草稿，不能在发现不合规地址前提交其他密钥。
  List<String> get invalidAddresses {
    final payload = toJson();
    return [
      for (final key in addressLabels.keys)
        if (KonataNetworkConfig.normalizeEndpoint(
                  payload[key] as String,
                  proxy: key == 'proxyUrl',
                ) ==
                null ||
            (key == 'proxyUrl' &&
                proxyMode == ProxyMode.custom &&
                proxyUrl.trim().isEmpty))
          key,
    ];
  }

  String? get validationMessage {
    final invalid = invalidAddresses;
    if (invalid.isEmpty) return null;
    final label = addressLabels[invalid.first];
    return invalid.first == 'proxyUrl'
        ? '$label地址未保存，请填写主机和端口，不要包含账号、密码或参数'
        : '$label地址未保存，请填写 HTTP 或 HTTPS 根地址，不要包含账号、密码或参数';
  }

  static _NonSecretNetworkPrefs fromJson(Map<String, Object?> json) {
    final modeName = (json['proxyMode'] ?? '').toString().trim();
    final mode = ProxyMode.values.firstWhere(
      (candidate) => candidate.name == modeName,
      orElse: () => ProxyMode.system,
    );
    return _NonSecretNetworkPrefs(
      tmdbBackupApiBase: (json['tmdbBackupApiBase'] ?? '').toString(),
      tmdbBackupImageBase: (json['tmdbBackupImageBase'] ?? '').toString(),
      bangumiBackupApiBase: (json['bangumiBackupApiBase'] ?? '').toString(),
      bangumiBackupImageBase: (json['bangumiBackupImageBase'] ?? '').toString(),
      fanartBackupApiBase: (json['fanartBackupApiBase'] ?? '').toString(),
      fanartBackupImageBase: (json['fanartBackupImageBase'] ?? '').toString(),
      proxyMode: mode,
      proxyUrl: (json['proxyUrl'] ?? '').toString(),
    );
  }
}

/// 安全存储不可读时无法确认日志脱敏范围，禁止输出报告正文。
final class NetworkDiagnosticRedactionUnavailable implements Exception {
  const NetworkDiagnosticRedactionUnavailable();

  @override
  String toString() => '无法确认日志脱敏范围，请先在刮削与网络设置中恢复密钥';
}

/// 网络与元数据凭据配置仓库（数据层保持零 Riverpod）。
///
/// TMDB 与 Fanart 密钥严格保存在 [SecureStoragePort]；非敏感代理与镜像地址保存在 [ScopedPrefsStore]。
final class SettingsNetworkRepository {
  /// 创建网络配置仓库。
  const SettingsNetworkRepository({
    required this._scopedPrefs,
    required this._secureStorage,
  });

  /// `SecureStoragePort` 中保存 TMDB v3/v4 凭据的键名。
  static const String tmdbCredentialKey =
      'feature_settings.network.tmdb_credential';

  /// `SecureStoragePort` 中保存 Fanart 个人客户端密钥的键名。
  static const String fanartClientKeyStorageKey =
      'feature_settings.network.fanart_client_key';

  /// `SecureStoragePort` 中保存 Fanart 自定义项目密钥的键名。
  static const String fanartApiKeyOverrideStorageKey =
      'feature_settings.network.fanart_api_key_override';

  /// `ScopedPrefsStore` 中的非敏感网络与镜像配置切片。
  static final TypedPrefsSlice<_NonSecretNetworkPrefs> _slice =
      TypedPrefsSlice<_NonSecretNetworkPrefs>(
        namespace: 'feature_settings.network',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: const _NonSecretNetworkPrefs(),
        decode: (json, _) => _NonSecretNetworkPrefs.fromJson(json),
        encode: (value) => value.toJson(),
      );

  static const _legacyKeys = <String, String>{
    'konata_v2_tmdb_backup_api': 'tmdbBackupApiBase',
    'konata_v2_tmdb_backup_image': 'tmdbBackupImageBase',
    'konata_v2_bangumi_backup_api': 'bangumiBackupApiBase',
    'konata_v2_bangumi_backup_image': 'bangumiBackupImageBase',
    'konata_v2_fanart_backup_api': 'fanartBackupApiBase',
    'konata_v2_fanart_backup_image': 'fanartBackupImageBase',
    'konata_v2_proxy_mode': 'proxyMode',
    'konata_v2_proxy_url': 'proxyUrl',
  };

  /// 旧网络字段只允许迁移非敏感镜像与代理配置。
  static final legacyPreferenceMigration =
      LegacyPreferenceMigrationContribution(
        namespace: _slice.namespace,
        schemaVersion: _slice.schemaVersion,
        syncPolicy: _slice.syncPolicy,
        section: LegacyPreferenceSection.flat,
        keys: Set.unmodifiable(_legacyKeys.keys),
        migrate: _migrateLegacy,
      );

  static Map<String, Object?>? _migrateLegacy(
    Map<String, Object?> values,
    Map<String, Object?>? previous,
    int? previousSchemaVersion,
  ) {
    if (values.isEmpty) return null;
    if (previousSchemaVersion != null &&
        previousSchemaVersion != _slice.schemaVersion) {
      throw const FormatException('新版网络偏好结构版本未知');
    }
    final merged = <String, Object?>{
      ..._slice.encode(_slice.defaultValue),
      ...?previous,
    };
    for (final entry in _legacyKeys.entries) {
      if (!values.containsKey(entry.key)) continue;
      final key = entry.value;
      final value = values[entry.key];
      if (key == 'proxyMode') {
        if (!ProxyMode.values.any((mode) => mode.name == value)) {
          throw FormatException('旧网络偏好字段类型或值不合法：${entry.key}');
        }
        merged[key] = value;
        continue;
      }
      final normalized = value is String
          ? KonataNetworkConfig.normalizeEndpoint(
              value,
              proxy: key == 'proxyUrl',
            )
          : null;
      if (normalized == null) {
        throw FormatException('旧网络偏好字段类型或值不合法：${entry.key}');
      }
      final retired = switch (key) {
        'bangumiBackupApiBase' =>
          KonataNetworkConfig.retiredBangumiBackupApiBases,
        'bangumiBackupImageBase' =>
          KonataNetworkConfig.retiredBangumiBackupImageBases,
        _ => const <String>{},
      };
      merged[key] = retired.contains(normalized.replaceAll(RegExp(r'/+$'), ''))
          ? (key == 'bangumiBackupApiBase'
                ? KonataNetworkConfig.defaultBangumiBackupApiBase
                : KonataNetworkConfig.defaultBangumiBackupImageBase)
          : normalized;
    }
    if (merged['proxyMode'] == 'custom' &&
        (merged['proxyUrl'] is! String ||
            (KonataNetworkConfig.normalizeEndpoint(
                      merged['proxyUrl'] as String,
                      proxy: true,
                    ) ??
                    '')
                .isEmpty)) {
      throw const FormatException('旧版自定义代理缺少有效地址');
    }
    return merged;
  }

  final ScopedPrefsStore _scopedPrefs;
  final SecureStoragePort _secureStorage;

  /// 读取完整网络配置。设置页可显式接收单项凭据故障，其余调用方保持严格读取。
  Future<KonataNetworkConfig> load({
    void Function(String key, Object error, StackTrace stack)?
    onCredentialReadFailure,
    void Function(List<String> labels)? onInvalidAddresses,
  }) async {
    Future<String> readCredential(String key) async {
      try {
        return (await _secureStorage.read(key)) ?? '';
      } catch (error, stack) {
        if (onCredentialReadFailure == null) rethrow;
        onCredentialReadFailure(key, error, stack);
        return '';
      }
    }

    var prefs = _scopedPrefs.read(_slice);
    // 兼容旧版本曾保存的带认证地址。仅读取安全字段，原记录等待用户纠正后再保存。
    final invalid = prefs.invalidAddresses;
    if (invalid.isNotEmpty) {
      final safe = prefs.toJson();
      for (final key in invalid) {
        safe.remove(key);
      }
      if (invalid.contains('proxyUrl') && prefs.proxyMode == ProxyMode.custom) {
        safe.remove('proxyMode');
      }
      prefs = _NonSecretNetworkPrefs.fromJson(safe);
      onInvalidAddresses?.call([
        for (final key in invalid) _NonSecretNetworkPrefs.addressLabels[key]!,
      ]);
    }
    final tmdbCred = await readCredential(tmdbCredentialKey);
    final fanartClient = await readCredential(fanartClientKeyStorageKey);
    final fanartOverride = await readCredential(fanartApiKeyOverrideStorageKey);

    const defaults = KonataNetworkConfig();
    return KonataNetworkConfig(
      credential: tmdbCred.trim(),
      tmdbBackupApiBase: prefs.tmdbBackupApiBase.isEmpty
          ? defaults.tmdbBackupApiBase
          : prefs.tmdbBackupApiBase,
      tmdbBackupImageBase: prefs.tmdbBackupImageBase.isEmpty
          ? defaults.tmdbBackupImageBase
          : prefs.tmdbBackupImageBase,
      bangumiBackupApiBase: prefs.bangumiBackupApiBase.isEmpty
          ? defaults.bangumiBackupApiBase
          : prefs.bangumiBackupApiBase,
      bangumiBackupImageBase: prefs.bangumiBackupImageBase.isEmpty
          ? defaults.bangumiBackupImageBase
          : prefs.bangumiBackupImageBase,
      fanartClientKey: fanartClient.trim(),
      fanartApiKeyOverride: fanartOverride.trim(),
      fanartBackupApiBase: prefs.fanartBackupApiBase.isEmpty
          ? defaults.fanartBackupApiBase
          : prefs.fanartBackupApiBase,
      fanartBackupImageBase: prefs.fanartBackupImageBase.isEmpty
          ? defaults.fanartBackupImageBase
          : prefs.fanartBackupImageBase,
      proxyMode: prefs.proxyMode,
      proxyUrl: prefs.proxyUrl.trim(),
    );
  }

  /// 返回不含用户输入的地址错误，允许设置页保留草稿继续编辑。
  static String? addressValidationError(KonataNetworkConfig config) =>
      _NonSecretNetworkPrefs.fromConfig(config).validationMessage;

  /// 统一提取三个可独立编辑的凭据槽，供保存前比较实际修改。
  static Map<String, String> credentialValues(KonataNetworkConfig config) => {
    tmdbCredentialKey: config.credential.trim(),
    fanartClientKeyStorageKey: config.fanartClientKey.trim(),
    fanartApiKeyOverrideStorageKey: config.fanartApiKeyOverride.trim(),
  };

  /// 持久化网络配置；传入凭据写入集合时，只改动明确选择的安全存储槽。
  Future<void> save(
    KonataNetworkConfig config, {
    Set<String>? credentialKeys,
  }) async {
    final prefs = _NonSecretNetworkPrefs.fromConfig(config);
    final error = prefs.validationMessage;
    if (error != null) throw FormatException(error);
    final values = credentialValues(config);
    for (final entry in values.entries) {
      if (credentialKeys == null || credentialKeys.contains(entry.key)) {
        await _writeOrDeleteSecret(entry.key, entry.value);
      }
    }

    _scopedPrefs.write(_slice, prefs);
  }

  /// 读取当前保存的全部非空凭据明文集合，供诊断导出二次脱敏使用。
  Future<List<String>> readCurrentSecretsForRedaction() async {
    try {
      final values = <String>[
        (await _secureStorage.read(tmdbCredentialKey))?.trim() ?? '',
        (await _secureStorage.read(fanartClientKeyStorageKey))?.trim() ?? '',
        (await _secureStorage.read(fanartApiKeyOverrideStorageKey))?.trim() ??
            '',
      ];
      // 先替换较长凭据，避免共用前缀时把剩余后缀留在报告中。
      return values.where((v) => v.isNotEmpty).toList(growable: false)
        ..sort((a, b) => b.length.compareTo(a.length));
    } catch (_, stack) {
      // 不允许原始安全存储异常或未确认脱敏范围的诊断正文进入界面或导出文件。
      Error.throwWithStackTrace(
        const NetworkDiagnosticRedactionUnavailable(),
        stack,
      );
    }
  }

  Future<void> _writeOrDeleteSecret(String key, String raw) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      await _secureStorage.delete(key);
    } else {
      await _secureStorage.write(key, trimmed);
    }
  }
}
