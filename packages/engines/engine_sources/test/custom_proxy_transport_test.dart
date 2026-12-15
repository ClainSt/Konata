import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:engine_sources/engine_sources.dart';
import 'package:http/http.dart' as http;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

Future<({Uri url, List<String> direct})> _origin() async {
  final direct = <String>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((req) async {
    direct.add(req.uri.path);
    req.response.write('未经过代理');
    await req.response.close();
  });
  return (
    url: Uri.parse('http://127.0.0.1:${server.port}/catalog'),
    direct: direct,
  );
}

void main() {
  for (final enable in [true, false]) {
    test('切换代理后旧队列不能改走${enable ? '代理' : '直连'}', () async {
      final origin = await _origin();
      final proxy = await _LocalProxy.start();
      const direct = KonataNetworkConfig(proxyMode: ProxyMode.none);
      final scheduler = PriorityHttpScheduler(backgroundConcurrency: 1);
      final transport = KonataHttpClient(
        config: enable ? direct : proxy.config,
        scheduler: scheduler,
      );
      addTearDown(transport.close);
      final hold = Completer<void>();
      final entered = Completer<void>();
      final gate = scheduler.schedule(RequestPriority.background, () async {
        entered.complete();
        await hold.future;
      });
      await entered.future;
      final pending = expectLater(
        transport.get(origin.url.resolve('/old')),
        throwsA(isA<http.RequestAbortedException>()),
      );
      await Future<void>.delayed(Duration.zero);
      transport.updateConfig(enable ? proxy.config : direct);
      hold.complete();
      await gate;
      await pending;
      expect(origin.direct, isEmpty);
      expect(proxy.connections, 0);
      final response = await transport.get(origin.url.resolve('/current'));
      expect(response.statusCode, 200);
      expect(proxy.connections, enable ? 1 : 0);
      expect(origin.direct, enable ? isEmpty : equals(['/current']));
    });
  }

  test('代理卡在协议协商时释放连接，后续配置切换可立即请求', () async {
    final origin = await _origin();
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    final closed = Completer<void>();
    final received = <int>[];
    proxy.listen((socket) {
      addTearDown(socket.destroy);
      socket.listen(
        received.addAll,
        onError: (Object _) {
          socket.destroy();
        },
        onDone: () {
          if (!closed.isCompleted) closed.complete();
        },
      );
    });
    final client = KonataHttpClient(
      config: KonataNetworkConfig(
        proxyMode: ProxyMode.custom,
        proxyUrl: 'socks5://127.0.0.1:${proxy.port}',
      ),
      maxTransientTransportRetries: 0,
      primaryTimeout: const Duration(seconds: 2),
      backupTimeout: const Duration(milliseconds: 220),
    );
    addTearDown(client.close);
    await expectLater(client.get(origin.url), throwsA(anything));
    await closed.future.timeout(const Duration(seconds: 2));
    expect(received, [5, 1, 0]);
    expect(origin.direct, isEmpty);
    final next = await _LocalProxy.start();
    client.updateConfig(next.config);
    expect((await client.get(origin.url)).body, 'fixture');
    expect(origin.direct, isEmpty);
  });

  test('无法解析的自定义代理不能悄悄改成直连', () async {
    final origin = await _origin();
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(
        proxyMode: ProxyMode.custom,
        proxyUrl: 'missing-port',
      ),
      maxTransientTransportRetries: 0,
    );
    addTearDown(client.close);
    Object? error;
    try {
      await client.get(origin.url);
    } catch (e) {
      error = e;
    }
    expect(origin.direct, isEmpty);
    expect(error, isNotNull);
    expect(error.toString(), contains('代理'));
  });
  test('合法 SOCKS5 设置确实向本机代理发送协商请求', () async {
    final origin = await _origin();
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    final received = <int>[];
    proxy.listen((socket) {
      addTearDown(socket.destroy);
      socket.listen(
        (bytes) {
          received.addAll(bytes);
          socket.add([5, 255]);
        },
        onError: (Object _) {
          socket.destroy();
        },
      );
    });
    final client = KonataHttpClient(
      config: KonataNetworkConfig(
        proxyMode: ProxyMode.custom,
        proxyUrl: 'socks5://127.0.0.1:${proxy.port}',
      ),
      maxTransientTransportRetries: 0,
    );
    addTearDown(client.close);
    await expectLater(client.get(origin.url), throwsA(anything));
    expect(origin.direct, isEmpty);
    expect(received, [5, 1, 0]);
  });
  test('SOCKS5 分片响应后保留原请求路径，同一主机复用一次握手', () async {
    final origin = await _origin();
    final proxy = await _LocalProxy.start();
    final client = KonataHttpClient(
      config: proxy.config,
      maxTransientTransportRetries: 0,
    );
    addTearDown(client.close);
    for (final path in ['/catalog', '/images']) {
      final response = await client.get(origin.url.replace(path: path));
      expect(response.body, 'fixture');
    }
    expect(proxy.methods, ['GET /catalog HTTP/1.1', 'GET /images HTTP/1.1']);
    expect(proxy.connections, 1);
    expect(proxy.destinations, ['127.0.0.1:${origin.url.port}']);
    expect(origin.direct, isEmpty);
  });
  test('HTTPS 经由 SOCKS5 连接后首先校验目标证书，明文答复不能被接受', () async {
    final proxy = await _LocalProxy.start();
    final client = KonataHttpClient(
      config: proxy.config,
      maxTransientTransportRetries: 0,
    );
    addTearDown(client.close);
    await expectLater(
      client.get(Uri.https('fixture.invalid', '/private')),
      throwsA(isA<HandshakeException>()),
    );
    expect(proxy.destinations, ['fixture.invalid:443']);
    expect(proxy.tlsFirstByte, 22);
    expect(proxy.methods, isEmpty);
  });
  test('对代理使用 HTTPS 时不在传输加密前发出 HTTP 请求', () async {
    final origin = await _origin();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final seen = <int>[];
    server.listen((socket) {
      addTearDown(socket.destroy);
      socket.listen(
        (bytes) {
          seen.addAll(bytes);
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n');
          unawaited(socket.close());
        },
        onError: (Object _) {
          socket.destroy();
        },
      );
    });
    final client = KonataHttpClient(
      config: KonataNetworkConfig(
        proxyMode: ProxyMode.custom,
        proxyUrl: 'https://127.0.0.1:${server.port}',
      ),
      maxTransientTransportRetries: 0,
    );
    addTearDown(client.close);
    await expectLater(
      client.get(origin.url),
      throwsA(isA<HandshakeException>()),
    );
    expect(seen.first, 22);
    expect(origin.direct, isEmpty);
  });

  test('显式默认端口仍是有效代理，缺少端口和无效代理绝不改用直连', () {
    for (final input in [
      'http://127.0.0.1:80',
      '[::1]:80',
      'https://localhost:443',
      'socks://localhost:1080',
    ]) {
      expect(
        KonataNetworkConfig.normalizeEndpoint(input, proxy: true),
        isNotNull,
        reason: input,
      );
    }
    for (final input in [
      'http://127.0.0.1',
      'http://[::1]',
      '127.0.0.1:0',
      'https://localhost:65536',
      'socks://localhost',
      'localhost:8080/extra',
    ]) {
      expect(
        KonataNetworkConfig.normalizeEndpoint(input, proxy: true),
        isNull,
        reason: input,
      );
    }
  });
}

