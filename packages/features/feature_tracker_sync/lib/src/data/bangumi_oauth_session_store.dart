import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';

import 'bangumi_local_credential_unavailable.dart';
import 'bangumi_oauth_client.dart';
import 'bangumi_sync_client.dart';
import 'bangumi_sync_models.dart';

typedef _Session = ({int accountId, BangumiOAuthTokens tokens});
typedef _Credentials = ({_Session? active, BangumiOAuthTokens? pending});

/// 独立管理已验证会话与待验证授权，所有令牌仅写入本机安全存储。
final class BangumiOAuthSessionStore {
  BangumiOAuthSessionStore({
    required SecureStoragePort secureStorage,
    required BangumiOAuthClient oauthClient,
    required BangumiSyncClient apiClient,
    DateTime Function()? clock,
  }) : _storage = secureStorage,
       _oauth = oauthClient,
       _api = apiClient,
       _clock = clock ?? DateTime.now;

  static const storageKey = 'feature_tracker_sync.bangumi.oauth_session';

  final SecureStoragePort _storage;
  final BangumiOAuthClient _oauth;
  final BangumiSyncClient _api;
  final DateTime Function() _clock;
  Future<void> _chain = Future<void>.value();

  // 刷新、验证与退出统一串行化，防止并发刷新或退出后旧请求复活会话。
  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _chain.then((_) => action());
    _chain = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<bool> hasSession() =>
      _serial(() async => (await _read()).active != null);

  Future<int?> activeAccountId() =>
      _serial(() async => (await _read()).active?.accountId);

  Future<bool> hasPendingAuthorization() =>
      _serial(() async => (await _read()).pending != null);

  /// 授权码交换完成后先保留待验证凭据，不覆盖当前账号。
  Future<void> stageAuthorization(BangumiOAuthTokens tokens) =>
      _serial(() async {
        final current = await _read();
        await _write((active: current.active, pending: tokens));
      });

  /// 账号验证失败时保留待验证令牌；禁止自动切换至其他账号。
  Future<BangumiUserProfile> confirmAuthorization({int? expectedAccountId}) =>
      _serial(() async {
        final current = await _read();
        final pending = current.pending;
        if (pending == null) {
          throw const BangumiOAuthException('尚无待验证的 Bangumi 授权');
        }
        final profile = await _oauth.verifyAccount(_api, pending);
        if ((expectedAccountId != null && profile.id != expectedAccountId) ||
            (current.active != null &&
                current.active!.accountId != profile.id)) {
          await _write((active: current.active, pending: null));
          throw const BangumiOAuthException('授权账号与原绑定账号不一致');
        }
        await _write((
          active: (accountId: profile.id, tokens: pending),
          pending: null,
        ));
        return profile;
      });

  /// 按需提前续期，同一会话的并发请求共享已持久化的新令牌。
  Future<String?> accessToken({
    required Future<String> Function() loadClientSecret,
  }) => _serial(() async {
    final current = await _read();
    final active = current.active;
    if (active == null) return null;
    if (!active.tokens.needsRefresh(_clock())) return active.tokens.accessToken;
    final String secret;
    try {
      secret = await loadClientSecret();
    } on BangumiOAuthException {
      rethrow;
    } catch (_, stack) {
      Error.throwWithStackTrace(
        const BangumiLocalCredentialUnavailable(),
        stack,
      );
    }
    final next = await _oauth.refresh(
      current: active.tokens,
      clientSecret: secret,
    );
    await _write((
      active: (accountId: active.accountId, tokens: next),
      pending: current.pending,
    ));
    return next.accessToken;
  });

  Future<void> discardPendingAuthorization() => _serial(() async {
    final current = await _read();
    await _write((active: current.active, pending: null));
  });

  /// 仅清除网页授权，不修改旧 PAT、偏好或追番队列。
  Future<void> clear() => _serial(() => _write((active: null, pending: null)));

  Future<_Credentials> _read() async {
    try {
      final raw = await _storage.read(storageKey);
      if (raw == null) return (active: null, pending: null);
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic> || decoded['version'] != 1) {
        throw const FormatException();
      }
      final active = decoded['active'];
      final pending = decoded['pending'];
      _Session? session;
      if (active != null) {
        if (active is! Map<String, dynamic> ||
            active['accountId'] is! int ||
            (active['accountId'] as int) <= 0) {
          throw const FormatException();
        }
        session = (
          accountId: active['accountId'] as int,
          tokens: _decodeTokens(active['tokens']),
        );
      }
      return (
        active: session,
        pending: pending == null ? null : _decodeTokens(pending),
      );
    } catch (_, stack) {
      Error.throwWithStackTrace(
        const BangumiLocalCredentialUnavailable(),
        stack,
      );
    }
  }

  static BangumiOAuthTokens _decodeTokens(Object? value) {
    if (value is! Map<String, dynamic>) throw const FormatException();
    final access = value['accessToken'];
    final refresh = value['refreshToken'];
    final expiry = value['expiresAt'];
    if (access is! String ||
        access.trim().isEmpty ||
        refresh is! String ||
        refresh.trim().isEmpty ||
        expiry is! int ||
        expiry <= 0) {
      throw const FormatException();
    }
    return BangumiOAuthTokens(
      accessToken: access,
      refreshToken: refresh,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiry, isUtc: true),
    );
  }

  static Map<String, Object> _encodeTokens(BangumiOAuthTokens value) => {
    'accessToken': value.accessToken,
    'refreshToken': value.refreshToken,
    'expiresAt': value.expiresAt.millisecondsSinceEpoch,
  };

  Future<void> _write(_Credentials value) async {
    try {
      final active = value.active;
      final pending = value.pending;
      if (active == null && pending == null) {
        await _storage.delete(storageKey);
        return;
      }
      await _storage.write(
        storageKey,
        jsonEncode({
          'version': 1,
          if (active != null)
            'active': {
              'accountId': active.accountId,
              'tokens': _encodeTokens(active.tokens),
            },
          if (pending != null) 'pending': _encodeTokens(pending),
        }),
      );
    } catch (_, stack) {
      Error.throwWithStackTrace(
        const BangumiLocalCredentialUnavailable(),
        stack,
      );
    }
  }
}
