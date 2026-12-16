import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'bangumi_local_credential_unavailable.dart';
import 'bangumi_oauth_client.dart';
import 'bangumi_oauth_session_store.dart';
import 'bangumi_sync_models.dart';

export 'bangumi_local_credential_unavailable.dart';

/// Bangumi 同步偏好与安全凭据仓库（状态与数据层保持零 Riverpod）。
///
/// 非敏感开关与账号展示信息保存在 `ScopedPrefsStore`，PAT 密钥严格只存于 `SecureStoragePort`。
final class BangumiSyncConfigStore {
  /// 创建 Bangumi 同步配置仓库。
  BangumiSyncConfigStore({
    required this._scopedPrefs,
    required this._secureStorage,
    required this._syncMetaDao,
    this.oauthSession,
    this.localOAuthClientId,
    Future<String> Function()? loadClientSecret,
  }) : _loadClientSecret = loadClientSecret {
    if ((oauthSession == null) != (loadClientSecret == null)) {
      throw ArgumentError('Bangumi 网页授权依赖必须同时配置');
    }
  }

  final BangumiOAuthSessionStore? oauthSession;
  final String? localOAuthClientId;

  static String localOAuthSecretKey(String clientId) => 'feature_tracker_sync.bangumi.local_oauth_app.$clientId';

  /// 不读取密钥内容至界面，仅返回是否已配置。
  Future<bool> hasLocalOAuthSecret() async {
    final id = localOAuthClientId;
    if (id == null) return true;
    try {
      return (await _secureStorage.read(localOAuthSecretKey(id)))?.trim().isNotEmpty ?? false;
    } catch (_, stack) {
      Error.throwWithStackTrace(const BangumiLocalCredentialUnavailable(), stack);
    }
  }

  /// 开发验收凭据通过本机安全存储写入，既不进入偏好也不返回明文。
  Future<void> saveLocalOAuthSecret(String value) async {
    final id = localOAuthClientId;
    if (id == null || value.trim().isEmpty) {
      throw const BangumiOAuthException('未提供有效的本机应用配置');
    }
    try {
      await _secureStorage.write(localOAuthSecretKey(id), value.trim());
    } catch (_) {
      throw const BangumiOAuthException('本机安全存储写入失败');
    }
  }

  final Future<String> Function()? _loadClientSecret;

  /// `SecureStoragePort` 中保存 Bangumi PAT 的唯一键名。
  static const String patStorageKey = 'feature_tracker_sync.bangumi.pat';

  /// `SyncMetaDao` 中保存鉴权失效标记的键名（绝不写入凭据明文）。
  static const String authInvalidMetaKey = 'feature_tracker_sync.bangumi.auth_invalid';

  /// `SyncMetaDao` 中保存已脱敏鉴权提示文案的键名。
  static const String authErrorMetaKey = 'feature_tracker_sync.bangumi.auth_error';

  /// `ScopedPrefsStore` 中的类型安全配置分片。
  static final TypedPrefsSlice<BangumiSyncConfig> configSlice = TypedPrefsSlice<BangumiSyncConfig>(
    namespace: 'feature_tracker_sync.bangumi',
    schemaVersion: 1,
    syncPolicy: SyncPolicy.portable,
    defaultValue: const BangumiSyncConfig(),
    decode: (json, _) => BangumiSyncConfig.fromJson(json),
    encode: (config) => config.toJson(),
  );

  final ScopedPrefsStore _scopedPrefs;
  final SecureStoragePort _secureStorage;
  final SyncMetaDao _syncMetaDao;

  /// 读取当前非敏感同步配置。
  BangumiSyncConfig readConfig() => _localConfig(_scopedPrefs.read(configSlice));

  BangumiSyncConfig _localConfig(BangumiSyncConfig config) {
    final profile = config.verifiedProfile;
    if (profile == null) return config;
    final owner = readQueueAccountId();
    if (owner == null || (owner > 0 && owner == profile.id)) return config;
    // 旧备份可能覆盖账号资料，不能按其他账号的用户名查询当前凭据的收藏。
    return config.copyWith(clearVerifiedProfile: true, clearLastFullSyncAt: true);
  }

  /// 持久化非敏感同步配置。
  Future<void> saveConfig(BangumiSyncConfig config) async {
    _scopedPrefs.write(configSlice, config);
  }