/// 仅用内存答复请求，不会向测试指定的域名或端口发起连接。
final class _LocalProxy {
  _LocalProxy(this.server);
  final ServerSocket server;
  final destinations = <String>[];
  final methods = <String>[];
  int connections = 0;
  int? tlsFirstByte;
  KonataNetworkConfig get config => KonataNetworkConfig(
    proxyMode: ProxyMode.custom,
    proxyUrl: 'socks5://127.0.0.1:${server.port}',
  );
  static Future<_LocalProxy> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final proxy = _LocalProxy(server);
    server.listen(proxy._handle);
    return proxy;
  }

  void _handle(Socket socket) {
    addTearDown(socket.destroy);
    connections++;
    var state = 0;
    final pending = <int>[];
    socket.listen(
      (bytes) async {
        pending.addAll(bytes);
        if (state == 0) {
          if (pending.length < 3) return;
          expect(pending, [5, 1, 0]);
          pending.clear();
          state++;
          socket.add([5]);
          await socket.flush();
          await Future<void>.delayed(const Duration(milliseconds: 3));
          socket.add([0]);
          return;
        }
        if (state == 1) {
          if (pending.length < 5) return;
          expect(pending.take(3), [5, 1, 0]);
          final isHost = pending[3] == 3;
          final length = isHost ? pending[4] + 7 : 10;
          if (pending.length < length) return;
          final host = isHost
              ? ascii.decode(pending.sublist(5, length - 2))
              : pending.sublist(4, 8).join('.');
          final port = pending[length - 2] * 256 + pending[length - 1];
          destinations.add('$host:$port');
          pending.clear();
          state++;
          socket.add([5, 0, 0, 3]);
          await socket.flush();
          await Future<void>.delayed(const Duration(milliseconds: 3));
          socket.add([1, 65, 0, 1]);
          return;
        }
        if (pending.first == 22) {
          tlsFirstByte = pending.first;
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n');
          await socket.close();
          return;
        }
        final request = latin1.decode(pending);
        if (!request.endsWith('\r\n\r\n')) return;
        methods.add(request.split('\r\n').first);
        pending.clear();
        socket.write(
          'HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: keep-alive\r\n\r\nfixture',
        );
      },
      onError: (Object _) {
        socket.destroy();
      },
    );
  }
}
