import 'dart:async';
import 'dart:io';

import 'package:konata_contracts/konata_contracts.dart';

import 'bangumi_oauth_client.dart';

/// 网页授权交互边界，便于隔离真实浏览器与测试。
abstract interface class BangumiAuthorizationFlow {
  bool get isRunning;
  Future<BangumiOAuthTokens> authorize();
  void cancel();
}

/// 一次系统浏览器授权，回调仅监听本机回环接口。
final class BangumiBrowserAuthorization implements BangumiAuthorizationFlow {
  BangumiBrowserAuthorization({
    required this._client,
    required this._urlOpener,
    required this._loadClientSecret,
    this._timeout = const Duration(minutes: 4),
  });

  final BangumiOAuthClient _client;
  final UrlOpenerPort _urlOpener;
  final Future<String> Function() _loadClientSecret;
  final Duration _timeout;
  HttpServer? _server;
  Completer<Uri>? _callback;
  bool _running = false;
  bool _cancelled = false;

  @override
  bool get isRunning => _running;

  @override
  Future<BangumiOAuthTokens> authorize() async {
    if (_running) {
      throw const BangumiOAuthException('已有 Bangumi 网页授权正在进行');
    }
    _running = true;
    _cancelled = false;
    try {
      final secret = await _loadClientSecret();
      if (secret.trim().isEmpty) {
        throw const BangumiOAuthException('尚未配置 Bangumi 应用凭据');
      }
      _checkCancelled();
      final redirect = _client.redirectUri;
      final request = _client.begin();
      try {
        _server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          redirect.port,
        );
      } on SocketException {
        throw const BangumiOAuthException('本机授权回调端口不可用，请稍后重试');
      }
      _checkCancelled();
      final callback = _callback = Completer<Uri>();
      final expected = request.uri.queryParameters['state'];
      _server!.listen(
        (incoming) async {
          final uri = incoming.requestedUri;
          final valid =
              incoming.method == 'GET' &&
              uri.scheme == redirect.scheme &&
              uri.authority == redirect.authority &&
              uri.path == redirect.path &&
              uri.queryParametersAll['state']?.length == 1 &&
              uri.queryParameters['state'] == expected &&
              !callback.isCompleted &&
              !_cancelled;
          final response = incoming.response;
          response.headers.contentType = ContentType(
            'text',
            'plain',
            charset: 'utf-8',
          );
          response.headers.set('Cache-Control', 'no-store');
          response.headers.set('Referrer-Policy', 'no-referrer');
          response.statusCode = valid ? HttpStatus.ok : HttpStatus.badRequest;
          response.write(valid ? '已收到授权回调，请返回 Konata。' : '无效授权回调。');
          if (valid) callback.complete(uri);
          try {
            await response.close();
          } catch (_) {
            // 浏览器提前关闭连接不影响已校验的授权回调。
          }
        },
        onError: (Object _) {
          if (!callback.isCompleted) {
            callback.completeError(const BangumiOAuthException('本机授权回调连接失败'));
          }
        },
      );
      // 先注册错误处理，避免浏览器打开期间回调错误成为未处理异步异常。
      final received = callback.future.timeout(
        _timeout,
        onTimeout: () => throw const BangumiOAuthException('Bangumi 网页授权已超时'),
      );
      unawaited(
        received.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
      if (!await _urlOpener.openExternalUrl(request.uri)) {
        throw const BangumiOAuthException('无法打开系统浏览器');
      }
      _checkCancelled();
      final uri = await received;
      _checkCancelled();
      final tokens = await _client.exchange(
        request: request,
        callback: uri,
        clientSecret: secret,
      );
      _checkCancelled();
      return tokens;
    } on BangumiOAuthException {
      rethrow;
    } catch (_) {
      throw const BangumiOAuthException('Bangumi 网页授权暂时无法完成', retryable: true);
    } finally {
      final callback = _callback;
      if (callback != null && !callback.isCompleted) {
        callback.completeError(const BangumiOAuthException('Bangumi 网页授权已结束'));
      }
      _callback = null;
      try {
        await _server?.close(force: true);
      } finally {
        _server = null;
        _running = false;
      }
    }
  }

  /// 取消等待中的授权；已发送的令牌交换请求不重复发送。
  @override
  void cancel() {
    _cancelled = true;
    final callback = _callback;
    if (callback != null && !callback.isCompleted) {
      callback.completeError(const BangumiOAuthException('已取消 Bangumi 网页授权'));
    }
  }

  void _checkCancelled() {
    if (_cancelled) {
      throw const BangumiOAuthException('已取消 Bangumi 网页授权');
    }
  }
}