  /// 响应式监听非敏感同步配置变化。
  Stream<BangumiSyncConfig> watchConfig() => _scopedPrefs.watch(configSlice).map(_localConfig);

  /// 已生效的网页授权优先；仅在不存在网页会话时兼容旧 PAT。
  Future<String?> readToken() async {
    final session = oauthSession;
    if (session != null) {
      try {
        final token = await session.accessToken(loadClientSecret: _loadClientSecret!);
        if (token != null) return token;
      } on BangumiOAuthException catch (error) {
        if (!error.retryable) {
          throw BangumiAuthException(statusCode: error.statusCode ?? 401, message: 'Bangumi 网页授权需要重新登录或检查应用配置');
        }
        throw BangumiApiException(statusCode: error.statusCode, message: 'Bangumi 网页授权暂时无法续期', retryable: true);
      }
    }
    return readLegacyToken();
  }

  /// 读取旧绑定凭据，供同账号迁移验证使用。
  Future<String?> readLegacyToken() async {
    final String? raw;
    try {
      raw = await _secureStorage.read(patStorageKey);
    } catch (_, stack) {
      // 原始存储异常可能包含令牌，业务层仅接收安全的本机故障类型。
      Error.throwWithStackTrace(const BangumiLocalCredentialUnavailable(), stack);
    }
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed;
  }

  /// 判断当前是否已配置非空 PAT。
  Future<bool> hasToken() async {
    if (await oauthSession?.hasSession() == true) return true;
    return await readLegacyToken() != null;
  }

  /// 保存或清空 PAT 凭据（只写入 `SecureStoragePort`）。
  Future<void> saveToken(String token) async {
    final trimmed = token.trim();
    if (trimmed.isEmpty) {
      await deleteToken();
      return;
    }
    if (await oauthSession?.hasSession() == true) {
      throw const BangumiOAuthException('请先退出网页授权，再切换至手动绑定');
    }
    await _secureStorage.write(patStorageKey, trimmed);
  }

  /// 删除安全凭据存储中的 PAT，并清理验证资料。
  Future<void> deleteToken() async {
    await _secureStorage.delete(patStorageKey);
    await oauthSession?.clear();
  }

  /// 队列所属的本机账号编号。负值表示退出时存在无法确定归属的旧队列。
  static const String queueAccountMetaKey = 'feature_tracker_sync.bangumi.queue_account';

  int? readQueueAccountId() {
    final entry = _syncMetaDao.get(queueAccountMetaKey);
    if (entry == null) return null;
    final id = int.tryParse(entry.value);
    return id != null && id > 0 ? id : -1;
  }

  /// 只记录非敏感账号编号，不保存令牌或应用密钥。
  void writeQueueAccountId(int? accountId, {required int updatedAtMs}) {
    if (accountId == null) {
      _syncMetaDao.delete(queueAccountMetaKey);
    } else {
      _syncMetaDao.put(queueAccountMetaKey, accountId.toString(), updatedAtMs: updatedAtMs);
    }
  }

  /// 读取持久化鉴权失效状态及脱敏提示文案。
  ({bool authInvalid, String? authError}) readAuthState() {
    final rawFlag = _syncMetaDao.get(authInvalidMetaKey)?.value;
    final authInvalid = rawFlag == '1' || rawFlag == 'true';
    final rawErr = _syncMetaDao.get(authErrorMetaKey)?.value;
    final authError = rawErr != null && rawErr.trim().isNotEmpty ? rawErr.trim() : null;
    return (authInvalid: authInvalid, authError: authError);
  }

  /// 写入鉴权失效标记与脱敏提示，绝不写入任何 PAT 内容。
  void writeAuthState({required bool authInvalid, String? authError, required int updatedAtMs}) {
    _syncMetaDao.put(authInvalidMetaKey, authInvalid ? '1' : '0', updatedAtMs: updatedAtMs);
    if (!authInvalid || authError == null || authError.trim().isEmpty) {
      _syncMetaDao.delete(authErrorMetaKey);
      return;
    }
    final sanitized = DiagnosticTextSanitizer.redactSecrets(authError.trim());
    _syncMetaDao.put(authErrorMetaKey, sanitized, updatedAtMs: updatedAtMs);
  }
}
