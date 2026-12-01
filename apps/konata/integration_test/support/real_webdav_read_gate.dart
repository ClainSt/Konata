import 'dart:async';
import 'dart:io';

/// 仅用于真实源验收：将只读 HTTP 请求转发到指定回环 CD2，隔离暂停媒体响应。
/// 不关闭宿主网络、CD2 服务或设备的其他连接，也不缓存或改写媒体字节。
final class RealWebdavReadGate {
  RealWebdavReadGate._(this._upstream, this._server)
    : _client = HttpClient()
        ..autoUncompress = false
        ..findProxy = ((_) => 'DIRECT');

  final Uri _upstream;
  final HttpServer _server;
  final HttpClient _client;
  Completer<void>? _hold;
  int blockedReadCount = 0;
  int blockedBytes = 0;
  final Set<String> methods = {};

  static const _excludedHeaders = {
    'host',
    'connection',
    'keep-alive',
    'proxy-connection',
    'transfer-encoding',
    'content-length',
    'upgrade',
    'trailer',
    'te',
  };

  static Future<RealWebdavReadGate> start(Uri upstream) async {
    if (upstream.scheme != 'http' ||
        upstream.host != '127.0.0.1' ||
        upstream.userInfo.isNotEmpty ||
        upstream.hasQuery ||
        upstream.hasFragment ||
        upstream.path.isEmpty) {
      throw ArgumentError('真实只读传输验收仅接受明确回环端点');
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final gate = RealWebdavReadGate._(upstream, server);
    server.listen(gate._forward);
    return gate;
  }

  Uri get rootUri => _upstream.replace(port: _server.port);

  void holdReads() {
    if (_hold != null) throw StateError('已有隔离读取停顿');
    _hold = Completer<void>();
  }

  void resumeReads() {
    final hold = _hold;
    _hold = null;
    hold?.complete();
  }

  Future<void> _forward(HttpRequest request) async {
    final response = request.response;
    methods.add(request.method);
    try {
      if (!const {'GET', 'HEAD', 'PROPFIND'}.contains(request.method)) {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      final target = _upstream.resolveUri(request.uri);
      final root = _upstream.path.endsWith('/')
          ? _upstream.path.substring(0, _upstream.path.length - 1)
          : _upstream.path;
      if (target.scheme != _upstream.scheme ||
          target.host != _upstream.host ||
          target.port != _upstream.port ||
          target.userInfo.isNotEmpty ||
          !(target.path == root || target.path.startsWith('$root/'))) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      final outbound = await _client.openUrl(request.method, target);
      outbound.followRedirects = false;
      request.headers.forEach((name, values) {
        if (_excludedHeaders.contains(name.toLowerCase())) return;
        for (final value in values) {
          outbound.headers.add(name, value);
        }
      });
      if (request.contentLength >= 0) {
        outbound.contentLength = request.contentLength;
      }
      if (request.contentLength != 0) {
        await outbound.addStream(request);
      }
      final incoming = await outbound.close();
      response.statusCode = incoming.statusCode;
      incoming.headers.forEach((name, values) {
        if (_excludedHeaders.contains(name.toLowerCase())) return;
        for (final value in values) {
          response.headers.add(name, value);
        }
      });
      if (incoming.contentLength >= 0) {
        response.contentLength = incoming.contentLength;
      }
      await for (final bytes in incoming) {
        final hold = _hold;
        if (request.method == 'GET' && hold != null) {
          blockedReadCount++;
          blockedBytes += bytes.length;
          await hold.future;
        }
        response.add(bytes);
        await response.flush();
      }
      await response.close();
    } on Object {
      // 跳转及关闭可能取消旧 Range 请求；终止该响应，不将异常伪装成媒体数据。
      try {
        response.statusCode = HttpStatus.badGateway;
      } on StateError {
        // 已发出响应头的请求只能结束，不能改写状态码。
      }
      try {
        await response.close();
      } on Object {
        // 对端已关闭或未写满声明的 Content-Length。
      }
    }
  }

  Future<void> close() async {
    resumeReads();
    _client.close(force: true);
    await _server.close(force: true);
  }
}
