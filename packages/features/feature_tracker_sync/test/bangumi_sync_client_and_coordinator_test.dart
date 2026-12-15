import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:feature_tracker_sync/src/data/bangumi_local_credential_unavailable.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

final class _RecordedLog implements DiagnosticLogPort {
  final List<String> capturedMessages = <String>[];

  @override
  void clear() => capturedMessages.clear();

  @override
  Future<String> buildJsonBundle() async => '{}';

  @override
  Future<String> buildTextReport() async => capturedMessages.join('\n');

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
  }) {
    capturedMessages.add('$code|$message|${error.toString()}|$context');
  }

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
  }) {
    capturedMessages.add('$code|$message|${error ?? ''}|$context');
  }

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

final class _StubHttpClientPort implements KonataHttpClientPort {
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

final class _StubUrlOpener implements UrlOpenerPort {
  final List<Uri> opened = <Uri>[];

  @override
  Future<bool> openExternalUrl(Uri uri) async {
    opened.add(uri);
    return true;
  }
}

final class _CustomTrackerProvider implements ProgressTrackerProvider {
  _CustomTrackerProvider({required this.id, required this.name});

  final String id;
  final String name;
  final List<TrackerProgressPayload> pushed = <TrackerProgressPayload>[];

  @override
  String get trackerId => id;

  @override
  String get displayName => name;

  @override
  Future<bool> isConfigured() async => true;

  @override
  Future<TrackerSyncResult> pushProgress(TrackerProgressPayload payload) async {
    pushed.add(payload);
    return const TrackerSyncResult.succeeded(remoteSummary: 'ok');
  }
}

http.Response _jsonResponse(Object payload, {int statusCode = 200}) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(payload)),
    statusCode,
    headers: const <String, String>{'content-type': 'application/json'},
  );
}

final class _FaultingTrackerVault implements SecureStoragePort {
  String? token = 'fixture-existing-pat';
  bool unreadable = true;
  int mutations = 0;
  @override
  Future<String?> read(String key) async {
    if (unreadable) throw StateError('synthetic-sensitive-pat-error');
    return token;
  }

  @override
  Future<void> write(String key, String? value) async {
    mutations++;
    unreadable = false;
    token = value;
  }

  @override
  Future<void> delete(String key) => write(key, null);
  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async => {};
}

final class _FaultingOAuthVault implements SecureStoragePort {
  _FaultingOAuthVault(this.delegate);
  final InMemorySecureStorage delegate;
  int? readsBeforeFailure;

  @override
  Future<String?> read(String key) async {
    final remaining = readsBeforeFailure;
    if (key == BangumiOAuthSessionStore.storageKey && remaining != null) {
      if (remaining == 0) throw StateError('synthetic-sensitive-oauth-error');
      readsBeforeFailure = remaining - 1;
    }
    return delegate.read(key);
  }

  @override
  Future<void> write(String key, String? value) => delegate.write(key, value);

  @override
  Future<void> delete(String key) => delegate.delete(key);

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) =>
      delegate.readAllWithPrefix(prefix);
}

