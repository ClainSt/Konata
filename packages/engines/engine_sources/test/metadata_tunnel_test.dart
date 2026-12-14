import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:engine_sources/engine_sources.dart';
import 'package:http/http.dart' as http;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

void main() {
  test('切换代理后按新配置建立隧道，拒绝连接时不直连或泄漏请求凭据', () async {
    final requests = <String>[];
    Future<KonataNetworkConfig> bindProxy() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        requests.add(
          '${server.port} ${request.method} ${request.headers.host}',
        );
        expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
        expect(request.uri.toString(), isNot(contains('private_marker')));
        request.response.statusCode = HttpStatus.proxyAuthenticationRequired;
        await request.response.close();
      });
      return KonataNetworkConfig(
        proxyMode: ProxyMode.custom,
        proxyUrl: '127.0.0.1:${server.port}',
      );
    }

    final first = await bindProxy();
    final second = await bindProxy();
    final client = KonataHttpClient(
      config: first,
      maxTransientTransportRetries: 0,
    );
    addTearDown(client.close);
    for (final config in [first, second]) {
      if (config == second) client.updateConfig(config);
      await expectLater(
        client.getWithFallback(
          Uri.https('api.tmdb.org', '/3/configuration', {
            'api_key': 'private_marker',
          }),
          headers: {HttpHeaders.authorizationHeader: 'Bearer private_marker'},
        ),
        throwsA(isA<http.ClientException>()),
      );
      expect(
        requests.last,
        '${Uri.parse('http://${config.proxyUrl}').port} CONNECT api.tmdb.org',
      );
    }
    expect(requests, hasLength(2));
  });
  test('代理分片返回成功后必须先执行加密握手，拒绝明文响应', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final firstByte = Completer<int>();
    server.listen((socket) {
      addTearDown(socket.destroy);
      var sent = false;
      socket.listen(
        (data) async {
          if (!sent) {
            expect(
              ascii.decode(data),
              startsWith('CONNECT api.bgm.tv:443 HTTP/1.1'),
            );
            sent = true;
            socket.write('HTTP/1.1 200 OK\r\n');
            await socket.flush();
            socket.write('\r\n');
          } else if (!firstByte.isCompleted) {
            firstByte.complete(data.first);
            socket.write('HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n');
            await socket.close();
          }
        },
        onError: (Object _) {
          socket.destroy();
        },
      );
    });
    final client = KonataHttpClient(
      config: KonataNetworkConfig(
        proxyMode: ProxyMode.custom,
        proxyUrl: '127.0.0.1:${server.port}',
      ),
      maxTransientTransportRetries: 0,
    );
    addTearDown(client.close);
    await expectLater(
      client.getWithFallback(Uri.https('api.bgm.tv', '/v0/subjects/51')),
      throwsA(isA<HandshakeException>()),
    );
    expect(await firstByte.future, 22);
  });
}
