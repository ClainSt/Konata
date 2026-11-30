import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';

final class _Browser implements UrlOpenerPort {
  _Browser(this.open);
  final Future<bool> Function(Uri) open;

  @override
  Future<bool> openExternalUrl(Uri uri) => open(uri);
}

void main() {
  late Uri redirect;
  late int exchanges;

  setUp(() async {
    final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    redirect = Uri.parse('http://127.0.0.1:${probe.port}/bangumi/callback');
    await probe.close();
    exchanges = 0;
  });

  BangumiBrowserAuthorization flow(
    UrlOpenerPort browser, {
    Duration timeout = const Duration(seconds: 2),
  }) => BangumiBrowserAuthorization(
    client: BangumiOAuthClient(
      clientId: 'test-client',
      redirectUri: redirect,
      httpClient: MockClient((request) async {
        exchanges++;
        expect(request.bodyFields['code'], 'test-code');
        return http.Response(
          jsonEncode({
            'access_token': 'test-access',
            'refresh_token': 'test-refresh',
            'expires_in': 3600,
            'token_type': 'Bearer',
          }),
          200,
        );
      }),
    ),
    urlOpener: browser,
    loadClientSecret: () async => 'test-secret',
    timeout: timeout,
  );

  test('真实回环拒绝错误状态，仅交换有效回调一次', () async {
    final client = http.Client();
    addTearDown(client.close);
    final auth = flow(
      _Browser((uri) async {
        final bad = await client.get(
          redirect.replace(
            queryParameters: {'code': 'test-code', 'state': 'wrong'},
          ),
        );
        expect(bad.statusCode, 400);
        expect(exchanges, 0);
        final good = await client.get(
          redirect.replace(
            queryParameters: {
              'code': 'test-code',
              'state': uri.queryParameters['state']!,
            },
          ),
        );
        expect(good.statusCode, 200);
        expect(good.headers['cache-control'], 'no-store');
        return true;
      }),
    );
    final tokens = await auth.authorize();
    expect(tokens.accessToken, 'test-access');
    expect(exchanges, 1);
    expect(auth.isRunning, isFalse);
    final reusable = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      redirect.port,
    );
    await reusable.close();
  });

  test('取消等待释放监听端口，不发起令牌交换', () async {
    final opened = Completer<void>();
    final auth = flow(
      _Browser((_) async {
        opened.complete();
        return true;
      }),
    );
    final pending = auth.authorize();
    final checked = expectLater(pending, throwsA(isA<BangumiOAuthException>()));
    await opened.future;
    auth.cancel();
    await checked;
    expect(auth.isRunning, isFalse);
    expect(exchanges, 0);
    final reusable = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      redirect.port,
    );
    await reusable.close();
  });

  test('浏览器打开失败和授权超时不交换令牌', () async {
    final failed = flow(_Browser((_) async => false));
    await expectLater(
      failed.authorize(),
      throwsA(isA<BangumiOAuthException>()),
    );
    final timed = flow(
      _Browser((_) async => true),
      timeout: const Duration(milliseconds: 60),
    );
    await expectLater(timed.authorize(), throwsA(isA<BangumiOAuthException>()));
    expect(exchanges, 0);
    expect(timed.isRunning, isFalse);
  });
}