void main() {
  late KonataDatabaseBundle db;
  late InMemorySecureStorage secureStorage;
  late ScopedPrefsStore scopedPrefs;
  late InMemoryDomainEventBus eventBus;
  late _RecordedLog log;

  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    secureStorage = InMemorySecureStorage();
    scopedPrefs = ScopedPrefsStore(db.userState);
    eventBus = InMemoryDomainEventBus();
    log = _RecordedLog();

    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('work_1'),
        title: '葬送的芙莉莲',
        bangumiId: 400602,
        tmdbMediaType: TmdbMediaType.tv,
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_1'),
        workId: WorkId.trusted('work_1'),
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
        title: '冒险的终点',
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_2'),
        workId: WorkId.trusted('work_1'),
        seasonNumber: 1,
        episodeNumber: 2,
        category: EpisodeCategory.main,
        title: '就算不是魔法也没关系',
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_sp'),
        workId: WorkId.trusted('work_1'),
        seasonNumber: 0,
        episodeNumber: 1,
        category: EpisodeCategory.extra,
        extraType: ExtraKind.sp,
        title: '特典',
      ),
    );
  });

  tearDown(() async {
    await eventBus.dispose();
    await db.close();
  });

  Future<TrackerSyncCoordinator> createSync(
    MockClient mock, {
    DateTime Function()? clock,
    Duration? autoFlushInterval,
  }) async {
    await secureStorage.write(
      BangumiSyncConfigStore.patStorageKey,
      'test_only',
    );
    final client = BangumiSyncClient(httpClient: mock, diagnosticLog: log);
    addTearDown(client.close);
    final coordinator = TrackerSyncCoordinator(
      databases: db,
      domainEventBus: eventBus,
      diagnosticLog: log,
      configStore: BangumiSyncConfigStore(
        scopedPrefs: scopedPrefs,
        secureStorage: secureStorage,
        syncMetaDao: db.userState.syncMeta,
      ),
      client: client,
      clock: clock,
      autoFlushInterval: autoFlushInterval,
    );
    addTearDown(coordinator.dispose);
    await coordinator.reload();
    return coordinator;
  }

  const completion = EpisodeCompletionChangedEvent(
    workId: WorkId.trusted('work_1'),
    episodeId: EpisodeId.trusted('ep_1'),
    completed: true,
    occurredAtMs: 1,
  );

  http.Response watchedEpisode() => _jsonResponse({
    'total': 1,
    'data': [
      {
        'type': 2,
        'episode': {'id': 1001, 'type': 0, 'sort': 1, 'ep': 1},
      },
    ],
  });

  testWidgets('离线完播到达退避时间后自动补推，无需新的完播事件或手动触发', (tester) async {
    final requests = <String>[];
    final c = await createSync(
      MockClient((request) async {
        requests.add(request.method);
        if (requests.length == 1) throw const SocketException('离线');
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
      clock: tester.binding.clock.now,
    );
    eventBus.publish(completion);
    await tester.pump();
    expect(c.pendingBangumiItems.single.retryCount, 1);
    await tester.pump(const Duration(seconds: 29));
    expect(requests, ['GET']);
    await tester.pump(const Duration(seconds: 1));
    expect(c.pendingCount, 0);
    expect(requests, ['GET', 'GET', 'GET']);
    await tester.pump(const Duration(minutes: 5));
    expect(requests, hasLength(3));
  });

  testWidgets('同步开关关闭后定时补推保留积压，开启后恢复', (tester) async {
    var attempts = 0;
    final c = await createSync(
      MockClient((request) async {
        if (++attempts == 1) throw const SocketException('离线');
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
      clock: tester.binding.clock.now,
      autoFlushInterval: const Duration(seconds: 10),
    );
    eventBus.publish(completion);
    await tester.pump();
    expect(c.pendingCount, 1);
    await c.updateConfig(c.config.copyWith(enabled: false));
    await tester.pump(const Duration(seconds: 40));
    expect(attempts, 1);
    expect(c.pendingCount, 1);
    await c.updateConfig(c.config.copyWith(enabled: true));
    await tester.pump(const Duration(seconds: 10));
    expect(c.pendingCount, 0);
    expect(attempts, 3);
  });

  testWidgets('后台读取分集时关闭自动同步，未提交的进度保留原重试次数', (tester) async {
    final gate = Completer<void>();
    final methods = <String>[];
    final c = await createSync(
      MockClient((request) async {
        methods.add(request.method);
        if (request.url.path.endsWith('/episodes')) {
          await gate.future;
          return _jsonResponse({
            'total': 1,
            'data': [
              {
                'type': 0,
                'episode': {'id': 1001, 'type': 0, 'sort': 1, 'ep': 1},
              },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
      clock: tester.binding.clock.now,
    );
    eventBus.publish(completion);
    await tester.pump();
    expect(methods, ['GET', 'GET']);
    await c.updateConfig(c.config.copyWith(autoSyncOnEpisodeComplete: false));
    gate.complete();
    await tester.pump(const Duration(minutes: 5));
    expect(methods, ['GET', 'GET']);
    expect(c.pendingBangumiItems.single.retryCount, 0);
    expect(await c.flushDueQueue(), 1);
    expect(methods.last, 'PUT');
  });

  test('条目编号包含 403 时缺集只暂停该条，不拦截同一账号后续补推', () async {
    final c = await createSync(
      MockClient((request) async {
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
    );
    for (final (subject, episode) in [('403123', 2), ('400602', 1)]) {
      db.userState.trackerSyncQueue.enqueue(
        TrackerSyncQueueItem(
          queueKey: 'bangumi:$subject:s1:e$episode',
          trackerId: 'bangumi',
          externalSubjectId: subject,
          seasonNumber: 1,
          episodeNumber: episode,
          targetStatus: 2,
          enqueuedAtMs: 3 - episode,
        ),
      );
    }
    expect(await c.flushDueQueue(), 1);
    expect(c.authInvalid, isFalse);
    expect(c.pausedPendingCount, 1);
    expect(c.pendingBangumiItems.single.externalSubjectId, '403123');
    expect(
      db.userState.syncMeta.get(BangumiSyncConfigStore.authInvalidMetaKey),
      isNull,
    );
  });

  test('验证新 PAT 失败保留旧绑定，原凭据被拒绝时才暂停同步', () async {
    var activeValid = true;
    final c = await createSync(
      MockClient((request) async {
        if (request.headers['Authorization'] != 'Bearer bound-test-pat' ||
            !activeValid) {
          return _jsonResponse({}, statusCode: 401);
        }
        if (request.url.path == '/v0/me') {
          return _jsonResponse({'id': 77, 'username': 'bound'});
        }
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
    );
    await c.bindAndVerifyToken('bound-test-pat');
    await expectLater(
      c.bindAndVerifyToken('invalid-test-pat'),
      throwsA(isA<BangumiAuthException>()),
    );
    expect(c.config.verifiedProfile?.id, 77);
    expect(c.authInvalid, isFalse);
    expect(
      db.userState.syncMeta
          .get(BangumiSyncConfigStore.authInvalidMetaKey)
          ?.value,
      '0',
    );
    eventBus.publish(completion);
    await c.waitForIdle();
    expect(c.pendingCount, 0);
    activeValid = false;
    await expectLater(
      c.bindAndVerifyToken('bound-test-pat'),
      throwsA(isA<BangumiAuthException>()),
    );
    expect(c.authInvalid, isTrue);
  });

  test('离线入队后关闭自动标记看过，手动补推尊重当前设置', () async {
    var online = false;
    final writes = <String>[];
    final c = await createSync(
      MockClient((request) async {
        if (!online) throw const SocketException('离线');
        if (request.method != 'GET') writes.add(request.method);
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
    );
    db.userState.playbackRecords.upsert(
      const PlaybackRecordEntity(
        id: 'other',
        workId: WorkId.trusted('work_1'),
        episodeId: EpisodeId.trusted('ep_2'),
        variantId: VariantId.trusted('v2'),
        playedAtMs: 1,
        isCompleted: true,
      ),
    );
    eventBus.publish(completion);
    await c.waitForIdle();
    expect(c.pendingCount, 1);
    await c.updateConfig(c.config.copyWith(autoMarkCollectionCompleted: false));
    online = true;
    expect(await c.flushDueQueue(includeBackoffScheduled: true), 1);
    expect(writes, isEmpty);
  });

  testWidgets('启动后按原到期时间补推，手动同时触发也只提交一次', (tester) async {
    final clock = tester.binding.clock;
    final start = clock.now().millisecondsSinceEpoch;
    db.userState.trackerSyncQueue.enqueue(
      TrackerSyncQueueItem(
        queueKey: 'bangumi:400602:s1:e1',
        trackerId: 'bangumi',
        externalSubjectId: '400602',
        seasonNumber: 1,
        episodeNumber: 1,
        targetStatus: 2,
        enqueuedAtMs: start - 20000,
        retryCount: 1,
        nextRetryAtMs: start + 10000,
      ),
    );
    final gate = Completer<void>();
    final methods = <String>[];
    final c = await createSync(
      MockClient((request) async {
        methods.add(request.method);
        await gate.future;
        if (request.url.path.endsWith('/episodes')) {
          return _jsonResponse({
            'total': 1,
            'data': [
              {
                'type': 0,
                'episode': {'id': 1001, 'type': 0, 'sort': 1, 'ep': 1},
              },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
      clock: clock.now,
    );
    await tester.pump(const Duration(seconds: 9));
    expect(methods, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(methods, ['GET']);
    final manual = c.flushDueQueue(includeBackoffScheduled: true);
    await tester.pump(const Duration(seconds: 2));
    expect(methods, ['GET']);
    gate.complete();
    await tester.pump();
    expect(await manual, 0);
    expect(c.pendingCount, 0);
    expect(methods, ['GET', 'GET', 'PUT']);
  });

  testWidgets('持续离线达到重试上限后停止唤醒，保留待处理记录', (tester) async {
    var attempts = 0;
    final c = await createSync(
      MockClient((request) async {
        attempts++;
        return _jsonResponse({}, statusCode: 503);
      }),
      clock: tester.binding.clock.now,
    );
    eventBus.publish(completion);
    await tester.pump();
    for (final seconds in [30, 120, 600, 1800, 1800]) {
      final before = attempts;
      await tester.pump(Duration(seconds: seconds - 1));
      expect(attempts, before);
      await tester.pump(const Duration(seconds: 1));
      expect(attempts, before + 1);
    }
    expect(c.pausedPendingCount, 1);
    await tester.pump(const Duration(days: 1));
    expect(attempts, TrackerSyncCoordinator.maxRetryAttempts);
    expect(c.authInvalid, isFalse);
  });

  test('分集推送请求期间改绑作品，保留成功推送数并停止回写和收藏', () async {
    const work = WorkId.trusted('work_1');
    const second = EpisodeId.trusted('ep_2');
    db.userState.playbackRecords.upsert(
      const PlaybackRecordEntity(
        id: 'completed',
        workId: work,
        episodeId: EpisodeId.trusted('ep_1'),
        variantId: VariantId.trusted('v1'),
        playedAtMs: 1,
        isCompleted: true,
      ),
    );
    final writes = <String>[];
    final c = await createSync(
      MockClient((request) async {
        if (request.method != 'GET') writes.add(request.method);
        if (request.method == 'PATCH') {
          db.library.works.upsert(
            const WorkRecord(id: work, title: '重新绑定后', bangumiId: 9001),
          );
          return http.Response('', 204);
        }
        if (request.url.path.endsWith('/episodes')) {
          return _jsonResponse({
            'total': 2,
            'data': [
              for (final i in [1, 2])
                {
                  'type': i == 1 ? 0 : 2,
                  'episode': {'id': 1000 + i, 'type': 0, 'sort': i, 'ep': i},
                },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
    );
    final report = await c.syncWork(work);
    expect(report.pushedEpisodes, 1);
    expect(report.pulledEpisodes, 0);
    expect(report.skippedReason, isNotNull);
    expect(db.userState.playbackRecords.findLatestByEpisode(second), isNull);
    expect(writes, ['PATCH']);
  });

  for (final n in [500, 501]) {
    test('重绑恢复 $n 条', () async {
      final c = await createSync(
        MockClient(
          (req) async => _jsonResponse({
            'id': 42,
            'username': 'fixture',
            'nickname': '测试',
          }),
        ),
      );
      await c.bindAndVerifyToken('fake-account');
      final dao = db.userState.trackerSyncQueue;
      const paused = TrackerSyncCoordinator.nonRetryableNextRetryAtMs;
      for (var i = 1; i <= n; i++) {
        dao.enqueue(
          TrackerSyncQueueItem(
            queueKey: 'bangumi:400602:s1:e$i',
            trackerId: 'bangumi',
            externalSubjectId: '400602',
            seasonNumber: 1,
            episodeNumber: i,
            targetStatus: 2,
            payloadJson: '{"completed":true}',
            enqueuedAtMs: 100 + i,
            retryCount: 1,
            nextRetryAtMs: paused,
          ),
        );
      }
      await c.bindAndVerifyToken('fake-rebound');
      final ready = dao
          .listDueForTracker('bangumi', nowMs: paused - 1, limit: 999)
          .length;
      expect(ready, n);
      expect(c.pendingCount, n);
    });
  }
  test('整部看过补齐未标集，断点和特典不动，再次同步不反推', () async {
    final records = db.userState.playbackRecords;
    records.upsert(
      const PlaybackRecordEntity(
        id: 'partial',
        workId: WorkId.trusted('work_1'),
        episodeId: EpisodeId.trusted('ep_2'),
        variantId: VariantId.trusted('v'),
        playedAtMs: 100,
        positionSeconds: 13,
        durationSeconds: 90,
        sourceKind: MediaSourceKind.local,
      ),
    );
    final methods = <String>[];
    final queries = <Map<String, String>>[];
    final coordinator = await createSync(
      MockClient((r) async {
        methods.add(r.method);
        if (r.url.path.endsWith('/episodes')) {
          queries.add(r.url.queryParameters);
          return _jsonResponse({
            'total': 2,
            'data': [
              for (final i in [1, 2])
                {
                  'type': 0,
                  'episode': {'id': i, 'type': 0, 'ep': i, 'sort': i},
                },
            ],
          });
        }
        return _jsonResponse({'type': 2});
      }),
    );
    final report = await coordinator.syncAllLibraryWorks();
    expect(report.pulledEpisodes, 1);
    expect(
      records.findLatestByEpisode(const EpisodeId.trusted('ep_1'))?.isCompleted,
      true,
    );
    expect(
      records.findLatestByEpisode(const EpisodeId.trusted('ep_2'))?.isCompleted,
      false,
    );
    expect(
      records.findLatestByEpisode(const EpisodeId.trusted('ep_sp')),
      isNull,
    );
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 0);
    expect(methods, everyElement('GET'));
    expect(queries.first['episode_type'], '0');
    expect(queries.first.containsKey('type'), isFalse);
  });

  void addWorks(int count) {
    for (var i = 1; i <= count; i++) {
      final id = WorkId('w$i');
      db.library.works.upsert(
        WorkRecord(id: id, title: '作品$i', bangumiId: 400602 + i),
      );
      db.library.episodes.upsert(
        EpisodeRecord(
          id: EpisodeId('e$i'),
          workId: id,
          seasonNumber: 1,
          episodeNumber: 1,
          category: EpisodeCategory.main,
        ),
      );
    }
  }

  test('一百九十五部作品分页读取收藏，逐集仍独立核实，处理进度不回退', () async {
    addWorks(194);
    final pages = <int>[];
    var episodes = 0;
    var singles = 0;
    final coordinator = await createSync(
      MockClient((r) async {
        if (r.url.path == '/v0/users/sync_test/collections') {
          expect(r.url.queryParameters['subject_type'], '2');
          final start = int.parse(r.url.queryParameters['offset']!);
          pages.add(start);
          return _jsonResponse({
            'total': 195,
            'data': [
              for (var i = start; i < start + 50 && i < 195; i++)
                {'subject_id': 400602 + i, 'type': i == 0 ? 2 : 3},
            ],
          });
        }
        if (r.url.path.endsWith('/episodes')) {
          episodes++;
          return _jsonResponse({
            'total': 1,
            'data': [
              {
                'type': 0,
                'episode': {'id': 1, 'ep': 1, 'type': 0, 'sort': 1},
              },
            ],
          });
        }
        singles++;
        return _jsonResponse({'type': 3});
      }),
    );
    await coordinator.updateConfig(
      coordinator.config.copyWith(
        verifiedProfile: const BangumiUserProfile(
          id: 123,
          username: 'sync_test',
          nickname: '测试',
        ),
      ),
    );
    final steps = <int>[];
    coordinator.addListener(() {
      final snapshot = coordinator.progress;
      if (snapshot?.total != null) steps.add(snapshot!.processed);
    });
    final report = await coordinator.syncAllLibraryWorks();
    expect(pages, [0, 50, 100, 150]);
    expect(episodes, 195);
    expect(singles, 0);
    expect(report.syncedWorks, 195);
    expect(report.pulledEpisodes, 1);
    expect(steps.first, 0);
    expect(steps.last, 195);
    expect(steps, orderedEquals(steps.toList()..sort()));
    expect(coordinator.progress, isNull);
  });

  test('完整清单仅省略无双向进度的作品，已收藏、本地完播、指定与逐集复核仍取分集', () async {
    addWorks(19);
    final records = db.userState.playbackRecords;
    records.upsert(
      const PlaybackRecordEntity(
        id: 'local',
        workId: WorkId.trusted('w1'),
        episodeId: EpisodeId.trusted('e1'),
        variantId: VariantId.trusted('v'),
        playedAtMs: 100,
        positionSeconds: 90,
        durationSeconds: 90,
        isCompleted: true,
        sourceKind: MediaSourceKind.local,
      ),
    );
    final checked = <int>[];
    var pushes = 0;
    final coordinator = await createSync(
      MockClient((r) async {
        if (r.url.path.endsWith('/collections')) {
          return _jsonResponse({
            'total': 1,
            'offset': 0,
            'data': [
              {'subject_id': 400602, 'type': 2},
            ],
          });
        }
        if (r.method == 'PATCH') {
          pushes++;
          return http.Response('', 204);
        }
        if (r.method == 'POST') return http.Response('', 204);
        if (r.url.path.endsWith('/episodes')) {
          checked.add(
            int.parse(r.url.pathSegments[r.url.pathSegments.length - 2]),
          );
          return _jsonResponse({
            'total': 1,
            'data': [
              {
                'type': 0,
                'episode': {'id': 1, 'type': 0, 'ep': 1, 'sort': 1},
              },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
    );
    await coordinator.updateConfig(
      coordinator.config.copyWith(
        verifiedProfile: const BangumiUserProfile(
          id: 123,
          username: 'sync_test',
          nickname: '测试',
        ),
      ),
    );
    final fast = await coordinator.syncAllLibraryWorks();
    expect(fast.noProgressCount, 18);
    expect(fast.collectionPages, 1);
    expect(fast.unresolvedSubjects, 0);
    expect(fast.collectionDuration, isNotNull);
    expect(fast.syncedWorks, 20);
    expect(fast.pulledEpisodes, 1);
    expect(fast.pushedEpisodes, 1);
    expect(pushes, 1);
    expect(checked, unorderedEquals([400602, 400603]));
    checked.clear();
    await coordinator.syncSelectedWorks({WorkId('w2'): 400604});
    expect(checked, [400604]);
    checked.clear();
    final full = await coordinator.syncAllLibraryWorks(checkEveryEpisode: true);
    expect(full.noProgressCount, 0);
    expect(checked.toSet(), hasLength(20));
  });

  test('收藏超过四百条时继续分页，页内乱序响应不影响覆盖与并发上限', () async {
    var active = 0;
    var peak = 0;
    final offsets = <int>[];
    final client = BangumiSyncClient(
      httpClient: MockClient((r) async {
        final offset = int.parse(r.url.queryParameters['offset']!);
        offsets.add(offset);
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(
          Duration(milliseconds: offset % 100 == 0 ? 1 : 5),
        );
        active--;
        return _jsonResponse({
          'total': 621,
          'offset': offset,
          'data': [
            for (var i = offset; i < offset + 50 && i < 621; i++)
              {'subject_id': i + 1, 'type': 2},
          ],
        });
      }),
    );
    addTearDown(client.close);
    final index = await client.fetchCollectionIndex(
      token: 'test_only',
      username: 'sync_test',
      subjects: {for (var i = 621; i <= 650; i++) i},
    );
    expect(index[621], BangumiCollectionType.collect);
    expect(index.containsKey(650), true);
    expect(index[650], isNull);
    expect(offsets, hasLength(13));
    expect(peak, 3);
  });

  test('收藏分页重复、总数漂移或缺行时不得把未知作品判为未收藏', () async {
    for (final mode in [0, 1, 2, 3]) {
      final client = BangumiSyncClient(
        httpClient: MockClient((r) async {
          final offset = int.parse(r.url.queryParameters['offset']!);
          return _jsonResponse({
            'total': mode == 1 && offset > 0 ? 53 : 52,
            'offset': mode == 3 ? 0 : offset,
            'data': [
              for (
                var i = offset;
                i < offset + 50 && i < (mode == 2 ? 51 : 52);
                i++
              )
                {'subject_id': mode == 0 && i == 50 ? 1 : i + 1, 'type': 3},
            ],
          });
        }),
      );
      addTearDown(client.close);
      final index = await client.fetchCollectionIndex(
        token: 'test_only',
        username: 'sync_test',
        subjects: {1, 79},
      );
      expect(index.containsKey(79), false);
      expect(index[1], BangumiCollectionType.doing);
    }
  });

  test('分页中断时保留已查收藏，未覆盖条目回退到用户名查询', () async {
    final paths = <String>[];
    final client = BangumiSyncClient(
      httpClient: MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.queryParameters['offset'] == '0') {
          return _jsonResponse({
            'total': 70,
            'data': [
              for (var i = 1; i <= 50; i++) {'subject_id': i, 'type': 2},
            ],
          });
        }
        if (request.url.queryParameters['offset'] == '50') {
          return _jsonResponse({}, statusCode: 500);
        }
        return _jsonResponse({'type': 3});
      }),
    );
    addTearDown(client.close);
    final index = await client.fetchCollectionIndex(
      token: 'sample',
      username: 'sync_test',
      subjects: {1, 70},
    );
    expect(index, {1: BangumiCollectionType.collect});
    expect(
      await client.fetchUserSubjectCollection(
        token: 'sample',
        username: 'sync_test',
        subjectId: 70,
      ),
      BangumiCollectionType.doing,
    );
    expect(paths.last, '/v0/users/sync_test/collections/70');
  });

  test('收藏更新失败时仍统计已落库的分集，报告保留脱敏错误', () async {
    final coordinator = await createSync(
      MockClient((r) async {
        if (r.method == 'POST') {
          return _jsonResponse({'message': 'test_only'}, statusCode: 500);
        }
        if (r.url.path.endsWith('/episodes')) {
          return _jsonResponse({
            'total': 2,
            'data': [
              for (final i in [1, 2])
                {
                  'type': 2,
                  'episode': {'id': i, 'ep': i, 'sort': i, 'type': 0},
                },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
    );
    final report = await coordinator.syncAllLibraryWorks();
    expect(report.failedWorks, 1);
    expect(report.pulledEpisodes, 2);
    expect(report.errorMessages.single, isNot(contains('test_only')));
    expect(report.updatedCollections, 0);
  });

  test('超时读取仅自动重试一次，手动补齐只触及失败作品且不刷新全库时间', () async {
    addWorks(2);
    final paths = <String>[];
    var attempts = 0;
    final coordinator = await createSync(
      MockClient((r) async {
        paths.add(r.url.path);
        if (r.url.path.endsWith('/episodes')) {
          if (r.url.path.contains('/400603/') && ++attempts <= 2) {
            throw TimeoutException('test_only');
          }
          return _jsonResponse({
            'total': 1,
            'data': [
              {
                'type': 0,
                'episode': {'id': 1, 'type': 0, 'ep': 1, 'sort': 1},
              },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
    );
    final all = await coordinator.syncAllLibraryWorks();
    expect(all.failedWorks, 1);
    expect(all.syncedWorks, 2);
    expect(all.failedSubjects, {WorkId('w1'): 400603});
    expect(all.errorMessages.single, contains('读取分集超时'));
    expect(attempts, 2);
    final timestamp = coordinator.config.lastFullSyncAtMs;
    paths.clear();
    final retry = await coordinator.syncSelectedWorks(all.failedSubjects);
    expect(retry.selectedOnly, true);
    expect(retry.syncedWorks, 1);
    expect(retry.failedSubjects, isEmpty);
    expect(paths, hasLength(2));
    expect(paths, everyElement(contains('/400603')));
    expect(coordinator.config.lastFullSyncAtMs, timestamp);
    paths.clear();
    final stale = await coordinator.syncSelectedWorks({WorkId('w1'): 999});
    expect(stale.skipCounts, {'作品绑定已变更': 1});
    expect(paths, isEmpty);
  });

  test('首次读取超时后可恢复，更新收藏超时不重复提交', () async {
    var reads = 0;
    var writes = 0;
    final client = BangumiSyncClient(
      httpClient: MockClient((r) async {
        if (r.method == 'GET') {
          if (++reads == 1) throw TimeoutException('模拟超时');
          return _jsonResponse({'type': 2});
        }
        writes++;
        throw TimeoutException('模拟超时');
      }),
    );
    addTearDown(client.close);
    expect(
      await client.fetchUserSubjectCollection(token: 'sample', subjectId: 1),
      BangumiCollectionType.collect,
    );
    expect(reads, 2);
    await expectLater(
      client.upsertUserSubjectCollection(
        token: 'sample',
        subjectId: 1,
        type: BangumiCollectionType.collect,
      ),
      throwsA(isA<BangumiApiException>()),
    );
    expect(writes, 1);
  });

  test('跳过原因区分未绑定和只有第零季正片', () async {
    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('unset'), title: '未绑定'),
    );
    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('special'),
        title: '特别篇',
        bangumiId: 3,
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('sp0'),
        workId: WorkId.trusted('special'),
        seasonNumber: 0,
        episodeNumber: 5,
        category: EpisodeCategory.main,
      ),
    );
    final coordinator = await createSync(
      MockClient((r) async => _jsonResponse({}, statusCode: 500)),
    );
    final report = await coordinator.syncAllLibraryWorks();
    expect(report.skipCounts, {'未绑定 Bangumi ID': 1, '仅第 0 季正片': 1});
  });

  test('全库限制并发，部分失败不影响其余作品', () async {
    addWorks(8);
    var active = 0;
    var peak = 0;
    final coordinator = await createSync(
      MockClient((r) async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        active--;
        if (r.url.path.contains('/400603/')) {
          return _jsonResponse({}, statusCode: 500);
        }
        if (r.url.path.endsWith('/episodes')) {
          return _jsonResponse({
            'total': 1,
            'data': [
              {
                'type': 0,
                'episode': {'id': 1, 'ep': 1, 'type': 0, 'sort': 1},
              },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
    );
    final result = await coordinator.syncAllLibraryWorks();
    expect(peak, inInclusiveRange(2, 4));
    expect(result.syncedWorks, 8);
    expect(result.failedWorks, 1);
    expect(result.errorMessages.single, contains('作品1'));
    expect(result.pulledEpisodes, 0);
  });

  test('鉴权失效后不再派发作品，不写入同步完成时间', () async {
    addWorks(12);
    var calls = 0;
    final coordinator = await createSync(
      MockClient((r) async {
        calls++;
        return _jsonResponse({}, statusCode: 401);
      }),
    );
    final report = await coordinator.syncAllLibraryWorks();
    expect(report.authInvalid, true);
    expect(calls, inInclusiveRange(1, 4));
    expect(coordinator.progress, isNull);
    expect(coordinator.config.lastFullSyncAtMs, isNull);
    expect(coordinator.isBusy, false);
  });

  test('双向按集回写，整部看过仍保留明确抛弃的集数，仅推送不回写', () async {
    var status = 3;
    final coordinator = await createSync(
      MockClient((r) async {
        if (r.url.path.endsWith('/episodes')) {
          return _jsonResponse({
            'total': 2,
            'data': [
              for (final i in [1, 2])
                {
                  'type': i == 1 ? 2 : 3,
                  'episode': {'id': i, 'type': 0, 'ep': i, 'sort': i},
                },
            ],
          });
        }
        return _jsonResponse({'type': status});
      }),
    );
    await coordinator.updateConfig(
      coordinator.config.copyWith(syncMode: BangumiSyncMode.pushOnly),
    );
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 0);
    await coordinator.updateConfig(
      coordinator.config.copyWith(
        syncMode: BangumiSyncMode.autoCompleteAndPush,
      ),
    );
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 1);
    status = 2;
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 0);
    expect(
      db.userState.playbackRecords.findLatestByEpisode(
        const EpisodeId.trusted('ep_2'),
      ),
      isNull,
    );
  });

  test('本地 PAT 不可读时保留完播队列及重试次数，恢复后正常补推', () async {
    final vault = _FaultingTrackerVault();
    final store = BangumiSyncConfigStore(
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      syncMetaDao: db.userState.syncMeta,
    );
    await store.saveConfig(
      const BangumiSyncConfig(enabled: true, autoSyncOnEpisodeComplete: true),
    );
    final requests = <String>[];
    final http = MockClient((request) async {
      requests.add(request.url.path);
      expect(vault.unreadable, isFalse);
      if (request.url.path == '/v0/users/-/collections/400602') {
        return _jsonResponse({'type': 3});
      }
      if (request.url.path == '/v0/users/-/collections/400602/episodes') {
        return _jsonResponse({
          'total': 1,
          'data': [
            {
              'type': 0,
              'episode': {'id': 1001, 'type': 0, 'sort': 1, 'ep': 1},
            },
          ],
        });
      }
      if (request.url.path == '/v0/users/-/collections/-/episodes/1001') {
        return _jsonResponse({}, statusCode: 204);
      }
      return _jsonResponse({}, statusCode: 404);
    });
    final client = BangumiSyncClient(httpClient: http, diagnosticLog: log);
    addTearDown(client.close);
    final coordinator = TrackerSyncCoordinator(
      databases: db,
      domainEventBus: eventBus,
      diagnosticLog: log,
      configStore: store,
      client: client,
    );
    addTearDown(coordinator.dispose);
    await coordinator.reload();
    expect(coordinator.hasToken, isFalse);
    expect(coordinator.authErrorMessage, contains('本机'));
    expect(store.readAuthState().authInvalid, isFalse);
    eventBus.publish(
      const EpisodeCompletionChangedEvent(
        workId: WorkId.trusted('work_1'),
        episodeId: EpisodeId.trusted('ep_1'),
        completed: true,
        occurredAtMs: 123,
      ),
    );
    await coordinator.waitForIdle();
    expect(coordinator.pendingCount, 1);
    final queued = coordinator.pendingBangumiItems.single;
    expect(queued.retryCount, 0);
    expect(queued.nextRetryAtMs, 0);
    expect(await coordinator.flushDueQueue(includeBackoffScheduled: true), 0);
    expect(coordinator.pendingBangumiItems.single.retryCount, 0);
    final single = await coordinator.syncWork(const WorkId.trusted('work_1'));
    expect(single.errorMessage, contains('本机'));
    final all = await coordinator.syncAllLibraryWorks();
    expect(all.errorMessages.join(' '), contains('本机'));
    expect(requests, isEmpty);
    expect(vault.mutations, 0);
    expect(
      log.capturedMessages.join(' '),
      isNot(contains('synthetic-sensitive-pat-error')),
    );
    vault.unreadable = false;
    await coordinator.reload();
    expect(coordinator.hasToken, isTrue);
    expect(coordinator.authInvalid, isFalse);
    expect(await coordinator.flushDueQueue(includeBackoffScheduled: true), 1);
    expect(coordinator.pendingCount, 0);
    expect(requests, isNotEmpty);
    expect(vault.mutations, 0);
  });

  test('客户端仅直连官方域名且异常和日志绝不泄漏 PAT 明文', () async {
    const secretPat = 'bgm_pat_super_secret_token_987654';
    final requests = <Uri>[];
    final mockHttp = MockClient((request) async {
      requests.add(request.url);
      if (request.url.path == '/v0/me') {
        return _jsonResponse(<String, Object?>{
          'description': 'gateway error with Bearer $secretPat echoed back',
        }, statusCode: 502);
      }
      return _jsonResponse(<String, Object?>{}, statusCode: 404);
    });

    final client = BangumiSyncClient(httpClient: mockHttp, diagnosticLog: log);
    addTearDown(client.close);

    String? caughtError;
    try {
      await client.verifyToken(secretPat);
    } on BangumiApiException catch (error) {
      caughtError = error.message;
    }

    expect(requests, isNotEmpty);
    expect(requests.every((uri) => uri.host == 'api.bgm.tv'), isTrue);
    expect(requests.every((uri) => uri.scheme == 'https'), isTrue);
    expect(caughtError, isNotNull);
    expect(caughtError, isNot(contains(secretPat)));
    expect(log.capturedMessages.join('\n'), isNot(contains(secretPat)));
  });

  test('回写多集完播只通知一次，并保留网络请求期间产生的断点与版本', () async {
    await secureStorage.write(
      BangumiSyncConfigStore.patStorageKey,
      'test_only',
    );
    const work = WorkId.trusted('work_1');
    const first = EpisodeId.trusted('ep_1');
    const second = EpisodeId.trusted('ep_2');
    const src = SourceId.trusted('s');
    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: src,
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/测试',
      ),
    );
    for (final (id, episode) in [('a', first), ('b', second), ('c', second)]) {
      db.library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId(id),
          workId: work,
          episodeId: episode,
          sourceId: src,
          relativePath: '$id.mkv',
          fileName: '$id.mkv',
          fileSize: 1024,
          assetKind: AssetKind.video,
        ),
      );
    }
    final expectedSecond = db.library.mediaVariants
        .listByWork(work)
        .firstWhere((v) => v.episodeId == second)
        .id;
    final records = db.userState.playbackRecords;
    final mock = MockClient((request) async {
      if (request.url.path == '/v0/users/-/collections/400602/episodes') {
        records.upsert(
          const PlaybackRecordEntity(
            id: 'during',
            workId: work,
            episodeId: first,
            variantId: VariantId.trusted('user-choice'),
            playedAtMs: 300,
            positionSeconds: 90,
            durationSeconds: 123,
            sourceKind: MediaSourceKind.smb,
          ),
        );
        return _jsonResponse({
          'total': 2,
          'data': [
            for (final i in [1, 2])
              {
                'type': 2,
                'episode': {'id': 1000 + i, 'type': 0, 'sort': i, 'ep': i},
              },
          ],
        });
      }
      if (request.url.path == '/v0/users/-/collections/400602') {
        return _jsonResponse({'type': 2});
      }
      return _jsonResponse({}, statusCode: 404);
    });
    final client = BangumiSyncClient(httpClient: mock, diagnosticLog: log);
    addTearDown(client.close);
    final coordinator = TrackerSyncCoordinator(
      databases: db,
      domainEventBus: eventBus,
      diagnosticLog: log,
      configStore: BangumiSyncConfigStore(
        scopedPrefs: scopedPrefs,
        secureStorage: secureStorage,
        syncMetaDao: db.userState.syncMeta,
      ),
      client: client,
    );
    addTearDown(coordinator.dispose);
    var notices = 0;
    final sub = records.watchChanges().skip(1).listen((_) => notices++);
    addTearDown(sub.cancel);
    final result = await coordinator.syncWork(work);
    await Future<void>.delayed(Duration.zero);
    expect(result.errorMessage, isNull);
    expect(result.pulledEpisodes, 2);
    expect(result.pushedEpisodes, 0);
    expect(notices, 2);
    expect(records.listAllWithTombstones(), hasLength(2));
    final row = records.findLatestByEpisode(first)!;
    expect(row.id, 'during');
    expect(row.variantId.value, 'user-choice');
    expect(row.playedAtMs, 300);
    expect(row.positionSeconds, 90);
    expect(row.durationSeconds, 123);
    expect(row.sourceKind, MediaSourceKind.smb);
    expect(row.isCompleted, isTrue);
    expect(records.findLatestByEpisode(second)?.variantId, expectedSecond);
    expect(records.completedEpisodeIds([first, second]), {first, second});
    expect(coordinator.pendingCount, 0);
  });

  test('监听完播事件自动入队并在离线后按指数退避恢复补推', () async {
    const secretPat = 'bgm_pat_offline_test_123456';
    await secureStorage.write(BangumiSyncConfigStore.patStorageKey, secretPat);

    var networkAvailable = false;
    final remoteEpisodeStatuses = <int, int>{1001: 0, 1002: 0};
    final recordedRequests = <String>[];

    final mockHttp = MockClient((request) async {
      recordedRequests.add('${request.method} ${request.url.path}');
      expect(request.url.host, equals('api.bgm.tv'));
      expect(request.headers['Authorization'], equals('Bearer $secretPat'));

      if (!networkAvailable) {
        throw const SocketException('Network unreachable $secretPat');
      }
      if (request.method == 'GET' &&
          request.url.path == '/v0/users/-/collections/400602') {
        return _jsonResponse(<String, Object?>{'type': 3});
      }
      if (request.method == 'GET' &&
          request.url.path == '/v0/users/-/collections/400602/episodes') {
        return _jsonResponse(<String, Object?>{
          'total': 2,
          'data': <Map<String, Object?>>[
            <String, Object?>{
              'type': remoteEpisodeStatuses[1001],
              'episode': <String, Object?>{
                'id': 1001,
                'type': 0,
                'sort': 1,
                'ep': 1,
              },
            },
            <String, Object?>{
              'type': remoteEpisodeStatuses[1002],
              'episode': <String, Object?>{
                'id': 1002,
                'type': 0,
                'sort': 2,
                'ep': 2,
              },
            },
          ],
        });
      }
      if (request.method == 'PUT' &&
          request.url.path == '/v0/users/-/collections/-/episodes/1001') {
        remoteEpisodeStatuses[1001] = 2;
        return http.Response('', 204);
      }
      return _jsonResponse(<String, Object?>{}, statusCode: 404);
    });

    var currentClock = DateTime.utc(2026, 7, 1, 12, 0, 0);
    final configStore = BangumiSyncConfigStore(
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      syncMetaDao: db.userState.syncMeta,
    );
    final client = BangumiSyncClient(httpClient: mockHttp, diagnosticLog: log);
    addTearDown(client.close);

    final coordinator = TrackerSyncCoordinator(
      databases: db,
      domainEventBus: eventBus,
      diagnosticLog: log,
      configStore: configStore,
      client: client,
      clock: () => currentClock,
    );
    addTearDown(coordinator.dispose);

    // 第一集的事件覆盖未完播快照，第二集重看后未完播，特典不参与统计。
    for (final (id, time, done) in [
      ('ep_1', 1, false),
      ('ep_2', 2, true),
      ('ep_2', 3, false),
      ('ep_sp', 4, true),
    ]) {
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: 'r$time',
          workId: const WorkId.trusted('work_1'),
          episodeId: EpisodeId(id),
          variantId: VariantId('v$time'),
          playedAtMs: time,
          isCompleted: done,
        ),
      );
    }
    eventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: const WorkId.trusted('work_1'),
        episodeId: const EpisodeId.trusted('ep_sp'),
        completed: true,
        occurredAtMs: currentClock.millisecondsSinceEpoch,
      ),
    );
    eventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: const WorkId.trusted('work_1'),
        episodeId: const EpisodeId.trusted('ep_1'),
        completed: true,
        occurredAtMs: currentClock.millisecondsSinceEpoch,
      ),
    );
    await coordinator.waitForIdle();

    expect(coordinator.pendingCount, equals(1));
    final queuedItem = coordinator.pendingBangumiItems.single;
    final payload = jsonDecode(queuedItem.payloadJson) as Map<String, dynamic>;
    expect(payload['localMainEpisodeCount'], 2);
    expect(payload['localCompletedCount'], 1);
    expect(queuedItem.episodeNumber, equals(1));
    expect(queuedItem.retryCount, equals(1));
    expect(
      queuedItem.nextRetryAtMs,
      equals(currentClock.millisecondsSinceEpoch + 30 * 1000),
    );
    expect(queuedItem.lastError, isNot(contains(secretPat)));

    // 验证偏好库与日志内绝不包含 PAT 明文。
    await coordinator.updateConfig(
      coordinator.config.copyWith(autoMarkCollectionCompleted: true),
    );
    final prefsDump = db.userState.scopedPrefs
        .findByNamespace('feature_tracker_sync.bangumi')
        ?.payloadJson;
    expect(prefsDump, isNotNull);
    expect(prefsDump, isNot(contains(secretPat)));
    expect(log.capturedMessages.join('\n'), isNot(contains(secretPat)));

    // 退避窗口未到时不发起网络重试。
    recordedRequests.clear();
    currentClock = currentClock.add(const Duration(seconds: 15));
    await coordinator.flushDueQueue();
    expect(recordedRequests, isEmpty);

    // 网络恢复且到达退避窗口后成功冲刷并移除队列项。
    networkAvailable = true;
    currentClock = currentClock.add(const Duration(seconds: 20));
    final flushed = await coordinator.flushDueQueue();
    expect(flushed, equals(1));
    expect(coordinator.pendingCount, equals(0));
    expect(remoteEpisodeStatuses[1001], equals(2));
  });

  test('遇到 401 鉴权失效立即标记不可重试并停止后续队列消耗，重绑后恢复推送', () async {
    const expiredPat = 'bgm_expired_token_111';
    const freshPat = 'bgm_fresh_token_222';
    await secureStorage.write(BangumiSyncConfigStore.patStorageKey, expiredPat);

    final pushCallsWithExpired = <String>[];
    final pushCallsWithFresh = <String>[];

    final mockHttp = MockClient((request) async {
      final auth = request.headers['Authorization'];
      if (request.url.path == '/v0/me') {
        if (auth == 'Bearer $freshPat') {
          return _jsonResponse(<String, Object?>{
            'id': 42,
            'username': 'konata',
            'nickname': '泉此方',
          });
        }
        return _jsonResponse(<String, Object?>{
          'title': 'Unauthorized',
        }, statusCode: 401);
      }

      if (auth == 'Bearer $expiredPat') {
        pushCallsWithExpired.add('${request.method} ${request.url.path}');
        return _jsonResponse(<String, Object?>{
          'title': 'Unauthorized',
        }, statusCode: 401);
      }

      if (auth == 'Bearer $freshPat') {
        pushCallsWithFresh.add('${request.method} ${request.url.path}');
        if (request.method == 'GET' &&
            request.url.path == '/v0/users/-/collections/400602') {
          return _jsonResponse(<String, Object?>{'type': 3});
        }
        if (request.method == 'GET' &&
            request.url.path == '/v0/users/-/collections/400602/episodes') {
          return _jsonResponse(<String, Object?>{
            'total': 2,
            'data': <Map<String, Object?>>[
              <String, Object?>{
                'type': 0,
                'episode': <String, Object?>{
                  'id': 2001,
                  'type': 0,
                  'sort': 1,
                  'ep': 1,
                },
              },
              <String, Object?>{
                'type': 0,
                'episode': <String, Object?>{
                  'id': 2002,
                  'type': 0,
                  'sort': 2,
                  'ep': 2,
                },
              },
            ],
          });
        }
        if (request.method == 'PATCH') {
          final body = jsonDecode(request.body) as Map;
          expect(body['episode_id'], unorderedEquals([2001, 2002]));
          expect(body['type'], 2);
          return http.Response('', 204);
        }
      }
      return _jsonResponse(<String, Object?>{}, statusCode: 404);
    });

    final now = DateTime.utc(2026, 7, 1, 14, 0, 0);
    final configStore = BangumiSyncConfigStore(
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      syncMetaDao: db.userState.syncMeta,
    );
    final client = BangumiSyncClient(httpClient: mockHttp, diagnosticLog: log);
    addTearDown(client.close);

    final coordinator = TrackerSyncCoordinator(
      databases: db,
      domainEventBus: eventBus,
      diagnosticLog: log,
      configStore: configStore,
      client: client,
      autoFlushOnEvent: false,
      clock: () => now,
    );
    addTearDown(coordinator.dispose);

    eventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: const WorkId.trusted('work_1'),
        episodeId: const EpisodeId.trusted('ep_1'),
        completed: true,
        occurredAtMs: now.millisecondsSinceEpoch,
      ),
    );
    eventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: const WorkId.trusted('work_1'),
        episodeId: const EpisodeId.trusted('ep_2'),
        completed: true,
        occurredAtMs: now.millisecondsSinceEpoch + 1000,
      ),
    );
    await coordinator.waitForIdle();
    expect(coordinator.pendingCount, equals(2));

    // 首条遇 401 即刻中止冲刷，第二条不会浪费调用接口，且暂停全部自动重试。
    final firstFlush = await coordinator.flushDueQueue();
    expect(firstFlush, equals(0));
    expect(pushCallsWithExpired.length, equals(1));
    expect(coordinator.authInvalid, isTrue);
    expect(coordinator.pausedPendingCount, equals(1));

    // 即使传入未来时间再次冲刷也不再请求网络。
    final secondFlush = await coordinator.flushDueQueue(
      includeBackoffScheduled: true,
      nowOverride: now.add(const Duration(days: 7)),
    );
    expect(secondFlush, equals(0));
    expect(pushCallsWithExpired.length, equals(1));

    // 绑定有效新 PAT 后自动解除暂停并成功补推两条记录。
    final profile = await coordinator.bindAndVerifyToken(freshPat);
    expect(profile.nickname, equals('泉此方'));
    expect(coordinator.authInvalid, isFalse);

    final recovered = await coordinator.flushDueQueue();
    expect(recovered, equals(2));
    expect(coordinator.pendingCount, equals(0));
    expect(pushCallsWithFresh, [
      'GET /v0/users/-/collections/400602',
      'GET /v0/users/-/collections/400602/episodes',
      'PATCH /v0/users/-/collections/400602/episodes',
    ]);
  });

  test('网页授权迁移保留旧队列，续期后由同账号完成推送', () async {
    final now = DateTime.utc(2026, 11, 30);
    var account = 11;
    var profileStatus = 200;
    var refreshStatus = 200;
    var refreshCalls = 0;
    final writes = <String>[];
    final api = BangumiSyncClient(
      httpClient: MockClient((request) async {
        final auth = request.headers['authorization'];
        if (request.url.path == '/v0/me') {
          return _jsonResponse({
            'id': auth == 'Bearer old-pat' ? 11 : account,
            'username': 'tester',
            'nickname': 'Tester',
          }, statusCode: profileStatus);
        }
        expect(auth, 'Bearer access-renewed');
        if (request.url.path == '/v0/users/-/collections/400602') {
          return _jsonResponse({'type': 3});
        }
        if (request.url.path == '/v0/users/-/collections/400602/episodes') {
          return _jsonResponse({
            'total': 2,
            'data': [
              {
                'type': 0,
                'episode': {'id': 2001, 'type': 0, 'sort': 1, 'ep': 1},
              },
              {
                'type': 0,
                'episode': {'id': 2002, 'type': 0, 'sort': 2, 'ep': 2},
              },
            ],
          });
        }
        if (request.method == 'PUT') {
          writes.add(request.url.path);
          return http.Response('', 204);
        }
        return _jsonResponse({}, statusCode: 404);
      }),
      diagnosticLog: log,
    );
    final oauth = BangumiOAuthClient(
      clientId: 'test-client',
      redirectUri: Uri.parse('http://127.0.0.1:18765/bangumi/callback'),
      clock: () => now,
      delay: (_) async {},
      httpClient: MockClient((_) async {
        refreshCalls++;
        return _jsonResponse({
          'access_token': 'access-renewed',
          'refresh_token': 'refresh-renewed',
          'expires_in': 3600,
          'token_type': 'Bearer',
        }, statusCode: refreshStatus);
      }),
    );
    final vault = _FaultingOAuthVault(secureStorage);
    final session = BangumiOAuthSessionStore(
      secureStorage: vault,
      oauthClient: oauth,
      apiClient: api,
      clock: () => now,
    );
    final config = BangumiSyncConfigStore(
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      syncMetaDao: db.userState.syncMeta,
      oauthSession: session,
      loadClientSecret: () async => 'test-secret',
    );
    final coordinator = TrackerSyncCoordinator(
      databases: db,
      domainEventBus: eventBus,
      diagnosticLog: log,
      configStore: config,
      client: api,
      autoFlushOnEvent: false,
      clock: () => now,
    );
    addTearDown(coordinator.dispose);
    await coordinator.bindAndVerifyToken('old-pat');
    eventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: const WorkId.trusted('work_1'),
        episodeId: const EpisodeId.trusted('ep_1'),
        completed: true,
        occurredAtMs: now.millisecondsSinceEpoch,
      ),
    );
    await coordinator.waitForIdle();
    expect(coordinator.pendingCount, 1);
    final pending = BangumiOAuthTokens(
      accessToken: 'access-pending',
      refreshToken: 'refresh-pending',
      expiresAt: now.add(const Duration(seconds: 30)),
    );
    await session.stageAuthorization(pending);
    account = 12;
    await expectLater(
      coordinator.confirmOAuthAuthorization(),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(coordinator.config.verifiedProfile?.id, 11);
    expect(await config.readToken(), 'old-pat');
    expect(coordinator.pendingCount, 1);
    account = 11;
    await session.stageAuthorization(pending);
    profileStatus = 502;
    await expectLater(
      coordinator.confirmOAuthAuthorization(),
      throwsA(isA<BangumiApiException>()),
    );
    expect(await session.hasPendingAuthorization(), isTrue);
    expect(coordinator.pendingCount, 1);
    profileStatus = 200;
    expect((await coordinator.confirmOAuthAuthorization()).id, 11);
    final originalSession = await secureStorage.read(
      BangumiOAuthSessionStore.storageKey,
    );
    final originalQueue = coordinator.pendingBangumiItems.single;
    expect(originalQueue.retryCount, 0);
    // 两个读取时机分别覆盖配置探测和探测成功后的实际推送。
    for (final reads in [0, 1]) {
      vault.readsBeforeFailure = reads;
      expect(await coordinator.flushDueQueue(), 0);
      expect(coordinator.localCredentialUnavailable, isTrue);
      expect(config.readAuthState().authInvalid, isFalse);
      final remaining = coordinator.pendingBangumiItems.single;
      expect(remaining.queueKey, originalQueue.queueKey);
      expect(remaining.retryCount, originalQueue.retryCount);
      expect(remaining.nextRetryAtMs, originalQueue.nextRetryAtMs);
      expect(refreshCalls, 0);
      expect(writes, isEmpty);
      await expectLater(
        config.readToken(),
        throwsA(isA<BangumiLocalCredentialUnavailable>()),
      );
      expect(await config.readLegacyToken(), 'old-pat');
      expect(
        await secureStorage.read(BangumiOAuthSessionStore.storageKey),
        originalSession,
      );
      expect(
        log.capturedMessages.join(' '),
        isNot(contains('synthetic-sensitive-oauth-error')),
      );
      vault.readsBeforeFailure = null;
      await coordinator.reload();
      expect(coordinator.localCredentialUnavailable, isFalse);
      expect(coordinator.hasToken, isTrue);
    }
    await coordinator.unbindToken();
    expect(await config.hasToken(), isFalse);
    expect(coordinator.pendingCount, 1);
    expect(config.readQueueAccountId(), 11);
    // 模拟旧队列缺失归属元数据，不能由新网页账号接管。
    config.writeQueueAccountId(null, updatedAtMs: now.millisecondsSinceEpoch);
    await session.stageAuthorization(pending);
    await expectLater(
      coordinator.confirmOAuthAuthorization(),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(await config.hasToken(), isFalse);
    expect(coordinator.pendingCount, 1);
    // 明确记录旧绑定退出时无法确定归属，与从未绑定的首次 PAT 流程区分。
    config.writeQueueAccountId(-1, updatedAtMs: now.millisecondsSinceEpoch);
    await expectLater(
      coordinator.bindAndVerifyToken('other-pat'),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(await config.hasToken(), isFalse);
    expect(coordinator.pendingCount, 1);
    config.writeQueueAccountId(11, updatedAtMs: now.millisecondsSinceEpoch);
    account = 12;
    await session.stageAuthorization(pending);
    await expectLater(
      coordinator.confirmOAuthAuthorization(),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(await config.hasToken(), isFalse);
    await expectLater(
      coordinator.bindAndVerifyToken('other-pat'),
      throwsA(isA<BangumiOAuthException>()),
    );
    expect(await config.hasToken(), isFalse);
    expect(await coordinator.flushDueQueue(), 0);
    expect(writes, isEmpty);
    expect(coordinator.pendingCount, 1);
    account = 11;
    await session.stageAuthorization(pending);
    expect((await coordinator.confirmOAuthAuthorization()).id, 11);
    refreshStatus = 502;
    expect(await coordinator.flushDueQueue(), 0);
    expect(coordinator.pendingCount, 1);
    expect(coordinator.authInvalid, isFalse);
    expect(writes, isEmpty);
    refreshStatus = 200;
    expect(await coordinator.flushDueQueue(includeBackoffScheduled: true), 1);
    expect(coordinator.pendingCount, 0);
    expect(writes.length, 1);
    expect(refreshCalls, 2);
    await coordinator.unbindToken();
    expect(await config.hasToken(), isFalse);
    expect(config.readQueueAccountId(), isNull);
    account = 12;
    await session.stageAuthorization(pending);
    expect((await coordinator.confirmOAuthAuthorization()).id, 12);
    expect(coordinator.pendingCount, 0);
  });

  test('支持多追番提供者扩展挂载与清单绑定', () async {
    const pat = 'bgm_multi_provider_pat';
    await secureStorage.write(BangumiSyncConfigStore.patStorageKey, pat);
    final customProvider = _CustomTrackerProvider(
      id: 'anilist',
      name: 'AniList 测试适配器',
    );

    final mockHttp = MockClient((request) async {
      if (request.method == 'GET' &&
          request.url.path == '/v0/users/-/collections/400602') {
        return _jsonResponse(<String, Object?>{'type': 3});
      }
      if (request.method == 'GET' &&
          request.url.path == '/v0/users/-/collections/400602/episodes') {
        return _jsonResponse(<String, Object?>{
          'total': 1,
          'data': <Map<String, Object?>>[
            <String, Object?>{
              'type': 0,
              'episode': <String, Object?>{
                'id': 3001,
                'type': 0,
                'sort': 1,
                'ep': 1,
              },
            },
          ],
        });
      }
      if (request.method == 'PUT') {
        return http.Response('', 204);
      }
      return _jsonResponse(<String, Object?>{}, statusCode: 404);
    });

    final container = ProviderContainer(
      overrides: [
        featureTrackerSyncDependenciesProvider.overrideWithValue(
          FeatureTrackerSyncDependencies(
            databases: db,
            secureStorage: secureStorage,
            scopedPrefs: scopedPrefs,
            domainEventBus: eventBus,
            diagnosticLog: log,
            httpClient: _StubHttpClientPort(),
            urlOpener: _StubUrlOpener(),
            platform: KonataPlatform.windows,
            rawHttpClientOverride: mockHttp,
            additionalProviders: <ProgressTrackerProvider>[customProvider],
            subjectResolver: (trackerId, work) =>
                trackerId == 'anilist' ? 'al_999' : work.bangumiId?.toString(),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final coordinator = container.read(trackerSyncCoordinatorProvider);
    expect(featureTrackerSyncManifest.id, equals('feature_tracker_sync'));
    expect(
      featureTrackerSyncManifest.dataProviders.single.id,
      equals('bangumi'),
    );
    expect(
      await featureTrackerSyncManifest.dataProviders.single.let(
        (d) =>
            (d as ProgressTrackerProviderContribution).provider.isConfigured(),
      ),
      isTrue,
    );

    eventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: const WorkId.trusted('work_1'),
        episodeId: const EpisodeId.trusted('ep_1'),
        completed: true,
        occurredAtMs: DateTime.utc(2026, 7, 1).millisecondsSinceEpoch,
      ),
    );
    await coordinator.waitForIdle();

    expect(customProvider.pushed.length, equals(1));
    expect(customProvider.pushed.single.externalSubjectId, equals('al_999'));
    expect(customProvider.pushed.single.episodeNumber, equals(1));
    expect(coordinator.pendingCount, equals(0));
  });
}

extension<T> on T {
  R let<R>(R Function(T value) block) => block(this);
}
