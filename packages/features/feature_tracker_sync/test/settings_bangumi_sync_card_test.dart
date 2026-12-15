import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

final class _FakeLog implements DiagnosticLogPort {
  @override
  void clear() {}

  @override
  Future<String> buildJsonBundle() async => '{}';

  @override
  Future<String> buildTextReport() async => '';

  @override
  void logError({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    required Object error,
    StackTrace? stackTrace,
    DiagnosticSeverity severity = DiagnosticSeverity.error,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
  }) {}

  @override
  void logEvent({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    DiagnosticSeverity severity = DiagnosticSeverity.info,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void recordBreadcrumb({
    required String category,
    required String label,
    String? source,
    String? detail,
  }) {}

  @override
  void Function() registerSnapshotContributor(
    String sectionId,
    DiagnosticSnapshotContributor contributor,
  ) => () {};

  @override
  void setVerbose(bool enabled) {}

  @override
  List<DiagnosticEvent> snapshotEvents() => const <DiagnosticEvent>[];

  @override
  List<DiagnosticFaultSummary> summarizeFaults() =>
      const <DiagnosticFaultSummary>[];

  @override
  DiagnosticSummaryCounts get summaryCounts => const DiagnosticSummaryCounts(
    totalEvents: 0,
    warningCount: 0,
    errorCount: 0,
    breadcrumbCount: 0,
  );

  @override
  bool get verboseEnabled => false;
}

final class _FakeHttpClientPort implements KonataHttpClientPort {
  KonataNetworkConfig _config = const KonataNetworkConfig();

  @override
  KonataNetworkConfig get config => _config;

  @override
  void updateConfig(KonataNetworkConfig next) {
    _config = next;
  }

  @override
  void close() {}

  @override
  Future<KonataHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> getWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> post(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> postWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> sendWithFallback({
    required String method,
    required Uri primaryUri,
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );
}

final class _FakeUrlOpener implements UrlOpenerPort {
  final List<Uri> opened = <Uri>[];

  @override
  Future<bool> openExternalUrl(Uri uri) async {
    opened.add(uri);
    return true;
  }
}

final class _FakeAuthorizationFlow implements BangumiAuthorizationFlow {
  Completer<BangumiOAuthTokens>? _current;

  @override
  bool get isRunning => _current != null;

  @override
  Future<BangumiOAuthTokens> authorize() async {
    final current = _current = Completer<BangumiOAuthTokens>();
    try {
      return await current.future;
    } finally {
      _current = null;
    }
  }

  void complete() {
    _current!.complete(
      BangumiOAuthTokens(
        accessToken: 'access-test',
        refreshToken: 'refresh-test',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      ),
    );
  }

  @override
  void cancel() {
    final current = _current;
    if (current != null && !current.isCompleted) {
      current.completeError(const BangumiOAuthException('已取消 Bangumi 网页授权'));
    }
  }
}

void main() {
  for (final (size, platform) in const [
    (Size(1440, 900), KonataPlatform.windows),
    (Size(1024, 700), KonataPlatform.androidTablet),
    (Size(700, 1024), KonataPlatform.androidTablet),
    (Size(390, 780), KonataPlatform.androidPhone),
    (Size(780, 390), KonataPlatform.androidPhone),
  ]) {
    testWidgets('同一批补推部分失败时准确显示成功和暂停数，不能重复点击已暂停任务 $size', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final storage = InMemorySecureStorage();
      await storage.write(BangumiSyncConfigStore.patStorageKey, 'fixture');
      final bus = InMemoryDomainEventBus();
      addTearDown(bus.dispose);
      for (final n in [1, 2]) {
        db.userState.trackerSyncQueue.enqueue(
          TrackerSyncQueueItem(
            queueKey: 'bangumi:400602:s1:e$n',
            trackerId: 'bangumi',
            externalSubjectId: '400602',
            seasonNumber: 1,
            episodeNumber: n,
            targetStatus: 2,
            enqueuedAtMs: n,
          ),
        );
      }
      final deps = FeatureTrackerSyncDependencies(
        databases: db,
        secureStorage: storage,
        scopedPrefs: ScopedPrefsStore(db.userState),
        domainEventBus: bus,
        diagnosticLog: _FakeLog(),
        httpClient: _FakeHttpClientPort(),
        urlOpener: _FakeUrlOpener(),
        platform: platform,
        autoFlushOnEvent: false,
        rawHttpClientOverride: MockClient((request) async {
          if (request.url.path.endsWith('/episodes')) {
            return http.Response(
              jsonEncode({
                'total': 1,
                'data': [
                  {
                    'type': 2,
                    'episode': {'id': 1001, 'type': 0, 'sort': 1, 'ep': 1},
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('{"type":3}', 200);
        }),
      );
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final toastController = KonataToastController();
      addTearDown(toastController.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            featureTrackerSyncDependenciesProvider.overrideWithValue(deps),
          ],
          child: MaterialApp(
            theme: KonataTheme.darkTheme(),
            home: KonataToastScope(
              controller: toastController,
              child: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child:
                      featureTrackerSyncManifest.settingsSections.single
                              .viewBuilder(const ViewSlotContext())
                          as Widget,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final button = find.widgetWithText(KonataPillButton, '一键补推');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('待重试推送队列：1 条'), findsOneWidget);
      expect(find.text('本次补推成功 1 条，待重试 0 条，已暂停 1 条。'), findsOneWidget);
      expect(tester.widget<KonataPillButton>(button).onPressed, isNull);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Bangumi 同步卡片支持 PAT 绑定、队列计数显示与一键补推', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final secureStorage = InMemorySecureStorage();
    final scopedPrefs = ScopedPrefsStore(db.userState);
    final eventBus = InMemoryDomainEventBus();
    addTearDown(eventBus.dispose);
    final urlOpener = _FakeUrlOpener();

    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('work_ui'),
        title: '迷宫饭',
        bangumiId: 404804,
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_ui_1'),
        workId: WorkId.trusted('work_ui'),
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
      ),
    );

    Completer<void>? waitForEpisodes;
    var simulateFailure = false;
    final mockHttp = MockClient((request) async {
      if (request.url.path == '/v0/me') {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'id': 77,
              'username': 'laios',
              'nickname': '莱欧斯',
            }),
          ),
          200,
        );
      }
      if (request.url.path == '/v0/users/-/collections/404804') {
        return http.Response.bytes(
          utf8.encode(jsonEncode(<String, Object?>{'type': 3})),
          200,
        );
      }
      if (request.url.path == '/v0/users/-/collections/404804/episodes') {
        await waitForEpisodes?.future;
        if (simulateFailure) return http.Response('{}', 500);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'total': 1,
              'data': <Map<String, Object?>>[
                <String, Object?>{
                  'type': 0,
                  'episode': <String, Object?>{
                    'id': 9001,
                    'type': 0,
                    'sort': 1,
                    'ep': 1,
                  },
                },
              ],
            }),
          ),
          200,
        );
      }
      if (request.method == 'PUT' &&
          request.url.path == '/v0/users/-/collections/-/episodes/9001') {
        return http.Response('', 204);
      }
      return http.Response('{}', 404);
    });

    // 预先放入一条待重试队列项，验证界面显示数量与一键补推。
    db.userState.trackerSyncQueue.enqueue(
      const TrackerSyncQueueItem(
        queueKey: 'bangumi:404804:s1:e1',
        trackerId: 'bangumi',
        externalSubjectId: '404804',
        seasonNumber: 1,
        episodeNumber: 1,
        targetStatus: 2,
        payloadJson: '{"completed":true}',
        enqueuedAtMs: 1000,
        retryCount: 1,
        nextRetryAtMs: 999999999999,
      ),
    );

    final deps = FeatureTrackerSyncDependencies(
      databases: db,
      secureStorage: secureStorage,
      scopedPrefs: scopedPrefs,
      domainEventBus: eventBus,
      diagnosticLog: _FakeLog(),
      httpClient: _FakeHttpClientPort(),
      urlOpener: urlOpener,
      platform: KonataPlatform.windows,
      rawHttpClientOverride: mockHttp,
    );

    tester.view.physicalSize = const Size(1024, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final toastController = KonataToastController();
    addTearDown(toastController.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          featureTrackerSyncDependenciesProvider.overrideWithValue(deps),
        ],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: KonataToastScope(
            controller: toastController,
            child: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child:
                    featureTrackerSyncManifest.settingsSections.single
                            .viewBuilder(const ViewSlotContext())
                        as Widget,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Bangumi 番组计划同步'), findsOneWidget);
    expect(featureTrackerSyncManifest.settingsSections.single.title, '追踪记录');
    final wordmark = find.byKey(const ValueKey('bangumi_sync_wordmark'));
    expect(tester.getSize(wordmark), const Size(38, 38));
    final logo = find.descendant(of: wordmark, matching: find.text('bgm'));
    expect(logo, findsOneWidget);
    expect(tester.widget<Text>(logo).style?.color, KonataTheme.bangumiPink);
    expect(tester.getCenter(logo), tester.getCenter(wordmark));
    expect(find.text('待重试推送队列：1 条'), findsOneWidget);

    await tester.tap(find.text('获取 PAT'));
    await tester.pump();
    expect(urlOpener.opened.length, equals(1));

    await tester.enterText(find.byType(TextField), 'bgm_widget_pat_test');
    await tester.tap(find.text('验证并绑定 PAT'));
    await tester.pumpAndSettle();

    expect(find.text('莱欧斯 (@laios)'), findsOneWidget);
    expect(find.text('已验证并绑定：莱欧斯 (@laios)'), findsOneWidget);
    expect(
      await secureStorage.read(BangumiSyncConfigStore.patStorageKey),
      equals('bgm_widget_pat_test'),
    );

    await tester.tap(find.text('一键补推'));
    await tester.pumpAndSettle();
    expect(find.text('待重试推送队列：0 条'), findsOneWidget);
    waitForEpisodes = Completer<void>();
    final start = find.text('立即同步全库 Bangumi 进度');
    await tester.ensureVisible(start);
    await tester.pumpAndSettle();
    await tester.tap(start);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.textContaining('已处理 0 / 1 部'), findsOneWidget);
    expect(find.textContaining('正在同步  迷宫饭'), findsOneWidget);
    expect(find.text('尚未执行全库同步'), findsNothing);
    expect(find.text('验证并绑定 PAT'), findsOneWidget);
    waitForEpisodes.complete();
    await tester.pumpAndSettle();
    expect(find.text('全库同步完成'), findsOneWidget);
    expect(find.textContaining('成功 1 部'), findsOneWidget);

    Future<void> clickLabel(String label) async {
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await clickLabel('全库逐集复核');
    expect(find.text('全库同步完成'), findsOneWidget);
    await clickLabel('选择作品同步');
    await tester.enterText(find.byType(TextField).last, '404804');
    await tester.pumpAndSettle();
    await clickLabel('迷宫饭');
    simulateFailure = true;
    await clickLabel('同步所选 1 部');
    expect(find.text('同步失败'), findsOneWidget);
    simulateFailure = false;
    await clickLabel('仅重试失败的 1 部');
    expect(find.text('所选作品同步完成'), findsOneWidget);
    expect(find.text('仅重试失败的 1 部'), findsNothing);
    expect(find.textContaining('已处理 0 / 1 部'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机与窄视口下正常展示鉴权失效重绑提示且零溢出', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final secureStorage = InMemorySecureStorage();
    await secureStorage.write(
      BangumiSyncConfigStore.patStorageKey,
      'bgm_expired_ui_pat',
    );
    final scopedPrefs = ScopedPrefsStore(db.userState);
    final eventBus = InMemoryDomainEventBus();
    addTearDown(eventBus.dispose);

    db.userState.syncMeta.put(
      BangumiSyncConfigStore.authInvalidMetaKey,
      '1',
      updatedAtMs: 1000,
    );
    db.userState.syncMeta.put(
      BangumiSyncConfigStore.authErrorMetaKey,
      'Bangumi PAT 无效或已过期（401），请重新绑定',
      updatedAtMs: 1000,
    );

    final deps = FeatureTrackerSyncDependencies(
      databases: db,
      secureStorage: secureStorage,
      scopedPrefs: scopedPrefs,
      domainEventBus: eventBus,
      diagnosticLog: _FakeLog(),
      httpClient: _FakeHttpClientPort(),
      urlOpener: _FakeUrlOpener(),
      platform: KonataPlatform.androidPhone,
      rawHttpClientOverride: MockClient((_) async => http.Response('{}', 401)),
    );

    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final toastController = KonataToastController();
    addTearDown(toastController.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          featureTrackerSyncDependenciesProvider.overrideWithValue(deps),
        ],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: KonataToastScope(
            controller: toastController,
            child: const Scaffold(
              body: SingleChildScrollView(
                padding: EdgeInsets.all(12),
                child: SettingsBangumiSyncCard(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('鉴权失效需重绑'), findsOneWidget);
    expect(find.textContaining('401'), findsOneWidget);
  });
  testWidgets('窄屏网页授权可取消、暂存重试、登录并退出', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final storage = InMemorySecureStorage();
    final eventBus = InMemoryDomainEventBus();
    addTearDown(eventBus.dispose);
    final flow = _FakeAuthorizationFlow();
    var profileStatus = 502;
    var verificationCalls = 0;
    final api = MockClient((request) async {
      expect(request.url.path, '/v0/me');
      expect(request.headers['authorization'], 'Bearer access-test');
      verificationCalls++;
      return http.Response(
        jsonEncode({'id': 77, 'username': 'test', 'nickname': 'Tester'}),
        profileStatus,
      );
    });
    final deps = FeatureTrackerSyncDependencies(
      databases: db,
      secureStorage: storage,
      scopedPrefs: ScopedPrefsStore(db.userState),
      domainEventBus: eventBus,
      diagnosticLog: _FakeLog(),
      httpClient: _FakeHttpClientPort(),
      urlOpener: _FakeUrlOpener(),
      platform: KonataPlatform.androidPhone,
      rawHttpClientOverride: api,
      bangumiOAuthClient: BangumiOAuthClient(
        clientId: 'test-client',
        redirectUri: Uri.parse('http://127.0.0.1:18765/bangumi/callback'),
        httpClient: MockClient((_) async => http.Response('{}', 500)),
        delay: (_) async {},
      ),
      loadBangumiClientSecret: () async => 'test-secret',
      bangumiAuthorizationFlowOverride: flow,
    );
    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          featureTrackerSyncDependenciesProvider.overrideWithValue(deps),
        ],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: KonataToastScope(
            controller: toast,
            child: const Scaffold(
              body: SingleChildScrollView(
                padding: EdgeInsets.all(12),
                child: SettingsBangumiSyncCard(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('登录 Bangumi'), findsOneWidget);
    expect(find.text('获取 PAT'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('登录 Bangumi'));
    await tester.pumpAndSettle();
    expect(find.text('取消授权'), findsOneWidget);
    await tester.tap(find.text('取消授权'));
    await tester.pumpAndSettle();
    expect(find.text('登录 Bangumi'), findsOneWidget);
    expect(verificationCalls, 0);
    await tester.tap(find.text('登录 Bangumi'));
    await tester.pumpAndSettle();
    flow.complete();
    await tester.pumpAndSettle();
    expect(verificationCalls, 3);
    expect(find.text('授权已保存，等待验证账号。'), findsOneWidget);
    expect(find.text('待验证'), findsOneWidget);
    expect(find.textContaining('HTTP 502'), findsOneWidget);
    expect(find.text('重试账号验证'), findsOneWidget);
    profileStatus = 200;
    await tester.tap(find.text('重试账号验证'));
    await tester.pumpAndSettle();
    expect(find.text('Tester (@test)'), findsOneWidget);
    expect(find.text('退出登录'), findsOneWidget);
    expect(find.text('登录 Bangumi'), findsNothing);
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    expect(find.text('登录 Bangumi'), findsOneWidget);
    expect(await storage.read(BangumiOAuthSessionStore.storageKey), isNull);
    expect(tester.takeException(), isNull);
  });
  testWidgets('开发验收配置仅本机保存，默认遮挡且配置后开放登录', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final storage = InMemorySecureStorage();
    final eventBus = InMemoryDomainEventBus();
    addTearDown(eventBus.dispose);
    final flow = _FakeAuthorizationFlow();
    final deps = FeatureTrackerSyncDependencies(
      databases: db,
      secureStorage: storage,
      scopedPrefs: ScopedPrefsStore(db.userState),
      domainEventBus: eventBus,
      diagnosticLog: _FakeLog(),
      httpClient: _FakeHttpClientPort(),
      urlOpener: _FakeUrlOpener(),
      platform: KonataPlatform.androidPhone,
      localBangumiOAuthClientId: 'fixture-app',
      bangumiAuthorizationFlowOverride: flow,
      rawHttpClientOverride: MockClient((_) async => http.Response('{}', 500)),
    );
    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          featureTrackerSyncDependenciesProvider.overrideWithValue(deps),
        ],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: KonataToastScope(
            controller: toast,
            child: const Scaffold(
              body: SingleChildScrollView(child: SettingsBangumiSyncCard()),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await tester.tap(find.text('登录 Bangumi'));
    await tester.pumpAndSettle();
    expect(flow.isRunning, isFalse);
    await tester.enterText(field, 'fixture-local-only');
    await tester.tap(find.text('保存本机应用配置'));
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    expect(
      await storage.read(
        BangumiSyncConfigStore.localOAuthSecretKey('fixture-app'),
      ),
      'fixture-local-only',
    );
    await tester.tap(find.text('修改本机应用配置'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller?.text, isEmpty);
    await tester.tap(find.text('取消修改'));
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    await tester.tap(find.text('登录 Bangumi'));
    await tester.pumpAndSettle();
    expect(flow.isRunning, isTrue);
    await tester.tap(find.text('取消授权'));
    await tester.pumpAndSettle();
    expect(flow.isRunning, isFalse);
    expect(tester.takeException(), isNull);
  });
}
