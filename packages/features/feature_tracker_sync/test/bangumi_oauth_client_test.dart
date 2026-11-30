import 'dart:async';
import 'dart:convert';

import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final redirect = Uri.parse('http://127.0.0.1:18765/bangumi/callback');
  final now = DateTime.utc(2026, 11, 30);
  BangumiOAuthClient create(
    http.Client client, {
    Future<void> Function(Duration)? delay,
  }) => BangumiOAuthClient(
    clientId: 'test-client',
    redirectUri: redirect,
    httpClient: client,
    clock: () => now,
    delay: delay,
  );

  Uri callback(
    BangumiAuthorizationRequest request, {
    String code = 'test-code',
  }) => redirect.replace(
    queryParameters: {
      'code': code,
      'state': request.uri.queryParameters['state']!,
    },
  );
  http.Response tokenResponse() => http.Response(
    jsonEncode({
      'access_token': 'test-access',
      'refresh_token': 'test-refresh',
      'token_type': 'Bearer',
      'expires_in': 604800,
    }),
    200,
  );

  test('官方授权地址不含密钥，随机校验值彼此独立', () {
    final client = create(MockClient((_) async => tokenResponse()));
    final a = client.begin();
    final b = client.begin();
    expect(a.uri.host, 'bgm.tv');
    expect(a.uri.path, '/oauth/authorize');
    expect(a.uri.queryParameters['redirect_uri'], redirect.toString());
    expect(
      a.uri.queryParameters['state'],
      isNot(b.uri.queryParameters['state']),
    );
    expect(a.uri.queryParameters.containsKey('client_secret'), isFalse);
  });

  test('错误回调与重复授权码不能发起交换', () async {
    var calls = 0;
    final client = create(
      MockClient((_) async {
        calls++;
        return tokenResponse();
      }),
    );
    final req = client.begin();
    expect(
      () => client.exchange(
        request: req,
        callback: callback(req).replace(host: 'example.invalid'),
        clientSecret: 'test-secret',
      ),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(
      () => client.exchange(
        request: req,
        callback: redirect.replace(
          queryParameters: {'code': 'test-code', 'state': 'incorrect'},
        ),
        clientSecret: 'test-secret',
      ),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(calls, 0);
    final tokens = await client.exchange(
      request: req,
      callback: callback(req),
      clientSecret: 'test-secret',
    );
    expect(tokens.expiresAt, now.add(const Duration(days: 7)));
    expect(calls, 1);
    expect(
      () => client.exchange(
        request: req,
        callback: callback(req),
        clientSecret: 'test-secret',
      ),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(calls, 1);
  });

  test('交换与刷新均只向官方端点发送且禁止跳转', () async {
    final grants = <String>[];
    final client = create(
      MockClient((request) async {
        expect(request.url, Uri.parse('https://bgm.tv/oauth/access_token'));
        expect(request.followRedirects, isFalse);
        expect(request.bodyFields['client_secret'], 'test-secret');
        expect(request.bodyFields['redirect_uri'], redirect.toString());
        grants.add(request.bodyFields['grant_type']!);
        return tokenResponse();
      }),
    );
    final req = client.begin();
    final tokens = await client.exchange(
      request: req,
      callback: callback(req),
      clientSecret: 'test-secret',
    );
    final next = await client.refresh(
      current: tokens,
      clientSecret: 'test-secret',
    );
    expect(next.refreshToken, 'test-refresh');
    expect(grants, ['authorization_code', 'refresh_token']);
  });

  test('授权服务502不重放交换，错误内容不泄漏凭据', () async {
    var calls = 0;
    final client = create(
      MockClient((_) async {
        calls++;
        return http.Response('test-secret test-code', 502);
      }),
    );
    final req = client.begin();
    await expectLater(
      client.exchange(
        request: req,
        callback: callback(req),
        clientSecret: 'test-secret',
      ),
      throwsA(
        isA<BangumiOAuthException>()
            .having((e) => e.retryable, '可重试', true)
            .having((e) => e.toString(), '脱敏', isNot(contains('test-secret'))),
      ),
    );
    expect(calls, 1);
  });

  test('慢链路耗尽验证预算后立即返回，不叠加重试', () async {
    var calls = 0;
    final pending = Completer<http.Response>();
    final api = BangumiSyncClient(
      httpClient: MockClient((_) {
        calls++;
        return pending.future;
      }),
    );
    final client = BangumiOAuthClient(
      clientId: 'test-client',
      redirectUri: redirect,
      httpClient: MockClient((_) async => tokenResponse()),
      verificationBudget: const Duration(milliseconds: 80),
    );
    try {
      await expectLater(
        client.verifyAccount(
          api,
          BangumiOAuthTokens(
            accessToken: 'test-access',
            refreshToken: 'test-refresh',
            expiresAt: now.add(const Duration(days: 7)),
          ),
        ),
        throwsA(
          isA<BangumiApiException>().having((e) => e.retryable, '可重试', true),
        ),
      );
      expect(calls, 1);
    } finally {
      pending.complete(http.Response('{}', 502));
    }
  });

  test('账号验证429不在前台重复请求', () async {
    var calls = 0;
    final api = BangumiSyncClient(
      httpClient: MockClient((_) async {
        calls++;
        return http.Response('{}', 429);
      }),
    );
    final client = create(MockClient((_) async => tokenResponse()));
    await expectLater(
      client.verifyAccount(
        api,
        BangumiOAuthTokens(
          accessToken: 'test-access',
          refreshToken: 'test-refresh',
          expiresAt: now.add(const Duration(days: 7)),
        ),
      ),
      throwsA(
        isA<BangumiApiException>().having((e) => e.statusCode, '限流', 429),
      ),
    );
    expect(calls, 1);
  });

  test('读取账号遇到502自动退避，保留当前令牌', () async {
    var calls = 0;
    final delays = <Duration>[];
    final api = BangumiSyncClient(
      httpClient: MockClient((request) async {
        expect(request.url, Uri.parse('https://api.bgm.tv/v0/me'));
        expect(request.headers['authorization'], 'Bearer test-access');
        calls++;
        if (calls < 3) return http.Response('temporary', 502);
        return http.Response(
          '{"id":1,"username":"tester","nickname":"Tester"}',
          200,
        );
      }),
    );
    final client = create(
      MockClient((_) async => tokenResponse()),
      delay: (duration) async {
        delays.add(duration);
      },
    );
    final profile = await client.verifyAccount(
      api,
      BangumiOAuthTokens(
        accessToken: 'test-access',
        refreshToken: 'test-refresh',
        expiresAt: now.add(const Duration(days: 7)),
      ),
    );
    expect(profile.id, 1);
    expect(calls, 3);
    expect(delays, [const Duration(seconds: 1), const Duration(seconds: 2)]);
  });
}
