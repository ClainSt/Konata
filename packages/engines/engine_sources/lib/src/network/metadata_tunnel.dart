import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 让连接池按目标站点复用代理隧道，避免每次查询都重新与同一站点握手。
Future<ConnectionTask<Socket>> startMetadataTunnel(
  Uri target,
  Uri proxy,
  Duration timeout,
) async {
  final task = proxy.scheme == 'https'
      ? await SecureSocket.startConnect(proxy.host, proxy.port)
      : await Socket.startConnect(proxy.host, proxy.port);
  Socket? active;
  var cancelled = false;
  void cancel() {
    cancelled = true;
    task.cancel();
    active?.destroy();
  }

  Future<Socket> connect() async {
    final socket = await task.socket;
    active = socket;
    try {
      if (cancelled) throw const SocketException('代理连接已取消');
      final host = target.host.contains(':') ? '[${target.host}]' : target.host;
      final authority = '$host:${target.port}';
      socket.write('CONNECT $authority HTTP/1.1\r\nHost: $authority\r\n\r\n');
      await _readConnectResponse(socket);
      final secure = await SecureSocket.secure(socket, host: target.host);
      active = secure;
      if (cancelled) {
        secure.destroy();
        throw const SocketException('代理连接已取消');
      }
      return secure;
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  return ConnectionTask.fromSocket(
    connect().timeout(
      timeout,
      onTimeout: () {
        cancel();
        throw TimeoutException('代理连接超时', timeout);
      },
    ),
    cancel,
  );
}

/// 仅消费代理响应头，交给安全套接字的连接必须仍处于暂停状态。
Future<void> _readConnectResponse(Socket socket) {
  final ready = Completer<void>();
  final bytes = <int>[];
  late final StreamSubscription<List<int>> sub;
  void fail() {
    if (!ready.isCompleted) {
      unawaited(sub.cancel());
      ready.completeError(const HttpException('代理隧道建立失败'));
    }
  }

  sub = socket.listen(
    (chunk) {
      bytes.addAll(chunk);
      if (bytes.length > 16384) {
        sub.pause();
        fail();
        return;
      }
      final n = bytes.length;
      if (n < 4 ||
          bytes[n - 4] != 13 ||
          bytes[n - 3] != 10 ||
          bytes[n - 2] != 13 ||
          bytes[n - 1] != 10) {
        return;
      }
      sub.pause();
      final line = latin1.decode(bytes.sublist(0, bytes.indexOf(13)));
      if (RegExp(r'^HTTP/1\.[01] 200(?: |$)').hasMatch(line)) {
        ready.complete();
      } else {
        fail();
      }
    },
    onError: (Object error) {
      fail();
    },
    onDone: fail,
  );
  return ready.future;
}
