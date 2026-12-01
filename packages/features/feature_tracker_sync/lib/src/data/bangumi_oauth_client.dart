import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'bangumi_sync_client.dart';
import 'bangumi_sync_models.dart';

/// 单次授权请求及其独立随机校验值。
final class BangumiAuthorizationRequest {
  BangumiAuthorizationRequest._(this.uri, this._state);

  final Uri uri;
  final String _state;
  bool _used = false;

  /// 仅接受与注册地址及随机校验值严格匹配的单次回调。
  String consume(Uri callback, Uri redirectUri) {
    if (_used ||
        callback.scheme != redirectUri.scheme ||
        callback.authority != redirectUri.authority ||
        callback.path != redirectUri.path ||
        callback.hasFragment ||
        callback.queryParametersAll['state']?.length != 1 ||
        callback.queryParameters['state'] != _state) {
      throw const BangumiOAuthException('Bangumi 授权回调校验失败');
    }
    _used = true;
    final code = callback.queryParametersAll['code'];
    if (callback.queryParameters.containsKey('error') ||
        code == null ||
        code.length != 1 ||
        code.single.isEmpty) {
      throw const BangumiOAuthException('Bangumi 授权未完成');
    }
    return code.single;
  }
}

/// 令牌组合应作为一个整体保存于本机安全凭据存储。
final class BangumiOAuthTokens {
  const BangumiOAuthTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  bool needsRefresh(DateTime now) =>
      !expiresAt.isAfter(now.add(const Duration(minutes: 2)));
}

/// 不携带服务器原始响应或请求参数的安全授权异常。
final class BangumiOAuthException implements Exception {
  const BangumiOAuthException(
    this.message, {
    this.retryable = false,
    this.statusCode,
  });
  final String message;
  final bool retryable;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 官方授权协议客户端；密钥由调用方在运行时提供，不内置于公开源码。
final class BangumiOAuthClient {
  BangumiOAuthClient({
    required this.clientId,
    required this.redirectUri,
    required http.Client httpClient,
    DateTime Function()? clock,
    Future<void> Function(Duration)? delay,
    this.verificationBudget = const Duration(seconds: 10),
  }) : _http = httpClient,
       _clock = clock ?? DateTime.now,
       _delay = delay ?? Future<void>.delayed {
    if (clientId.trim().isEmpty ||
        redirectUri.scheme != 'http' ||
        redirectUri.host != '127.0.0.1' ||
        !redirectUri.hasPort ||
        redirectUri.userInfo.isNotEmpty ||
        redirectUri.hasQuery ||
        redirectUri.hasFragment) {
      throw ArgumentError('Bangumi 授权配置无效');
    }
  }

  final String clientId;
  final Uri redirectUri;
  final http.Client _http;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _delay;

  /// 用户主动验证的整体网络预算，不包含用户在浏览器中的操作时间。
  final Duration verificationBudget;

  BangumiAuthorizationRequest begin() {
    final random = Random.secure();
    final state = base64UrlEncode(
      List.generate(32, (_) => random.nextInt(256)),
    );
    return BangumiAuthorizationRequest._(
      Uri.https('bgm.tv', '/oauth/authorize', {
        'client_id': clientId,
        'response_type': 'code',
        'redirect_uri': redirectUri.toString(),
        'state': state,
      }),
      state,
    );
  }

  Future<BangumiOAuthTokens> exchange({
    required BangumiAuthorizationRequest request,
    required Uri callback,
    required String clientSecret,
  }) {
    if (clientSecret.trim().isEmpty) {
      throw const BangumiOAuthException('尚未配置 Bangumi 应用凭据');
    }
    final code = request.consume(callback, redirectUri);
    return _request(clientSecret, {
      'grant_type': 'authorization_code',
      'code': code,
      'state': request._state,
    });
  }

  Future<BangumiOAuthTokens> refresh({
    required BangumiOAuthTokens current,
    required String clientSecret,
  }) => _request(clientSecret, {
    'grant_type': 'refresh_token',
    'refresh_token': current.refreshToken,
  });

  /// 仅重试幂等账号读取，授权码或刷新令牌交换不盲目重放。
  Future<BangumiUserProfile> verifyAccount(
    BangumiSyncClient api,
    BangumiOAuthTokens tokens,
  ) async {
    final elapsed = Stopwatch()..start();
    for (var attempt = 0; ; attempt++) {
      final remaining = verificationBudget - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw const BangumiApiException(message: 'Bangumi 账号验证超时');
      }
      final timeout = remaining < const Duration(seconds: 8)
          ? remaining
          : const Duration(seconds: 8);
      try {
        return await api.verifyToken(tokens.accessToken, timeout: timeout);
      } on BangumiApiException catch (error) {
        final backoff = Duration(seconds: 1 << attempt);
        // 快速的瞬时错误可重试；限流或慢链路不再叠加等待。
        if (!error.retryable ||
            error.statusCode == 429 ||
            attempt >= 2 ||
            verificationBudget - elapsed.elapsed <
                backoff + const Duration(seconds: 4)) {
          rethrow;
        }
        await _delay(backoff);
      }
    }
  }

  Future<BangumiOAuthTokens> _request(
    String clientSecret,
    Map<String, String> fields,
  ) async {
    if (clientSecret.trim().isEmpty) {
      throw const BangumiOAuthException('尚未配置 Bangumi 应用凭据');
    }
    try {
      final request =
          http.Request('POST', Uri.https('bgm.tv', '/oauth/access_token'))
            ..followRedirects = false
            ..headers['Accept'] = 'application/json'
            ..headers['User-Agent'] = BangumiSyncClient.defaultUserAgent
            ..bodyFields = {
              'client_id': clientId,
              'client_secret': clientSecret,
              'redirect_uri': redirectUri.toString(),
              ...fields,
            };
      final response = await _http
          .send(request)
          .timeout(const Duration(seconds: 20));
      final body = await response.stream.toBytes().timeout(
        const Duration(seconds: 20),
      );
      final status = response.statusCode;
      if (status < 200 || status >= 300) {
        throw BangumiOAuthException(
          'Bangumi 授权服务返回 HTTP $status',
          statusCode: status,
          retryable: status == 408 || status == 429 || status >= 500,
        );
      }
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map<String, dynamic>) {
        throw const BangumiOAuthException('Bangumi 授权响应无效');
      }
      final access = decoded['access_token'];
      final refresh = decoded['refresh_token'];
      final expires = decoded['expires_in'];
      final type = decoded['token_type'];
      if (access is! String ||
          access.trim().isEmpty ||
          refresh is! String ||
          refresh.trim().isEmpty ||
          expires is! int ||
          expires <= 0 ||
          type is! String ||
          type.toLowerCase() != 'bearer') {
        throw const BangumiOAuthException('Bangumi 授权响应不完整');
      }
      return BangumiOAuthTokens(
        accessToken: access,
        refreshToken: refresh,
        expiresAt: _clock().toUtc().add(Duration(seconds: expires)),
      );
    } on BangumiOAuthException {
      rethrow;
    } on FormatException {
      throw const BangumiOAuthException('Bangumi 授权响应格式无效');
    } catch (_) {
      throw const BangumiOAuthException('Bangumi 授权网络异常', retryable: true);
    }
  }
}
