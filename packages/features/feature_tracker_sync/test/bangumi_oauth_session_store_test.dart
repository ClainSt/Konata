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

  test('开发应用凭据独立存入安全仓库，不写入同步配置', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final config = BangumiSyncConfigStore(
      scopedPrefs: ScopedPrefsStore(db.userState),
      secureStorage: storage,
      syncMetaDao: db.userState.syncMeta,
      localOAuthClientId: 'test-app',
    );
    expect(await config.hasLocalOAuthSecret(), isFalse);
    await expectLater(
      config.saveLocalOAuthSecret('  '),
      throwsA(isA<BangumiOAuthException>()),
    );
    await config.saveLocalOAuthSecret('fixture-only');
    expect(await config.hasLocalOAuthSecret(), isTrue);
    expect(
      await storage.read(
        BangumiSyncConfigStore.localOAuthSecretKey('test-app'),
      ),
      'fixture-only',
    );
    expect(
      jsonEncode(config.readConfig().toJson()),
      isNot(contains('fixture-only')),
    );
    expect(
      db.userState.syncMeta.readAllMap().values,
      isNot(contains('fixture-only')),
    );
    expect(await config.hasToken(), isFalse);
  });

  test('同步配置优先使用网页会话，暂时失败不回退旧凭据', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final config = BangumiSyncConfigStore(
      scopedPrefs: ScopedPrefsStore(db.userState),
      secureStorage: storage,
      syncMetaDao: db.userState.syncMeta,
      oauthSession: store,
      loadClientSecret: secret,
    );
    await config.saveToken('old-pat');
    expect(await config.readToken(), 'old-pat');
    await store.stageAuthorization(tokens('first', expired: true));
    expect(await config.readToken(), 'old-pat');
    await store.confirmAuthorization(expectedAccountId: 1);
    expect(await config.hasToken(), isTrue);
    expect(refreshCount, 0);
    refreshStatus = 502;
    await expectLater(
      config.readToken(),
      throwsA(
        isA<BangumiApiException>().having(
          (error) => error.retryable,
          '可重试',
          isTrue,
        ),
      ),
    );
    expect(await config.readLegacyToken(), 'old-pat');
    refreshStatus = 401;
    await expectLater(config.readToken(), throwsA(isA<BangumiAuthException>()));
    refreshStatus = 200;
    expect(await config.readToken(), 'access-new');
    await expectLater(
      config.saveToken('other-pat'),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(await config.readLegacyToken(), 'old-pat');
    await config.deleteToken();
    expect(await config.hasToken(), isFalse);
    expect(await store.hasPendingAuthorization(), isFalse);
    expect(await config.readLegacyToken(), isNull);
  });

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
