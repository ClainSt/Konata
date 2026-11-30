import 'dart:async';
import 'dart:convert';

import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  late InMemorySecureStorage storage;
  late DateTime now;
  late int accountId;
  late int profileStatus;
  late int refreshStatus;
  late int refreshCount;
  late BangumiOAuthSessionStore store;
  Completer<void>? refreshBarrier;

  BangumiOAuthTokens tokens(String suffix, {bool expired = false}) =>
      BangumiOAuthTokens(
        accessToken: 'access-$suffix',
        refreshToken: 'refresh-$suffix',
        expiresAt: now.add(Duration(minutes: expired ? -1 : 30)),
      );

  setUp(() {
    storage = InMemorySecureStorage();
    now = DateTime.utc(2026, 11, 30);
    accountId = 1;
    profileStatus = 200;
    refreshStatus = 200;
    refreshCount = 0;
    refreshBarrier = null;
    final oauth = BangumiOAuthClient(
      clientId: 'test-client',
      redirectUri: Uri.parse('http://127.0.0.1:18765/bangumi/callback'),
      clock: () => now,
      delay: (_) async {},
      httpClient: MockClient((request) async {
        refreshCount++;
        await refreshBarrier?.future;
        return http.Response(
          jsonEncode({
            'access_token': 'access-new',
            'refresh_token': 'refresh-new',
            'expires_in': 3600,
            'token_type': 'Bearer',
          }),
          refreshStatus,
        );
      }),
    );
    store = BangumiOAuthSessionStore(
      secureStorage: storage,
      oauthClient: oauth,
      apiClient: BangumiSyncClient(
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'id': accountId,
              'username': 'test',
              'nickname': 'Test',
            }),
            profileStatus,
          ),
        ),
      ),
      clock: () => now,
    );
  });

  Future<String> secret() async => 'test-runtime-secret';

  test('暂时性502保留待验证授权和原PAT，恢复后完成绑定', () async {
    await storage.write(BangumiSyncConfigStore.patStorageKey, 'old-pat');
    await store.stageAuthorization(tokens('first'));
    profileStatus = 502;
    await expectLater(
      store.confirmAuthorization(),
      throwsA(isA<BangumiApiException>()),
    );
    expect(await store.hasPendingAuthorization(), isTrue);
    expect(await store.hasSession(), isFalse);
    expect(await store.accessToken(loadClientSecret: secret), isNull);
    profileStatus = 200;
    expect((await store.confirmAuthorization(expectedAccountId: 1)).id, 1);
    expect(await store.hasPendingAuthorization(), isFalse);
    expect(await store.accessToken(loadClientSecret: secret), 'access-first');
    expect(await storage.read(BangumiSyncConfigStore.patStorageKey), 'old-pat');
  });

  test('不同账号不能覆盖现有绑定或绕过指定账号保护', () async {
    await store.stageAuthorization(tokens('first'));
    await store.confirmAuthorization(expectedAccountId: 1);
    accountId = 2;
    await store.stageAuthorization(tokens('second'));
    await expectLater(
      store.confirmAuthorization(),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(await store.accessToken(loadClientSecret: secret), 'access-first');
    expect(await store.hasPendingAuthorization(), isFalse);
  });

  test('并发刷新只交换一次并持久化完整新令牌', () async {
    await store.stageAuthorization(tokens('first', expired: true));
    await store.confirmAuthorization();
    final results = await Future.wait(
      List.generate(6, (_) => store.accessToken(loadClientSecret: secret)),
    );
    expect(results, List.filled(6, 'access-new'));
    expect(refreshCount, 1);
    final raw = (await storage.read(BangumiOAuthSessionStore.storageKey))!;
    expect(raw, contains('refresh-new'));
    expect(raw, isNot(contains('test-runtime-secret')));
    expect(raw, isNot(contains('refresh-first')));
  });

  test('刷新502不覆盖旧会话，退出不被已发出的刷新复活', () async {
    await store.stageAuthorization(tokens('first', expired: true));
    await store.confirmAuthorization();
    final before = await storage.read(BangumiOAuthSessionStore.storageKey);
    refreshStatus = 502;
    await expectLater(
      store.accessToken(loadClientSecret: secret),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(await storage.read(BangumiOAuthSessionStore.storageKey), before);
    refreshStatus = 200;
    refreshBarrier = Completer<void>();
    final renewal = store.accessToken(loadClientSecret: secret);
    final cleared = store.clear();
    refreshBarrier!.complete();
    await renewal;
    await cleared;
    expect(await store.hasSession(), isFalse);
    expect(await storage.read(BangumiOAuthSessionStore.storageKey), isNull);
  });
}
