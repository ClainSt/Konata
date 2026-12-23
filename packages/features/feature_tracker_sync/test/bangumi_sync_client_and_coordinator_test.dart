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
  void recordBreadcrumb({required String category, required String label, String? source, String? detail}) {}

  @override
  void Function() registerSnapshotContributor(String sectionId, DiagnosticSnapshotContributor contributor) => () {};

  @override
  void setVerbose(bool enabled) {}

  @override
  List<DiagnosticEvent> snapshotEvents() => const <DiagnosticEvent>[];

  @override
  List<DiagnosticFaultSummary> summarizeFaults() => const <DiagnosticFaultSummary>[];

  @override
  DiagnosticSummaryCounts get summaryCounts =>
      const DiagnosticSummaryCounts(totalEvents: 0, warningCount: 0, errorCount: 0, breadcrumbCount: 0);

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
  }) async => KonataHttpResponse(statusCode: 200, headers: const <String, String>{}, bodyBytes: Uint8List(0));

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
  }) async => KonataHttpResponse(statusCode: 200, headers: const <String, String>{}, bodyBytes: Uint8List(0));

  @override
  Future<KonataHttpResponse> post(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) async => KonataHttpResponse(statusCode: 200, headers: const <String, String>{}, bodyBytes: Uint8List(0));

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
  }) async => KonataHttpResponse(statusCode: 200, headers: const <String, String>{}, bodyBytes: Uint8List(0));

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
  }) async => KonataHttpResponse(statusCode: 200, headers: const <String, String>{}, bodyBytes: Uint8List(0));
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
  Future<Map<String, String>> readAllWithPrefix(String prefix) => delegate.readAllWithPrefix(prefix);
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
    bool autoFlushOnEvent = true,
  }) async {
    await secureStorage.write(BangumiSyncConfigStore.patStorageKey, 'test_only');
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
      autoFlushOnEvent: autoFlushOnEvent,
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
    expect(db.userState.syncMeta.get(BangumiSyncConfigStore.authInvalidMetaKey), isNull);
  });

  test('验证新 PAT 失败保留旧绑定，原凭据被拒绝时才暂停同步', () async {
    var activeValid = true;
    final c = await createSync(
      MockClient((request) async {
        if (request.headers['Authorization'] != 'Bearer bound-test-pat' || !activeValid) {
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
    await expectLater(c.bindAndVerifyToken('invalid-test-pat'), throwsA(isA<BangumiAuthException>()));
    expect(c.config.verifiedProfile?.id, 77);
    expect(c.authInvalid, isFalse);
    expect(db.userState.syncMeta.get(BangumiSyncConfigStore.authInvalidMetaKey)?.value, '0');
    eventBus.publish(completion);
    await c.waitForIdle();
    expect(c.pendingCount, 0);
    activeValid = false;
    await expectLater(c.bindAndVerifyToken('bound-test-pat'), throwsA(isA<BangumiAuthException>()));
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

  TrackerSyncQueueItem queuedEpisode({
    String key = 'bangumi:400602:s1:e1',
    String subject = '400602',
    int number = 1,
    int time = 10,
    bool completed = true,
    bool legacy = false,
  }) => TrackerSyncQueueItem(
    queueKey: key,
    trackerId: 'bangumi',
    externalSubjectId: subject,
    seasonNumber: 1,
    episodeNumber: number,
    targetStatus: completed ? 2 : 0,
    enqueuedAtMs: time,
    payloadJson: jsonEncode({
      'completed': completed,
      if (!legacy) ...{'workId': 'work_1', 'episodeId': 'ep_$number'},
    }),
  );

  for (final during in [false, true]) {
    test('补推前或等待网络时作品改绑，旧记录暂停且不写任何远端进度，等待期间 $during', () async {
      final writes = <String>[];
      void rebind() {
        db.library.works.upsert(const WorkRecord(id: WorkId.trusted('work_1'), title: '改绑后的作品', bangumiId: 9001));
      }

      final c = await createSync(
        MockClient((request) async {
          if (request.method != 'GET') {
            writes.add(request.method);
            return http.Response('', 204);
          }
          if (request.url.path.endsWith('/episodes')) {
            if (during) rebind();
            return _jsonResponse({
              'total': 1,
              'data': [
                {
                  'type': 0,
                  'episode': {'id': 1001, 'type': 0, 'ep': 1, 'sort': 1},
                },
              ],
            });
          }
          return _jsonResponse({'type': 3});
        }),
      );
      await c.updateConfig(c.config.copyWith(autoSyncOnEpisodeComplete: false));
      db.userState.trackerSyncQueue.enqueue(queuedEpisode());
      if (!during) rebind();
      expect(await c.flushDueQueue(includeBackoffScheduled: true), 0);
      expect(writes, isEmpty);
      expect(c.pausedPendingCount, 1);
      expect(c.pendingBangumiItems.single.lastError, contains('变更'));
      expect(c.authInvalid, isFalse);
    });
  }

  for (final fail in [false, true]) {
    test('旧请求结束时已有同主键的新进度，既不移除也不继承旧重试，旧请求失败 $fail', () async {
      final dao = db.userState.trackerSyncQueue;
      final c = await createSync(
        MockClient((request) async {
          if (request.method == 'PUT') {
            dao.enqueue(queuedEpisode(time: 11, completed: false));
            if (fail) return _jsonResponse({}, statusCode: 500);
            return http.Response('', 204);
          }
          if (request.url.path.endsWith('/episodes')) {
            return _jsonResponse({
              'total': 1,
              'data': [
                {
                  'type': 0,
                  'episode': {'id': 1001, 'type': 0, 'ep': 1, 'sort': 1},
                },
              ],
            });
          }
          return _jsonResponse({'type': 3});
        }),
      );
      await c.updateConfig(c.config.copyWith(autoSyncOnEpisodeComplete: false));
      dao.enqueue(queuedEpisode());
      await c.flushDueQueue(includeBackoffScheduled: true);
      expect(c.pendingCount, 1);
      final current = c.pendingBangumiItems.single;
      expect(current.enqueuedAtMs, 11);
      expect(current.targetStatus, 0);
      expect(current.retryCount, 0);
      expect(current.nextRetryAtMs, 0);
      expect(current.lastError, isNull);
    });
  }

  for (final mode in ['改绑', '改集', '改终点', '只改名', '同集撤销', '先改后发']) {
    test('完播事件等待前一批结束时复核原始绑定 · $mode', () async {
      final writes = <String>[];
      final arrived = Completer<void>();
      final release = Completer<void>();
      var held = false;
      final c = await createSync(
        MockClient((req) async {
          if (req.method != 'GET') {
            writes.add('${req.method} ${req.url.path}');
            return http.Response('', 204);
          }
          if (!held) {
            held = true;
            arrived.complete();
            await release.future;
          }
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': 3});
          }
          return _jsonResponse({
            'total': 3,
            'data': [
              for (var n = 1; n <= 3; n++)
                {
                  'type': 0,
                  'episode': {'id': 1000 + n, 'ep': n, 'sort': n, 'type': 0},
                },
            ],
          });
        }),
      );
      const work = WorkId.trusted('work_1');
      final first = mode == '同集撤销' ? null : c.syncWork(work);
      if (first == null) eventBus.publish(completion);
      await arrived.future;
      if (mode != '先改后发') {
        eventBus.publish(
          mode == '同集撤销'
              ? const EpisodeCompletionChangedEvent(
                  workId: work,
                  episodeId: EpisodeId.trusted('ep_1'),
                  completed: false,
                  occurredAtMs: 9,
                )
              : completion,
        );
      }
      await Future<void>.delayed(Duration.zero);
      if (mode == '改绑' || mode == '只改名') {
        db.library.works.upsert(
          WorkRecord(id: work, title: '新标题', bangumiId: mode == '改绑' ? 123 : 400602, tmdbMediaType: TmdbMediaType.tv),
        );
      }
      if (mode == '改集' || mode == '改终点' || mode == '先改后发') {
        db.library.episodes.upsert(
          EpisodeRecord(
            id: const EpisodeId.trusted('ep_1'),
            workId: work,
            seasonNumber: 1,
            episodeNumber: mode == '改终点' ? 1 : 3,
            episodeNumberEnd: mode == '改终点' ? 3 : null,
          ),
        );
      }
      if (mode == '先改后发') eventBus.publish(completion);
      await Future<void>.delayed(Duration.zero);
      release.complete();
      await first;
      await c.waitForIdle();
      if (mode == '只改名' || mode == '先改后发') {
        expect(writes.single, endsWith(mode == '只改名' ? '/episodes/1001' : '/episodes/1003'));
      } else {
        expect(writes, isEmpty);
      }
    });
  }

  for (final legacy in [false, true]) {
    test(legacy ? '旧版七条媒体类型错误仅手动恢复，写入严格使用 JSON' : '批量完播离线时一次入队，恢复后只补推一次，全部记录与重试次数可追踪', () async {
      final count = legacy ? 7 : 24;
      const id = WorkId.trusted('work_1');
      var online = false;
      final calls = <String>[];
      final c = await createSync(
        MockClient((req) async {
          calls.add(req.method);
          if (!online) throw const SocketException('模拟离线');
          if (req.bodyBytes.isNotEmpty) expect(req.headers['content-type'], 'application/json');
          if (req.method == 'PATCH') {
            expect(
              (jsonDecode(req.body) as Map)['episode_id'],
              unorderedEquals([for (var i = 1; i <= count; i++) 1000 + i]),
            );
            return http.Response('', 204);
          }
          if (req.method == 'POST') return http.Response('', 204);
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': 3});
          }
          return _jsonResponse({
            'total': count,
            'data': [
              for (var n = 1; n <= count; n++)
                {
                  'type': 0,
                  'episode': {'id': 1000 + n, 'type': 0, 'ep': n, 'sort': n},
                },
            ],
          });
        }),
      );
      final sizes = <int>[];
      final sub = db.userState.trackerSyncQueue.watchForTracker('bangumi').skip(1).listen((v) => sizes.add(v.length));
      addTearDown(sub.cancel);
      for (var i = 1; i <= count; i++) {
        final ep = EpisodeId('ep_$i');
        if (i > 2) {
          db.library.episodes.upsert(EpisodeRecord(id: ep, workId: id, seasonNumber: 1, episodeNumber: i));
        }
        db.userState.playbackRecords.upsert(
          PlaybackRecordEntity(
            id: 'record$i',
            workId: id,
            episodeId: ep,
            variantId: VariantId('v$i'),
            playedAtMs: i,
            isCompleted: true,
          ),
        );
        await Future<void>.value();
        eventBus.publish(EpisodeCompletionChangedEvent(workId: id, episodeId: ep, completed: true, occurredAtMs: i));
      }
      await c.waitForIdle();
      expect(calls, ['GET']);
      expect(sizes, [count, count]);
      expect(c.pendingCount, count);
      expect(c.pendingBangumiItems.map((e) => e.retryCount), everyElement(1));
      expect(c.pendingBangumiItems.map((e) => e.nextRetryAtMs).toSet(), hasLength(1));
      online = true;
      calls.clear();
      if (legacy) {
        db.userState.trackerSyncQueue.applyFlushResults(
          succeeded: [],
          failed: {
            for (final item in c.pendingBangumiItems)
              item.queueKey: (
                retryCount: 1,
                nextRetryAtMs: TrackerSyncCoordinator.nonRetryableNextRetryAtMs,
                lastError: 'Bangumi 接口失败（415）：request with body must set "content-type" header to "application/json"',
              ),
          },
        );
        await c.waitForIdle();
        expect(await c.flushDueQueue(), 0);
        expect(c.retryablePendingCount, 7);
        expect(c.pausedPendingCount, 0);
        expect(calls, isEmpty);
      }
      expect(await c.flushDueQueue(includeBackoffScheduled: true), count);
      await c.waitForIdle();
      expect(calls, ['GET', 'GET', 'PATCH', 'POST']);
      expect(sizes, [count, count, if (legacy) count, 0]);
      expect(c.pendingCount, 0);
    });
  }

  for (final mode in ['正常', '已看过', '新增分集', '本地撤销', '等待撤销', '推送后撤销', '远端缺号', '其他作品变更', '改名']) {
    test('离线补推完成后升为看过必须复核当前整部状态 · $mode', () async {
      const work = WorkId.trusted('work_1');
      final records = db.userState.playbackRecords;
      void record(int i, bool done) {
        records.upsert(
          PlaybackRecordEntity(
            id: 'record$i',
            workId: work,
            episodeId: EpisodeId('ep_$i'),
            variantId: VariantId('v$i'),
            playedAtMs: done ? 1 : 3,
            updatedAtMs: done ? 1 : 3,
            isCompleted: done,
          ),
        );
      }

      record(1, true);
      record(2, true);
      final calls = <String>[];
      final c = await createSync(
        MockClient((req) async {
          if (req.method != 'GET') {
            calls.add(req.method);
            if (req.method == 'PUT' && mode == '推送后撤销') record(2, false);
            if (req.method == 'POST') {
              expect((jsonDecode(req.body) as Map)['type'], 2);
            }
            return http.Response('', 204);
          }
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': mode == '已看过' ? 2 : 3});
          }
          if (mode == '等待撤销') record(2, false);
          if (mode == '其他作品变更') {
            db.library.works.upsert(const WorkRecord(id: WorkId.trusted('other'), title: '另一部', bangumiId: 92));
          }
          if (mode == '改名') {
            db.library.works.upsert(
              const WorkRecord(id: work, title: '作品改名', bangumiId: 400602, tmdbMediaType: TmdbMediaType.tv),
            );
          }
          return _jsonResponse({
            'total': 2,
            'data': [
              for (final n in [1, mode == '远端缺号' ? 3 : 2])
                {
                  'type': n == 1 ? 0 : 2,
                  'episode': {'id': 1000 + n, 'type': 0, 'ep': n, 'sort': n},
                },
            ],
          });
        }),
        autoFlushOnEvent: false,
      );
      eventBus.publish(completion);
      await c.waitForIdle();
      expect(c.pendingCount, 1);
      if (mode == '新增分集') {
        db.library.episodes.upsert(
          const EpisodeRecord(id: EpisodeId.trusted('ep_3'), workId: work, seasonNumber: 1, episodeNumber: 3),
        );
      }
      if (mode == '本地撤销') record(2, false);
      expect(await c.flushDueQueue(), 1);
      expect(c.pendingCount, 0);
      expect(calls, ['正常', '其他作品变更', '改名'].contains(mode) ? ['PUT', 'POST'] : ['PUT']);
    });
  }

  test('详情页连续标记 24 集复用一次远端对齐与写入', () async {
    const count = 24;
    const id = WorkId.trusted('work_1');
    for (var n = 3; n <= count; n++) {
      db.library.episodes.upsert(EpisodeRecord(id: EpisodeId('ep_$n'), workId: id, seasonNumber: 1, episodeNumber: n));
    }
    final watched = <int>{};
    final methods = <String>[];
    final c = await createSync(
      MockClient((req) async {
        methods.add(req.method);
        if (req.method == 'GET') {
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': 3});
          }
          return _jsonResponse({
            'total': count,
            'data': [
              for (var i = 1; i <= count; i++)
                {
                  'type': watched.contains(i + 1000) ? 2 : 0,
                  'episode': {'id': 1000 + i, 'type': 0, 'sort': i, 'ep': i},
                },
            ],
          });
        }
        if (req.method == 'PUT') {
          watched.add(int.parse(req.url.pathSegments.last));
        }
        if (req.method == 'PATCH') {
          watched.addAll(((jsonDecode(req.body) as Map)['episode_id'] as List).cast<int>());
        }
        if (req.method == 'POST') {
          expect((jsonDecode(req.body) as Map)['type'], 2);
        }
        return http.Response('', 204);
      }),
    );
    for (var i = 1; i <= count; i++) {
      final ep = EpisodeId('ep_$i');
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: 'record$i',
          workId: id,
          episodeId: ep,
          variantId: VariantId('v$i'),
          playedAtMs: i,
          isCompleted: true,
        ),
      );
      await Future<void>.value();
      eventBus.publish(EpisodeCompletionChangedEvent(workId: id, episodeId: ep, completed: true, occurredAtMs: i));
    }
    await c.waitForIdle();
    expect(watched, {for (var i = 1; i <= count; i++) 1000 + i});
    expect(c.pendingCount, 0);
    expect(methods, ['GET', 'GET', 'PATCH', 'POST']);
  });

  test('同作品超过两百条离线进度一键补推完整快照，每批成功只提交一次', () async {
    final dao = db.userState.trackerSyncQueue;
    const count = 212;
    var calls = 0;
    final c = await createSync(
      MockClient((request) async {
        calls++;
        if (request.url.path.endsWith('/episodes')) {
          final offset = int.parse(request.url.queryParameters['offset']!);
          final limit = int.parse(request.url.queryParameters['limit']!);
          return _jsonResponse({
            'total': count,
            'data': [
              for (var i = offset + 1; i <= count && i <= offset + limit; i++)
                {
                  'type': 2,
                  'episode': {'id': 1000 + i, 'type': 0, 'ep': i, 'sort': i},
                },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
    );
    await c.updateConfig(c.config.copyWith(autoSyncOnEpisodeComplete: false));
    db.userState.engine.runTransaction((tx) {
      for (var i = 1; i <= count; i++) {
        dao.enqueueInTx(tx, queuedEpisode(key: 'b$i', number: i, time: i, legacy: true));
      }
    });
    await Future<void>.delayed(Duration.zero);
    var writes = 0;
    final sub = dao.watchForTracker('bangumi').skip(1).listen((_) => writes++);
    addTearDown(sub.cancel);
    final timer = Stopwatch()..start();
    final done = await c.flushDueQueue(includeBackoffScheduled: true);
    await Future<void>.delayed(Duration.zero);
    stdout.writeln('同作品补推 $count 条，已处理 $done 条，请求 $calls 次，队列变更 $writes 次，共 ${timer.elapsedMicroseconds} 微秒');
    expect(done, count);
    expect(c.pendingCount, 0);
    expect(writes, 1);
    expect(calls, 4);
  });

  test('分集响应只返回一条但总数还有下一页，不提前认定全看完', () async {
    const work = WorkId.trusted('work_1');
    const second = EpisodeId.trusted('ep_2');
    db.library.episodes.softDelete(second, deletedAtMs: 100);
    final offsets = <int>[];
    final changes = <String>[];
    final c = await createSync(
      MockClient((request) async {
        if (request.method != 'GET') {
          changes.add(request.method);
          return http.Response('', 204);
        }
        if (request.url.path.endsWith('/episodes')) {
          final offset = int.parse(request.url.queryParameters['offset']!);
          offsets.add(offset);
          return _jsonResponse({
            'total': 2,
            'data': [
              {
                'type': offset == 0 ? 2 : 0,
                'episode': {'id': 1001 + offset, 'type': 0, 'ep': offset + 1, 'sort': offset + 1},
              },
            ],
          });
        }
        return _jsonResponse({'type': 3});
      }),
    );
    final result = await c.syncWork(work);
    expect(result.errorMessage, isNull);
    expect(offsets, [0, 1]);
    expect(result.pulledEpisodes, 1);
    expect(changes, isEmpty);
    expect(result.collectionUpdated, isFalse);
  });

  for (final mode in ['列表断页', '重复剧集', '编号失效', '条目不符', '未知分集状态', '未知收藏状态', '总数漂移', '分集列表无效']) {
    test('远端返回$mode时禁止据此改写任一端', () async {
      var calls = 0;
      final writes = <String>[];
      final c = await createSync(
        MockClient((request) async {
          if (request.method != 'GET') {
            writes.add(request.method);
            return http.Response('', 204);
          }
          if (!request.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': mode == '未知收藏状态' ? 99 : 3});
          }
          calls++;
          if (mode == '分集列表无效') return _jsonResponse({'data': null});
          final offset = int.parse(request.url.queryParameters['offset']!);
          return _jsonResponse({
            'total': mode == '总数漂移' && offset > 0 ? 3 : 2,
            'data': [
              if (offset == 0 || mode != '列表断页')
                {
                  'type': mode == '未知分集状态' ? 123 : 2,
                  'episode': {
                    'id': mode == '重复剧集'
                        ? 1001
                        : mode == '编号失效'
                        ? 0
                        : 1001 + offset,
                    'subject_id': mode == '条目不符' ? 999 : 400602,
                    'type': 0,
                    'ep': offset + 1,
                    'sort': offset + 1,
                  },
                },
            ],
          });
        }),
      );
      final result = await c.syncWork(const WorkId.trusted('work_1'));
      expect(result.errorMessage, isNotNull);
      expect(result.authInvalid, isFalse);
      expect(result.pulledEpisodes, 0);
      expect(db.userState.playbackRecords.listRecent(), isEmpty);
      expect(writes, isEmpty);
      expect(calls, lessThanOrEqualTo(2));
    });
  }

  for (final mode in ['损坏', '数组', '反向状态', '未知状态', '缺少起点', '缺少终点', '越界', '缺绑定', '错误类型']) {
    test('损坏的补推记录必须暂停，不得用单集覆盖远端 · $mode', () async {
      var calls = 0;
      final c = await createSync(
        MockClient((req) async {
          calls++;
          if (req.method != 'GET') return http.Response('', 204);
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': 3});
          }
          return _jsonResponse({
            'total': 2,
            'data': [
              for (var n = 1; n <= 2; n++)
                {
                  'type': mode == '反向状态' || mode == '未知状态' ? 2 : 0,
                  'episode': {'id': 1000 + n, 'type': 0, 'ep': n, 'sort': n},
                },
            ],
          });
        }),
        autoFlushOnEvent: false,
      );
      final raw = switch (mode) {
        '损坏' => '{"workId":"w',
        '数组' => '[]',
        '反向状态' => '{"completed":false}',
        '未知状态' => '{}',
        '缺少起点' => '{"pendingLast":1,"episodeNumberEnd":2}',
        '缺少终点' => '{"pendingFirst":1,"episodeNumberEnd":2}',
        '越界' => '{"pendingFirst":1,"pendingLast":3,"episodeNumberEnd":2}',
        '缺绑定' => '{"episodeNumberEnd":2}',
        _ => '{"completed":"true"}',
      };
      db.userState.trackerSyncQueue.enqueue(
        TrackerSyncQueueItem(
          queueKey: 'bangumi:400602:s1:e1',
          trackerId: 'bangumi',
          externalSubjectId: '400602',
          seasonNumber: 1,
          episodeNumber: 1,
          targetStatus: mode == '未知状态' ? 5 : 2,
          enqueuedAtMs: 2,
          payloadJson: raw,
        ),
      );
      expect(await c.flushDueQueue(includeBackoffScheduled: true), 0);
      expect(calls, 0);
      expect(c.pausedPendingCount, 1);
      expect(c.authInvalid, isFalse);
    });
  }

  test('旧备份带来的异账号资料不会用于查询本机收藏', () async {
    final store = BangumiSyncConfigStore(
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      syncMetaDao: db.userState.syncMeta,
    );
    store.writeQueueAccountId(10, updatedAtMs: 1);
    await store.saveConfig(
      const BangumiSyncConfig(
        verifiedProfile: BangumiUserProfile(id: 20, username: 'other', nickname: '其他账号'),
        lastFullSyncAtMs: 123,
      ),
    );
    final paths = <String>[];
    final c = await createSync(
      MockClient((req) async {
        paths.add(req.url.path);
        if (req.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
      autoFlushOnEvent: false,
    );
    expect(c.config.verifiedProfile, isNull);
    expect(c.config.lastFullSyncAtMs, isNull);
    await c.syncWork(const WorkId.trusted('work_1'));
    expect(paths, contains('/v0/users/-/collections/400602'));
    expect(paths.any((p) => p.contains('/other/')), isFalse);
  });

  test('解绑后关闭自动同步并撤销已看，保留原账号的积压', () async {
    final c = await createSync(MockClient((req) async => fail('不应请求网络')), autoFlushOnEvent: false);
    eventBus.publish(completion);
    await c.waitForIdle();
    expect(c.pendingCount, 1);
    await c.unbindToken();
    await c.updateConfig(c.config.copyWith(autoSyncOnEpisodeComplete: false));
    eventBus.publish(
      const EpisodeCompletionChangedEvent(
        workId: WorkId.trusted('work_1'),
        episodeId: EpisodeId.trusted('ep_1'),
        completed: false,
        occurredAtMs: 2,
      ),
    );
    await c.waitForIdle();
    expect(c.pendingCount, 1);
  });

  test('关闭自动同步后批量撤销只写一次队列，未撤销的集保留原退避', () async {
    const work = WorkId.trusted('work_1');
    var requests = 0;
    final c = await createSync(
      MockClient((req) async {
        requests++;
        throw const SocketException('模拟离线');
      }),
    );
    for (var i = 1; i <= 24; i++) {
      final ep = EpisodeId('ep_$i');
      if (i > 2) db.library.episodes.upsert(EpisodeRecord(id: ep, workId: work, seasonNumber: 1, episodeNumber: i));
      eventBus.publish(EpisodeCompletionChangedEvent(workId: work, episodeId: ep, completed: true, occurredAtMs: i));
    }
    await c.waitForIdle();
    expect(c.pendingCount, 24);
    expect(requests, 1);
    final retryAt = c.pendingBangumiItems.first.nextRetryAtMs;
    await c.updateConfig(c.config.copyWith(enabled: false));
    final sizes = <int>[];
    final sub = db.userState.trackerSyncQueue.watchForTracker('bangumi').skip(1).listen((v) => sizes.add(v.length));
    addTearDown(sub.cancel);
    for (var i = 1; i <= 24; i++) {
      await Future<void>.value();
      eventBus.publish(
        EpisodeCompletionChangedEvent(
          workId: work,
          episodeId: EpisodeId('ep_$i'),
          completed: i.isEven,
          occurredAtMs: 24 + i,
        ),
      );
    }
    await c.waitForIdle();
    expect(sizes, [12]);
    expect(c.pendingBangumiItems.map((e) => e.episodeNumber), unorderedEquals([for (var i = 2; i <= 24; i += 2) i]));
    expect(c.pendingBangumiItems.map((e) => e.retryCount), everyElement(1));
    expect(c.pendingBangumiItems.map((e) => e.nextRetryAtMs), everyElement(retryAt));
    expect(requests, 1);
  });

  test('关闭自动同步时撤销已看只移除旧任务，不产生反向补推', () async {
    final requests = <String>[];
    final c = await createSync(
      MockClient((req) async {
        requests.add(req.method);
        return watchedEpisode();
      }),
      autoFlushOnEvent: false,
    );
    eventBus.publish(completion);
    await c.waitForIdle();
    expect(c.pendingCount, 1);
    await c.updateConfig(c.config.copyWith(autoSyncOnEpisodeComplete: false));
    eventBus.publish(completion);
    await c.waitForIdle();
    expect(c.pendingCount, 1);
    eventBus.publish(
      const EpisodeCompletionChangedEvent(
        workId: WorkId.trusted('work_1'),
        episodeId: EpisodeId.trusted('ep_1'),
        completed: false,
        occurredAtMs: 2,
      ),
    );
    await c.waitForIdle();
    expect(c.pendingCount, 0);
    expect(await c.flushDueQueue(), 0);
    expect(requests, isEmpty);
  });

  for (final mode in ['同起点', '取消首集', '中间取消', '末集重叠', '大包覆盖', '首包退避', '短包覆盖', '旧版键', '关闭后撤销']) {
    test('合并集离线补推以各集最后一次操作为准 · $mode', () async {
      const workId = WorkId.trusted('work_1');
      void add(String key, int first, int last) {
        db.library.episodes.upsert(
          EpisodeRecord(
            id: EpisodeId.trusted(key),
            workId: workId,
            seasonNumber: 1,
            episodeNumber: first,
            episodeNumberEnd: last,
          ),
        );
      }

      add('pack', 1, 3);
      add('end', 3, 4);
      add('short', 1, 2);
      var offline = mode == '首包退避' || mode == '关闭后撤销';
      final watched = <int>{};
      final writes = <int>[];
      final c = await createSync(
        MockClient((req) async {
          if (offline) throw const SocketException('离线');
          if (req.method != 'GET') {
            final body = jsonDecode(req.body) as Map;
            final ids = req.method == 'PATCH'
                ? (body['episode_id'] as List).cast<int>()
                : [int.parse(req.url.pathSegments.last)];
            for (final id in ids) {
              writes.add(id - 1000);
              if (body['type'] == 2) {
                watched.add(id - 1000);
              } else {
                watched.remove(id - 1000);
              }
            }
            return http.Response('', 204);
          }
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': 3});
          }
          return _jsonResponse({
            'total': 4,
            'data': [
              for (var number = 1; number <= 4; number++)
                {
                  'type': watched.contains(number) ? 2 : 0,
                  'episode': {'type': 0, 'id': 1000 + number, 'ep': number, 'sort': number},
                },
            ],
          });
        }),
        clock: () => DateTime.fromMillisecondsSinceEpoch(15000),
        autoFlushOnEvent: false,
      );
      Future<void> set(String id, bool done) async {
        eventBus.publish(
          EpisodeCompletionChangedEvent(
            workId: workId,
            episodeId: EpisodeId.trusted(id),
            completed: done,
            occurredAtMs: 4,
          ),
        );
        await c.waitForIdle();
      }

      if (mode == '旧版键') {
        db.userState.trackerSyncQueue.enqueue(
          TrackerSyncQueueItem(
            queueKey: 'bangumi:400602:s1:e1',
            trackerId: 'bangumi',
            externalSubjectId: '400602',
            seasonNumber: 1,
            episodeNumber: 1,
            targetStatus: 2,
            enqueuedAtMs: 5,
            payloadJson: jsonEncode({
              'workId': 'work_1',
              'episodeId': 'pack',
              'episodeNumberEnd': 3,
              'completed': true,
            }),
          ),
        );
      } else {
        await set('pack', true);
      }
      if (offline) {
        await c.flushDueQueue();
        expect(c.pendingBangumiItems.single.retryCount, 1);
        offline = false;
      }
      final expected = switch (mode) {
        '同起点' || '大包覆盖' => {1, 2, 3},
        '取消首集' || '旧版键' => {2, 3},
        '末集重叠' => {1, 2},
        '短包覆盖' => {3},
        _ => {1, 3},
      };
      if (mode == '关闭后撤销') await c.updateConfig(c.config.copyWith(enabled: false));
      await set(switch (mode) {
        '同起点' || '取消首集' || '旧版键' => 'ep_1',
        '末集重叠' => 'end',
        '短包覆盖' => 'short',
        _ => 'ep_2',
      }, mode == '同起点');
      if (mode == '大包覆盖') await set('pack', true);
      if (mode == '关闭后撤销') {
        expect(c.pendingBangumiItems.map((item) => item.retryCount), [1, 1]);
      }
      await c.flushDueQueue();
      await c.flushDueQueue(includeBackoffScheduled: true);
      expect(c.pendingCount, 0);
      expect(watched, expected);
      // 后续操作撤销的集不能先标成看过再改回，断网或限流会使旧进度留在远端。
      expect(writes, unorderedEquals(expected));
    });
  }

  for (final mode in ['正常', '取消', '缺集', '改终点', '离线重试']) {
    test('合并集自动补推 · $mode', () async {
      void setRange(int end) => db.library.episodes.upsert(
        EpisodeRecord(
          id: const EpisodeId.trusted('ep_1'),
          workId: const WorkId.trusted('work_1'),
          seasonNumber: 1,
          episodeNumber: 1,
          episodeNumberEnd: end,
        ),
      );
      setRange(3);
      final writes = <http.Request>[];
      var first = true;
      final c = await createSync(
        MockClient((req) async {
          if (req.method != 'GET') {
            writes.add(req);
            return http.Response('', 204);
          }
          if (first) {
            first = false;
            if (mode == '离线重试') throw const SocketException('离线');
          }
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': 3});
          }
          if (mode == '改终点') setRange(2);
          final numbers = mode == '缺集' ? [1, 3] : [1, 2, 3];
          return _jsonResponse({
            'total': numbers.length,
            'data': [
              for (final n in numbers)
                {
                  'type': mode == '取消' ? 2 : 0,
                  'episode': {'type': 0, 'id': 1000 + n, 'ep': n, 'sort': n},
                },
            ],
          });
        }),
      );
      eventBus.publish(
        mode == '取消'
            ? const EpisodeCompletionChangedEvent(
                workId: WorkId.trusted('work_1'),
                episodeId: EpisodeId.trusted('ep_1'),
                completed: false,
                occurredAtMs: 3,
              )
            : completion,
      );
      await c.waitForIdle();
      if (mode == '离线重试') {
        expect(c.pendingCount, 1);
        await c.flushDueQueue(includeBackoffScheduled: true);
      }
      if (mode == '缺集' || mode == '改终点') {
        expect(writes, isEmpty);
        expect(c.pendingBangumiItems.single.lastError, contains(mode == '缺集' ? '第 2 集' : '已变更'));
      } else {
        expect(writes.single.method, 'PATCH');
        expect(jsonDecode(writes.single.body), {
          'episode_id': [1001, 1002, 1003],
          'type': mode == '取消' ? 0 : 2,
        });
        expect(c.pendingCount, 0);
      }
    });
  }
  for (final mode in ['多季未选', '季内优先', '只有总号', '总号交界', '远端半集']) {
    test('离线队列对齐季内编号与总号 · $mode', () async {
      final absolute = mode == '只有总号' || mode == '总号交界';
      if (absolute) {
        db.library.engine.execute("DELETE FROM episodes WHERE work_id='work_1'");
      }
      void add(int n, int season) => db.library.episodes.upsert(
        EpisodeRecord(
          id: EpisodeId('file-$n'),
          workId: const WorkId.trusted('work_1'),
          seasonNumber: season,
          episodeNumber: n,
        ),
      );
      if (mode == '多季未选') add(1, 2);
      if (mode == '季内优先' || absolute) add(13, 1);
      if (mode == '总号交界') {
        for (var n = 14; n <= 25; n++) {
          add(n, 1);
        }
      }
      final writes = <String>[];
      final c = await createSync(
        MockClient((req) async {
          if (req.method != 'GET') {
            writes.add(req.url.path);
            return http.Response('', 204);
          }
          if (!req.url.path.endsWith('/episodes')) {
            return _jsonResponse({'type': 3});
          }
          final numbers = mode == '总号交界' ? [for (var n = 1; n <= 13; n++) n] : [1];
          return _jsonResponse({
            'data': [
              for (final n in numbers)
                {
                  'type': 0,
                  'episode': {'type': 0, 'id': 1000 + n, 'ep': n, 'sort': mode == '远端半集' ? n : n + 12},
                },
              if (mode == '远端半集')
                {
                  'type': 0,
                  'episode': {'type': 0, 'id': 1002, 'ep': 1.5, 'sort': 1.5},
                },
            ],
          });
        }),
      );
      eventBus.publish(
        EpisodeCompletionChangedEvent(
          workId: const WorkId.trusted('work_1'),
          episodeId: EpisodeId(
            mode == '远端半集'
                ? 'ep_2'
                : mode == '多季未选'
                ? 'file-1'
                : 'file-13',
          ),
          completed: true,
          occurredAtMs: 1,
        ),
      );
      await c.waitForIdle();
      if (absolute) {
        expect(writes.where((path) => path.contains('/episodes/')).single, endsWith('/1001'));
      } else {
        expect(writes, isEmpty);
      }
    });
  }
  test('远端只有第一、三集，补推第二集不改动任何分集或收藏', () async {
    final writes = <String>[];
    final c = await createSync(
      MockClient((request) async {
        if (request.method != 'GET') {
          writes.add('${request.method} ${request.url.path}');
          return http.Response('', 204);
        }
        if (request.url.path.endsWith('/episodes')) {
          return _jsonResponse({
            'total': 2,
            'data': [
              for (final n in [1, 3])
                {
                  'type': 0,
                  'episode': {'id': 1000 + n, 'type': 0, 'sort': n, 'ep': n},
                },
            ],
          });
        }
        return _jsonResponse({'type': 1});
      }),
    );
    eventBus.publish(
      const EpisodeCompletionChangedEvent(
        workId: WorkId.trusted('work_1'),
        episodeId: EpisodeId.trusted('ep_2'),
        completed: true,
        occurredAtMs: 2,
      ),
    );
    await c.waitForIdle();
    expect(writes, isEmpty);
    expect(c.pendingBangumiItems.single.lastError, contains('第 2 集'));
    expect(c.authInvalid, isFalse);
  });

  test('完播事件到达前剧集已迁出原作品，不向旧作品推送', () async {
    final calls = <String>[];
    final c = await createSync(
      MockClient((request) async {
        calls.add(request.method);
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
    );
    const another = WorkId.trusted('work_moved');
    db.library.works.upsert(const WorkRecord(id: another, title: '其他作品', bangumiId: 999));
    db.library.episodes.upsert(
      const EpisodeRecord(id: EpisodeId.trusted('ep_1'), workId: another, seasonNumber: 1, episodeNumber: 1),
    );
    eventBus.publish(completion);
    await c.waitForIdle();
    expect(calls, isEmpty);
    expect(c.pendingCount, 0);
  });

  for (final changed in ['移除', '改号', '改为特典']) {
    test('获取在线进度时本地正片发生$changed，不回写失效的分集', () async {
      const work = WorkId.trusted('work_1');
      const id = EpisodeId.trusted('ep_1');
      final writes = <String>[];
      final c = await createSync(
        MockClient((request) async {
          if (request.method != 'GET') {
            writes.add(request.method);
            return http.Response('', 204);
          }
          if (request.url.path.endsWith('/episodes')) {
            db.library.episodes.upsert(
              EpisodeRecord(
                id: id,
                workId: work,
                seasonNumber: changed == '改为特典' ? 0 : 1,
                episodeNumber: changed == '改号' ? 5 : 1,
                category: changed == '改为特典' ? EpisodeCategory.extra : EpisodeCategory.main,
                deletedAtMs: changed == '移除' ? 123 : null,
              ),
            );
            return watchedEpisode();
          }
          return _jsonResponse({'type': 3});
        }),
      );
      final result = await c.syncWork(work);
      expect(result.pulledEpisodes, 0);
      expect(db.userState.playbackRecords.findLatestByEpisode(id), isNull);
      expect(writes, isEmpty);
    });
  }

  test('回写正片找不到对应视频时，不挪用同作品的音轨或其他正片的入口', () async {
    const work = WorkId.trusted('work_1');
    const src = SourceId.trusted('store');
    db.library.mediaSources.upsert(
      const MediaSourceRecord(id: src, kind: MediaSourceKind.local, label: '本机', location: 'D:/test'),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('ost'),
        sourceId: src,
        workId: work,
        relativePath: 'song.flac',
        fileName: 'song.flac',
        fileSize: 1,
        assetKind: AssetKind.cdAlbum,
      ),
    );
    final c = await createSync(
      MockClient((request) async {
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
    );
    expect((await c.syncWork(work)).pulledEpisodes, 1);
    final history = db.userState.playbackRecords.findLatestByEpisode(const EpisodeId.trusted('ep_1'));
    expect(history?.variantId.value, isNot('ost'));
  });

  test('旧版回写主键碰撞时不覆盖无关的有效记录', () async {
    const work = WorkId.trusted('work_1');
    const id = EpisodeId.trusted('ep_1');
    const other = EpisodeId.trusted('ep_2');
    final records = db.userState.playbackRecords;
    records.upsert(
      const PlaybackRecordEntity(
        id: 'tracker_pull_work_1_ep_1',
        workId: work,
        episodeId: other,
        variantId: VariantId.trusted('v2'),
        playedAtMs: 12,
        positionSeconds: 40,
      ),
    );
    final c = await createSync(
      MockClient((request) async {
        if (request.url.path.endsWith('/episodes')) return watchedEpisode();
        return _jsonResponse({'type': 3});
      }),
    );
    expect((await c.syncWork(work)).pulledEpisodes, 1);
    expect(records.findLatestByEpisode(other)?.positionSeconds, 40);
    expect(records.findLatestByEpisode(id)?.isCompleted, isTrue);
    expect((await c.syncWork(work)).pulledEpisodes, 0);
    expect(records.listAllWithTombstones(), hasLength(2));
  });

  for (final watched in ['ep_sp', 'ep_2']) {
    test('仅看过特典或未覆盖正片不能把想看改成在看 · $watched', () async {
      const work = WorkId.trusted('work_1');
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: 'watched',
          workId: work,
          episodeId: EpisodeId(watched),
          variantId: const VariantId.trusted('video'),
          playedAtMs: 1,
          isCompleted: true,
        ),
      );
      final writes = <String>[];
      final c = await createSync(
        MockClient((req) async {
          if (req.method != 'GET') {
            writes.add(req.method);
            return http.Response('', 204);
          }
          if (req.url.path.endsWith('/episodes')) {
            return _jsonResponse({
              'data': [
                {
                  'type': 0,
                  'episode': {'id': 1001, 'type': 0, 'ep': 1, 'sort': 1},
                },
              ],
            });
          }
          return _jsonResponse({'type': 1});
        }),
      );
      final result = await c.syncWork(work);
      expect(writes, isEmpty);
      expect(result.matchedLocalEpisodeCount, 1);
      expect(result.localCompletedEpisodeCount, 0);
      expect(result.collectionUpdated, isFalse);
    });
  }

  test('远端读取期间调整合并集终点，不能误写进度或收藏', () async {
    const work = WorkId.trusted('work_1');
    final writes = <String>[];
    final c = await createSync(
      MockClient((req) async {
        if (req.method != 'GET') {
          writes.add(req.method);
          return http.Response('', 204);
        }
        if (!req.url.path.endsWith('/episodes')) {
          return _jsonResponse({'type': 1});
        }
        db.library.episodes.upsert(
          const EpisodeRecord(
            id: EpisodeId.trusted('ep_1'),
            workId: work,
            seasonNumber: 1,
            episodeNumber: 1,
            episodeNumberEnd: 2,
          ),
        );
        return watchedEpisode();
      }),
    );
    final result = await c.syncWork(work);
    expect(writes, isEmpty);
    expect(result.pulledEpisodes, 0);
    expect(result.skippedReason, isNotNull);
  });
  for (final mode in ['旧完播', '旧断点', '同名键冲突', '旧记录更晚']) {
    test('跨作品旧记录隔离 · $mode', () async {
      const work = WorkId.trusted('work_1');
      const other = WorkId.trusted('other');
      const ep = EpisodeId.trusted('ep_1');
      final records = db.userState.playbackRecords;
      final oldId = mode == '同名键冲突' ? 'tracker_pull_work_1_ep_1' : 'foreign';
      records.upsert(
        PlaybackRecordEntity(
          id: oldId,
          workId: other,
          episodeId: ep,
          variantId: const VariantId.trusted('unrelated'),
          playedAtMs: 1000,
          positionSeconds: 86,
          durationSeconds: 300,
          isCompleted: mode == '旧完播',
        ),
      );
      if (mode == '旧记录更晚') {
        records.upsert(
          const PlaybackRecordEntity(
            id: 'current',
            workId: work,
            episodeId: ep,
            variantId: VariantId.trusted('valid'),
            playedAtMs: 200,
            positionSeconds: 40,
            isCompleted: true,
          ),
        );
      }
      final writes = <String>[];
      final c = await createSync(
        MockClient((req) async {
          if (req.method != 'GET') {
            writes.add(req.method);
            return http.Response('', 204);
          }
          if (req.url.path.endsWith('/episodes')) {
            return _jsonResponse({
              'data': [
                {
                  'type': mode == '旧完播' || mode == '旧记录更晚' ? 0 : 2,
                  'episode': {'id': 1001, 'type': 0, 'ep': 1, 'sort': 1},
                },
              ],
            });
          }
          return _jsonResponse({'type': 3});
        }),
      );
      final result = await c.syncWork(work);
      expect(result.errorMessage, isNull);
      expect(writes, mode == '旧记录更晚' ? ['PATCH'] : isEmpty);
      final old = records.findLatestByEpisode(ep, workId: other);
      expect(old?.id, oldId);
      expect(old?.positionSeconds, 86);
      expect(old?.isCompleted, mode == '旧完播');
      final current = records.findLatestByEpisode(ep, workId: work);
      if (mode == '旧完播') {
        expect(current, isNull);
      } else {
        expect(current?.isCompleted, isTrue);
        expect(current?.id, isNot(oldId));
        expect(current?.variantId.value, isNot('unrelated'));
      }
    });
  }
  for (final mode in ['已排队', '排队时已退避', '选定作品', '全库已补推', '读取期间', '重复取消', '推送期间', '无事件本地撤销', '零秒撤销', '另一作品']) {
    test('双向同步保留较新的用户撤销操作 · $mode', () async {
      const work = WorkId.trusted('work_1');
      const first = EpisodeId.trusted('ep_1');
      const second = EpisodeId.trusted('ep_2');
      final records = db.userState.playbackRecords;
      final patch = mode == '推送期间' || mode == '无事件本地撤销';
      final calls = <String>[];
      var changed = false;
      void record(bool done) {
        records.upsert(
          PlaybackRecordEntity(
            id: 'action',
            workId: work,
            episodeId: first,
            variantId: const VariantId.trusted('local-v1'),
            playedAtMs: done ? 1 : 2,
            updatedAtMs: done ? 1 : 2,
            positionSeconds: mode == '零秒撤销' ? 0 : 42,
            isCompleted: done,
          ),
        );
      }

      void cancel() {
        if (changed) return;
        changed = true;
        if (mode != '另一作品') record(false);
        if (mode == '无事件本地撤销') return;
        eventBus.publish(
          EpisodeCompletionChangedEvent(
            workId: mode == '另一作品' ? const WorkId.trusted('other') : work,
            episodeId: first,
            completed: false,
            occurredAtMs: 2,
          ),
        );
      }

      if (patch || mode == '读取期间') record(true);
      if (mode == '重复取消' || mode == '零秒撤销') record(false);
      final c = await createSync(
        MockClient((req) async {
          if (req.method != 'GET') {
            calls.add(req.method);
            if (req.method == 'PATCH') cancel();
            return http.Response('', 204);
          }
          if (req.url.path.endsWith('/episodes')) {
            if (mode == '读取期间' || mode == '重复取消' || mode == '另一作品') cancel();
            return _jsonResponse({
              'total': 2,
              'data': [
                for (final n in [1, 2])
                  {
                    'type': n == 1 && (patch || mode == '零秒撤销') ? 0 : 2,
                    'episode': {'id': 1000 + n, 'type': 0, 'ep': n, 'sort': n},
                  },
              ],
            });
          }
          return _jsonResponse({'type': mode == '零秒撤销' ? 2 : 3});
        }),
        autoFlushOnEvent: false,
      );
      final queued = ['已排队', '排队时已退避', '选定作品', '全库已补推'].contains(mode);
      if (queued) {
        cancel();
        await c.waitForIdle();
        expect(c.pendingCount, 1);
        if (mode == '排队时已退避') {
          db.userState.trackerSyncQueue.markRetryFailed(
            c.pendingBangumiItems.single.queueKey,
            retryCount: 1,
            nextRetryAtMs: DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
            lastError: '稍后重试',
          );
        }
      }
      if (mode == '选定作品') {
        await c.syncSelectedWorks({work: 400602});
      } else if (mode == '全库已补推') {
        await c.syncAllLibraryWorks();
      } else {
        await c.syncWork(work);
      }
      await c.waitForIdle();
      if (mode == '另一作品') {
        expect(records.findLatestByEpisode(first)?.isCompleted, isTrue);
        expect(records.findLatestByEpisode(second)?.isCompleted, isTrue);
        return;
      }
      final latest = records.findLatestByEpisode(first);
      expect(latest?.isCompleted, isFalse);
      expect(latest?.positionSeconds, mode == '零秒撤销' ? 0 : 42);
      expect(latest?.variantId.value, 'local-v1');
      expect(
        calls,
        patch
            ? ['PATCH']
            : mode == '全库已补推'
            ? ['PUT']
            : isEmpty,
      );
      if (queued || mode == '零秒撤销') {
        expect(records.findLatestByEpisode(second)?.isCompleted, isTrue);
      }
    });
  }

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
          db.library.works.upsert(const WorkRecord(id: work, title: '重新绑定后', bangumiId: 9001));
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
        MockClient((req) async => _jsonResponse({'id': 42, 'username': 'fixture', 'nickname': '测试'})),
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
      final ready = dao.listDueForTracker('bangumi', nowMs: paused - 1, limit: 999).length;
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
    expect(records.findLatestByEpisode(const EpisodeId.trusted('ep_1'))?.isCompleted, true);
    expect(records.findLatestByEpisode(const EpisodeId.trusted('ep_2'))?.isCompleted, false);
    expect(records.findLatestByEpisode(const EpisodeId.trusted('ep_sp')), isNull);
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 0);
    expect(methods, everyElement('GET'));
    expect(queries.first['episode_type'], '0');
    expect(queries.first.containsKey('type'), isFalse);
  });

  void addWorks(int count) {
    for (var i = 1; i <= count; i++) {
      final id = WorkId('w$i');
      db.library.works.upsert(WorkRecord(id: id, title: '作品$i', bangumiId: 400602 + i));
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
              for (var i = start; i < start + 50 && i < 195; i++) {'subject_id': 400602 + i, 'type': i == 0 ? 2 : 3},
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
        verifiedProfile: const BangumiUserProfile(id: 123, username: 'sync_test', nickname: '测试'),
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
          checked.add(int.parse(r.url.pathSegments[r.url.pathSegments.length - 2]));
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
        verifiedProfile: const BangumiUserProfile(id: 123, username: 'sync_test', nickname: '测试'),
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
        await Future<void>.delayed(Duration(milliseconds: offset % 100 == 0 ? 1 : 5));
        active--;
        return _jsonResponse({
          'total': 621,
          'offset': offset,
          'data': [
            for (var i = offset; i < offset + 50 && i < 621; i++) {'subject_id': i + 1, 'type': 2},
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
              for (var i = offset; i < offset + 50 && i < (mode == 2 ? 51 : 52); i++)
                {'subject_id': mode == 0 && i == 50 ? 1 : i + 1, 'type': 3},
            ],
          });
        }),
      );
      addTearDown(client.close);
      final index = await client.fetchCollectionIndex(token: 'test_only', username: 'sync_test', subjects: {1, 79});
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
    final index = await client.fetchCollectionIndex(token: 'sample', username: 'sync_test', subjects: {1, 70});
    expect(index, {1: BangumiCollectionType.collect});
    expect(
      await client.fetchUserSubjectCollection(token: 'sample', username: 'sync_test', subjectId: 70),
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
    expect(await client.fetchUserSubjectCollection(token: 'sample', subjectId: 1), BangumiCollectionType.collect);
    expect(reads, 2);
    await expectLater(
      client.upsertUserSubjectCollection(token: 'sample', subjectId: 1, type: BangumiCollectionType.collect),
      throwsA(isA<BangumiApiException>()),
    );
    expect(writes, 1);
  });

  test('跳过原因区分未绑定和只有第零季正片', () async {
    db.library.works.upsert(const WorkRecord(id: WorkId.trusted('unset'), title: '未绑定'));
    db.library.works.upsert(const WorkRecord(id: WorkId.trusted('special'), title: '特别篇', bangumiId: 3));
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('sp0'),
        workId: WorkId.trusted('special'),
        seasonNumber: 0,
        episodeNumber: 5,
        category: EpisodeCategory.main,
      ),
    );
    final coordinator = await createSync(MockClient((r) async => _jsonResponse({}, statusCode: 500)));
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
    await coordinator.updateConfig(coordinator.config.copyWith(syncMode: BangumiSyncMode.pushOnly));
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 0);
    await coordinator.updateConfig(coordinator.config.copyWith(syncMode: BangumiSyncMode.autoCompleteAndPush));
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 1);
    status = 2;
    expect((await coordinator.syncAllLibraryWorks()).pulledEpisodes, 0);
    expect(db.userState.playbackRecords.findLatestByEpisode(const EpisodeId.trusted('ep_2')), isNull);
  });

  test('本地 PAT 不可读时保留完播队列及重试次数，恢复后正常补推', () async {
    final vault = _FaultingTrackerVault();
    final store = BangumiSyncConfigStore(
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      syncMetaDao: db.userState.syncMeta,
    );
    await store.saveConfig(const BangumiSyncConfig(enabled: true, autoSyncOnEpisodeComplete: true));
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
    expect(log.capturedMessages.join(' '), isNot(contains('synthetic-sensitive-pat-error')));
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
    await secureStorage.write(BangumiSyncConfigStore.patStorageKey, 'test_only');
    const work = WorkId.trusted('work_1');
    const first = EpisodeId.trusted('ep_1');
    const second = EpisodeId.trusted('ep_2');
    const src = SourceId.trusted('s');
    db.library.mediaSources.upsert(
      const MediaSourceRecord(id: src, kind: MediaSourceKind.local, label: '测试', location: 'D:/测试'),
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
    final expectedSecond = db.library.mediaVariants.listByWork(work).firstWhere((v) => v.episodeId == second).id;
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
      if (request.method == 'GET' && request.url.path == '/v0/users/-/collections/400602') {
        return _jsonResponse(<String, Object?>{'type': 3});
      }
      if (request.method == 'GET' && request.url.path == '/v0/users/-/collections/400602/episodes') {
        return _jsonResponse(<String, Object?>{
          'total': 2,
          'data': <Map<String, Object?>>[
            <String, Object?>{
              'type': remoteEpisodeStatuses[1001],
              'episode': <String, Object?>{'id': 1001, 'type': 0, 'sort': 1, 'ep': 1},
            },
            <String, Object?>{
              'type': remoteEpisodeStatuses[1002],
              'episode': <String, Object?>{'id': 1002, 'type': 0, 'sort': 2, 'ep': 2},
            },
          ],
        });
      }
      if (request.method == 'PUT' && request.url.path == '/v0/users/-/collections/-/episodes/1001') {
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
    for (final (id, time, done) in [('ep_1', 1, false), ('ep_2', 2, true), ('ep_2', 3, false), ('ep_sp', 4, true)]) {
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
    expect(queuedItem.nextRetryAtMs, equals(currentClock.millisecondsSinceEpoch + 30 * 1000));
    expect(queuedItem.lastError, isNot(contains(secretPat)));

    // 验证偏好库与日志内绝不包含 PAT 明文。
    await coordinator.updateConfig(coordinator.config.copyWith(autoMarkCollectionCompleted: true));
    final prefsDump = db.userState.scopedPrefs.findByNamespace('feature_tracker_sync.bangumi')?.payloadJson;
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
          return _jsonResponse(<String, Object?>{'id': 42, 'username': 'konata', 'nickname': '泉此方'});
        }
        return _jsonResponse(<String, Object?>{'title': 'Unauthorized'}, statusCode: 401);
      }

      if (auth == 'Bearer $expiredPat') {
        pushCallsWithExpired.add('${request.method} ${request.url.path}');
        return _jsonResponse(<String, Object?>{'title': 'Unauthorized'}, statusCode: 401);
      }

      if (auth == 'Bearer $freshPat') {
        pushCallsWithFresh.add('${request.method} ${request.url.path}');
        if (request.method == 'GET' && request.url.path == '/v0/users/-/collections/400602') {
          return _jsonResponse(<String, Object?>{'type': 3});
        }
        if (request.method == 'GET' && request.url.path == '/v0/users/-/collections/400602/episodes') {
          return _jsonResponse(<String, Object?>{
            'total': 2,
            'data': <Map<String, Object?>>[
              <String, Object?>{
                'type': 0,
                'episode': <String, Object?>{'id': 2001, 'type': 0, 'sort': 1, 'ep': 1},
              },
              <String, Object?>{
                'type': 0,
                'episode': <String, Object?>{'id': 2002, 'type': 0, 'sort': 2, 'ep': 2},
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
    await expectLater(coordinator.confirmOAuthAuthorization(), throwsA(isA<BangumiOAuthException>()));
    expect(coordinator.config.verifiedProfile?.id, 11);
    expect(await config.readToken(), 'old-pat');
    expect(coordinator.pendingCount, 1);
    account = 11;
    await session.stageAuthorization(pending);
    profileStatus = 502;
    await expectLater(coordinator.confirmOAuthAuthorization(), throwsA(isA<BangumiApiException>()));
    expect(await session.hasPendingAuthorization(), isTrue);
    expect(coordinator.pendingCount, 1);
    profileStatus = 200;
    expect((await coordinator.confirmOAuthAuthorization()).id, 11);
    final originalSession = await secureStorage.read(BangumiOAuthSessionStore.storageKey);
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
      await expectLater(config.readToken(), throwsA(isA<BangumiLocalCredentialUnavailable>()));
      expect(await config.readLegacyToken(), 'old-pat');
      expect(await secureStorage.read(BangumiOAuthSessionStore.storageKey), originalSession);
      expect(log.capturedMessages.join(' '), isNot(contains('synthetic-sensitive-oauth-error')));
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
    await expectLater(coordinator.confirmOAuthAuthorization(), throwsA(isA<BangumiOAuthException>()));
    expect(await config.hasToken(), isFalse);
    expect(coordinator.pendingCount, 1);
    // 明确记录旧绑定退出时无法确定归属，与从未绑定的首次 PAT 流程区分。
    config.writeQueueAccountId(-1, updatedAtMs: now.millisecondsSinceEpoch);
    await expectLater(coordinator.bindAndVerifyToken('other-pat'), throwsA(isA<BangumiOAuthException>()));
    expect(await config.hasToken(), isFalse);
    expect(coordinator.pendingCount, 1);
    config.writeQueueAccountId(11, updatedAtMs: now.millisecondsSinceEpoch);
    account = 12;
    await session.stageAuthorization(pending);
    await expectLater(coordinator.confirmOAuthAuthorization(), throwsA(isA<BangumiOAuthException>()));
    expect(await config.hasToken(), isFalse);
    await expectLater(coordinator.bindAndVerifyToken('other-pat'), throwsA(isA<BangumiOAuthException>()));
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
    final customProvider = _CustomTrackerProvider(id: 'anilist', name: 'AniList 测试适配器');

    final mockHttp = MockClient((request) async {
      if (request.method == 'GET' && request.url.path == '/v0/users/-/collections/400602') {
        return _jsonResponse(<String, Object?>{'type': 3});
      }
      if (request.method == 'GET' && request.url.path == '/v0/users/-/collections/400602/episodes') {
        return _jsonResponse(<String, Object?>{
          'total': 1,
          'data': <Map<String, Object?>>[
            <String, Object?>{
              'type': 0,
              'episode': <String, Object?>{'id': 3001, 'type': 0, 'sort': 1, 'ep': 1},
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
            subjectResolver: (trackerId, work) => trackerId == 'anilist' ? 'al_999' : work.bangumiId?.toString(),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final coordinator = container.read(trackerSyncCoordinatorProvider);
    expect(featureTrackerSyncManifest.id, equals('feature_tracker_sync'));
    expect(featureTrackerSyncManifest.dataProviders.single.id, equals('bangumi'));
    expect(
      await featureTrackerSyncManifest.dataProviders.single.let(
        (d) => (d as ProgressTrackerProviderContribution).provider.isConfigured(),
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
