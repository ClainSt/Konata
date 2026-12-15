import 'dart:io';

import 'package:engine_cloud_drives/engine_cloud_drives.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

void main() {
  test('媒体流复用宿主的代理协商，代理拒绝时绝不直连目标', () async {
    final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => target.close(force: true));
    var contacted = false;
    target.listen((req) async {
      contacted = true;
      await req.response.close();
    });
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
    var current = KonataNetworkConfig(
      proxyMode: ProxyMode.custom,
      proxyUrl: 'socks5://127.0.0.1:${proxy.port}',
    );
    final transport = GuangYaHttpTransport(
      config: () => current,
      configureProxy: configureCustomProxy,
    );
    addTearDown(transport.close);
    final client = transport.createClient();
    addTearDown(() => client.close(force: true));
    final url = Uri.http('127.0.0.1:${target.port}', '/stream');
    await expectLater(client.getUrl(url), throwsA(isA<HttpException>()));
    expect(received, [5, 1, 0]);
    expect(contacted, isFalse);
    current = current.copyWith(proxyUrl: 'localhost');
    expect(transport.createClient, throwsA(isA<SourceAccessException>()));
    expect(contacted, isFalse);
  });
}
