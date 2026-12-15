import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_sources/feature_sources.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/test_storage_root.dart';

class _FakeHttpClient implements KonataHttpClientPort {
  KonataNetworkConfig _config = const KonataNetworkConfig(
    credential: 'fake-tmdb-key',
  );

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
  }) async {
    return KonataHttpResponse(
      statusCode: 200,
      headers: const <String, String>{},
      bodyBytes: Uint8List(0),
    );
  }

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
  }) => get(primaryUri);

  @override
  Future<KonataHttpResponse> post(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) => get(uri);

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
  }) => get(primaryUri);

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
  }) => get(primaryUri);
}

class _FakeGatewayFactory implements MediaSourceGatewayFactoryPort {
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    throw UnimplementedError();
  }
}

class _StubScrapePipeline extends ScrapePipeline {
  _StubScrapePipeline({
    required super.repository,
    required KonataHttpClientPort httpClient,
    required this.behavior,
  }) : _repo = repository,
       super(
         tmdbService: TmdbService(httpClient: httpClient),
         gatewayBuilder: (_) => throw UnimplementedError(),
       );

  final LibraryRepository _repo;
  final Future<ScrapeProgress> Function(
    LibraryRepository repo,
    MediaSource source,
    bool Function()? isCancelled,
    ScrapeProgressListener? onProgress,
    ScrapeWorkPersistedListener? onWorkPersisted,
  )
  behavior;

  @override
  Future<ScrapeProgress> scanAndScrapeSource(
    MediaSource source, {
    List<String>? scanRootsOverride,
    bool Function()? isCancelled,
    ScrapeProgressListener? onProgress,
    ScrapeWorkPersistedListener? onWorkPersisted,
  }) {
    return behavior(_repo, source, isCancelled, onProgress, onWorkPersisted);
  }
}

final class _OngoingPipeline extends ScrapePipeline {
  _OngoingPipeline({
    required super.repository,
    required KonataHttpClientPort httpClient,
    required this.visited,
  }) : super(
         tmdbService: TmdbService(httpClient: httpClient),
         gatewayBuilder: (_) => throw StateError('候选测试不访问目录'),
       );

  final List<String> visited;

  @override
  Future<SingleWorkSyncResult> syncSingleWorkDirectory(
    String workId, {
    bool Function()? isCancelled,
  }) async {
    visited.add(workId);
    return const SingleWorkSyncResult(changed: true);
  }
}

void main() {
  late Directory tempRoot;
  late KonataDatabaseBundle db;
  late ScopedPrefsStore prefs;
  late InMemoryDomainEventBus eventBus;
  late _FakeHttpClient httpClient;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('konata_scrape_ctrl_');
    db = KonataDatabaseBundle.openInMemory();
    prefs = ScopedPrefsStore(db.userState);
    eventBus = InMemoryDomainEventBus();
    httpClient = _FakeHttpClient();
  });

  tearDown(() async {
    await eventBus.dispose();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  test('后台巡检在多版本大库按去重集数挑选，保留冷却和手动触发', () async {
    const source = SourceId.trusted('ongoing');
    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: source,
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/测试',
      ),
    );
    db.library.engine.runTransaction((tx) {
      for (var i = 0; i < 300; i++) {
        final work = WorkId('w$i');
        db.library.works.upsertInTx(
          tx,
          WorkRecord(
            id: work,
            title: '作品$i',
            year: 2000,
            tmdbMediaType: i == 0 ? TmdbMediaType.tv : TmdbMediaType.movie,
          ),
        );
        for (var j = 0; j < 10; j++) {
          final episode = EpisodeId('e-$i-$j');
          db.library.episodes.upsertInTx(
            tx,
            EpisodeRecord(
              id: episode,
              workId: work,
              seasonNumber: 1,
              episodeNumber: j + 1,
            ),
          );
          for (var k = 0; k < 3; k++) {
            final path = '$i-$j-$k.mkv';
            db.library.mediaVariants.upsertInTx(
              tx,
              MediaVariantRecord(
                id: VariantId(path),
                sourceId: source,
                workId: work,
                episodeId: episode,
                fileName: path,
                relativePath: '$i/$path',
                fileSize: 1024,
                assetKind: k == 2 ? AssetKind.cdAlbum : AssetKind.video,
                externalSubtitles: ['$path.ass', '$path.srt'],
              ),
            );
          }
        }
      }
    });
    final visited = <String>[];
    var now = DateTime(2026, 12, 13);
    final controller = SourceScrapeController(
      databases: db,
      storageRoot: TestStorageRoot(tempRoot.path),
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: httpClient,
      gatewayFactory: _FakeGatewayFactory(),
      nowMs: () => now.millisecondsSinceEpoch,
      mappingLoaderOverride: () async => null,
      pipelineBuilder: ({required repository, required mappingIndex}) =>
          _OngoingPipeline(
            repository: repository,
            httpClient: httpClient,
            visited: visited,
          ),
    );
    addTearDown(controller.dispose);
    expect(await controller.runOngoingWorksAutoSyncIfDue(), 1);
    expect(await controller.runOngoingWorksAutoSyncIfDue(), 0);
    expect(visited, ['w0']);
    final samples = <int>[];
    for (var round = 0; round < 5; round++) {
      final timer = Stopwatch()..start();
      final count = await controller.runOngoingWorksAutoSyncIfDue(force: true);
      samples.add(timer.elapsedMicroseconds);
      expect(count, 1);
    }
    now = now.add(OngoingWorkAutoSyncConfig.minAutoSyncInterval);
    expect(await controller.runOngoingWorksAutoSyncIfDue(), 1);
    expect(visited, List.filled(7, 'w0'));
    stdout.writeln('巡检控制器 9000 版本候选耗时（微秒）$samples');
  });

  test('扫库状态机完整流转、记录上次扫描时间并广播领域事件', () async {
    const source = MediaSource(
      id: 'src_1',
      kind: MediaSourceKind.local,
      label: '本地动画库',
      location: 'D:/Anime',
    );
    await StorageScrapeRepository(db).upsertMediaSource(source);

    final phases = <ScrapeTaskStage>[];
    final controller = SourceScrapeController(
      databases: db,
      storageRoot: TestStorageRoot(tempRoot.path),
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: httpClient,
      gatewayFactory: _FakeGatewayFactory(),
      nowMs: () => 88000,
      mappingLoaderOverride: () async => null,
      pipelineBuilder: ({required repository, required mappingIndex}) =>
          _StubScrapePipeline(
            repository: repository,
            httpClient: httpClient,
            behavior:
                (repo, src, isCancelled, onProgress, onWorkPersisted) async {
                  onProgress?.call(
                    ScrapeProgress(
                      phase: ScrapePhase.scanning,
                      sourceId: src.id,
                      sourceLabel: src.label,
                      currentItemName: '孤独摇滚',
                      scannedDirectories: 2,
                      foundFiles: 12,
                    ),
                  );
                  await repo.upsertWork(
                    const Work(
                      id: 'w_bocchi',
                      title: '孤独摇滚！',
                      scrapeStatus: ScrapeStatus.matched,
                    ),
                  );
                  onProgress?.call(
                    ScrapeProgress(
                      phase: ScrapePhase.scraping,
                      sourceId: src.id,
                      sourceLabel: src.label,
                      currentItemName: '孤独摇滚！',
                      scannedDirectories: 2,
                      foundFiles: 12,
                      totalWorks: 1,
                      processedWorks: 1,
                      matchedWorks: 1,
                    ),
                  );
                  onWorkPersisted?.call(
                    'w_bocchi',
                    ScrapeStatus.matched,
                    '孤独摇滚！',
                  );
                  return ScrapeProgress(
                    phase: ScrapePhase.completed,
                    sourceId: src.id,
                    sourceLabel: src.label,
                    scannedDirectories: 2,
                    foundFiles: 12,
                    totalWorks: 1,
                    processedWorks: 1,
                    matchedWorks: 1,
                  );
                },
          ),
    );
    controller.addListener(() => phases.add(controller.phase.stage));
    addTearDown(controller.dispose);

    final workEvents = <LibraryWorkChangedEvent>[];
    final sub = eventBus.on<LibraryWorkChangedEvent>().listen(workEvents.add);
    addTearDown(() => unawaited(sub.cancel()));

    await expectLater(
      controller.scanSource(source, scanRootsOverride: const []),
      throwsArgumentError,
    );
    await expectLater(
      controller.scanSource(source, scanRootsOverride: const ['/']),
      throwsArgumentError,
    );
    await expectLater(
      controller.scanSource(source, scanRootsOverride: const ['../outside']),
      throwsArgumentError,
    );
    final terminal = await controller.scanSource(
      source,
      scanRootsOverride: const ['2024'],
    );
    await Future<void>.delayed(Duration.zero);

    expect(terminal, isA<ScrapeCompletedPhase>());
    expect(terminal.matchedWorks, 1);
    expect(
      phases,
      containsAllInOrder([
        ScrapeTaskStage.checkingIndex,
        ScrapeTaskStage.scanning,
        ScrapeTaskStage.running,
        ScrapeTaskStage.completed,
      ]),
    );
    expect(
      SourceScopePrefs.readLastScannedAt(
        prefs,
        source.id,
      )?.millisecondsSinceEpoch,
      88000,
    );
    expect(workEvents.any((e) => e.workId.value == 'w_bocchi'), isTrue);
  });

  test('主动取消扫描会标记 cancelRequested 并落入 ScrapeCancelledPhase', () async {
    const source = MediaSource(
      id: 'src_cancel',
      kind: MediaSourceKind.local,
      label: '取消验证源',
      location: 'D:/Anime2',
    );
    final enteredScrape = Completer<void>();
    final allowFinish = Completer<void>();

    final controller = SourceScrapeController(
      databases: db,
      storageRoot: TestStorageRoot(tempRoot.path),
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: httpClient,
      gatewayFactory: _FakeGatewayFactory(),
      mappingLoaderOverride: () async => null,
      pipelineBuilder: ({required repository, required mappingIndex}) =>
          _StubScrapePipeline(
            repository: repository,
            httpClient: httpClient,
            behavior:
                (repo, src, isCancelled, onProgress, onWorkPersisted) async {
                  onProgress?.call(
                    ScrapeProgress(
                      phase: ScrapePhase.scraping,
                      sourceId: src.id,
                      sourceLabel: src.label,
                      totalWorks: 5,
                      processedWorks: 1,
                    ),
                  );
                  enteredScrape.complete();
                  await allowFinish.future;
                  return ScrapeProgress(
                    phase: (isCancelled?.call() ?? false)
                        ? ScrapePhase.cancelled
                        : ScrapePhase.completed,
                    sourceId: src.id,
                    sourceLabel: src.label,
                    totalWorks: 5,
                    processedWorks: 1,
                  );
                },
          ),
    );
    addTearDown(controller.dispose);

    final scanFuture = controller.scanSource(
      source,
      scanRootsOverride: const ['2024'],
    );
    await enteredScrape.future;

    controller.cancelActiveScan();
    expect(controller.phase.cancelRequested, isTrue);

    allowFinish.complete();
    final terminal = await scanFuture;
    expect(terminal, isA<ScrapeCancelledPhase>());
  });

  test('本源待复核保留原排序和首个文件，文件单独提交也要更新订阅', () async {
    const a = SourceId.trusted('a');
    const b = SourceId.trusted('b');
    final lib = db.library;
    for (final source in [a, b]) {
      lib.mediaSources.upsert(
        MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.local,
          label: source.value,
          location: 'D:/${source.value}',
        ),
      );
    }
    void addFile(String id, String work, SourceId source, {int? deleted}) {
      lib.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId.trusted(id),
          workId: WorkId.trusted(work),
          sourceId: source,
          relativePath: '目录/$id',
          fileName: id,
          fileSize: 123,
          deletedAtMs: deleted,
          assetKind: id == 'album' ? AssetKind.cdAlbum : AssetKind.video,
        ),
      );
    }

    for (final id in [
      'b',
      'a',
      'recent',
      'matched',
      'unmatched',
      'empty',
      'other',
      'gone',
      'removed',
    ]) {
      lib.works.upsert(
        WorkRecord(
          id: WorkId.trusted(id),
          title: id == 'a' ? 'Z' : id,
          scrapeStatus: switch (id) {
            'matched' => ScrapeStatus.matched,
            'unmatched' => ScrapeStatus.unmatched,
            _ => ScrapeStatus.needsReview,
          },
          updatedAtMs: id == 'recent' ? 10 : 5,
          deletedAtMs: id == 'gone' ? 10 : null,
          isManualLocked: id == 'a',
          metadataLocked: id == 'a',
          reviewReason: '原因$id',
        ),
      );
      if (id != 'empty' && id != 'a') {
        addFile(
          'v-$id',
          id,
          id == 'other' ? b : a,
          deleted: id == 'removed' ? 1 : null,
        );
      }
    }
    addFile('foreign', 'a', b);
    addFile('deleted', 'a', a, deleted: 1);
    addFile('z.mkv', 'a', a);
    addFile('album', 'a', a);
    db.cache.artworkNegativeCache.upsert(
      const ArtworkNegativeCacheRecord(
        workId: WorkId.trusted('a'),
        slot: ArtworkSlot.logo,
        negativeUntilMs: 12345,
        probedSourceMask: 3,
        updatedAtMs: 1,
      ),
    );
    final controller = SourceScrapeController(
      databases: db,
      storageRoot: TestStorageRoot(tempRoot.path),
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: httpClient,
      gatewayFactory: _FakeGatewayFactory(),
    );
    addTearDown(controller.dispose);
    final initial = await controller.listNeedsReviewForSource('a');
    expect(initial.map((item) => item.work.id), ['recent', 'a', 'b']);
    final combined = await controller
        .watchNeedsReviewForSource('a', includeUnmatched: true)
        .first;
    expect(combined.map((item) => item.work.id), [
      'recent',
      'a',
      'b',
      'unmatched',
    ]);
    expect(combined.last.work.scrapeStatus, ScrapeStatus.unmatched);
    lib.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('book'),
        sourceId: b,
        workId: WorkId.trusted('unmatched'),
        relativePath: '仅附册',
        fileName: '仅附册',
        fileSize: 42,
        assetKind: AssetKind.scanGallery,
      ),
    );
    expect(
      (await controller
              .watchNeedsReviewForSource('b', includeUnmatched: true)
              .first)
          .map((entry) => entry.work.id),
      ['a', 'other'],
    );

    expect(initial.clear, throwsUnsupportedError);
    expect(initial[1].variantCount, 2);
    expect(initial[1].sampleRelativePath, '目录/z.mkv');
    expect(initial[1].work.isManualLocked, isTrue);
    expect(initial[1].work.metadataLocked, isTrue);
    expect(initial[1].work.reviewReason, '原因a');
    expect(initial[1].work.logoNegativeMask, 3);
    expect(initial[1].work.logoNegativeUntil?.millisecondsSinceEpoch, 12345);
    expect(
      (await controller.listNeedsReviewForSource(
        'b',
      )).map((item) => item.work.id),
      ['a', 'other'],
    );
    expect(await controller.listNeedsReviewForSource('missing'), isEmpty);

    final snapshots = <List<SourcePendingReviewWork>>[];
    final sub = controller.watchNeedsReviewForSource('a').listen(snapshots.add);
    addTearDown(sub.cancel);
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.single[1].variantCount, 2);
    lib.mediaVariants.softDelete(
      const VariantId.trusted('z.mkv'),
      deletedAtMs: 20,
    );
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last[1].sampleRelativePath, '目录/album');
    expect(snapshots.last[1].variantCount, 1);
    addFile('album', 'a', b);
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last.map((item) => item.work.id), ['recent', 'b']);
    addFile('new', 'empty', a);
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last.map((item) => item.work.id), [
      'recent',
      'b',
      'empty',
    ]);
    lib.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('b'),
        title: 'b',
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last.map((item) => item.work.id), ['recent', 'empty']);

    final before = snapshots.length;
    addFile('extra-1', 'empty', a);
    addFile('extra-2', 'empty', a);
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.length, before + 2);
    expect(snapshots.last.last.variantCount, 3);
    expect(snapshots.last, same(snapshots[before]));
    expect(snapshots.last.clear, throwsUnsupportedError);
    db.cache.artworkNegativeCache.upsert(
      const ArtworkNegativeCacheRecord(
        workId: WorkId.trusted('empty'),
        slot: ArtworkSlot.logo,
        negativeUntilMs: 54321,
        probedSourceMask: 2,
        updatedAtMs: 2,
      ),
    );
    lib.engine.changeBus.notifyTables(const {WorksSchema.table});
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last.last.work.logoNegativeMask, 2);
    await db.resetCacheDatabase(reopenImmediately: true);
    lib.engine.changeBus.notifyTables(const {WorksSchema.table});
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last.last.work.logoNegativeMask, 0);
    expect(snapshots.last.last.work.logoNegativeUntil, isNull);
  });

  test('本源待复核隔离查询仅返回属于指定媒体源的 needsReview 作品', () async {
    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_alpha',
        kind: MediaSourceKind.local,
        label: '源 A',
        location: 'D:/Alpha',
      ),
    );
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_beta',
        kind: MediaSourceKind.local,
        label: '源 B',
        location: 'D:/Beta',
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_rev_1',
        title: '待复核作品 A',
        scrapeStatus: ScrapeStatus.needsReview,
        reviewReason: 'ambiguous_candidates',
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'v_rev_1',
        workId: 'w_rev_1',
        sourceId: 'src_alpha',
        relativePath: 'AnimeA/01.mkv',
        fileName: '01.mkv',
        fileSize: 100,
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_rev_2',
        title: '待复核作品 B',
        scrapeStatus: ScrapeStatus.needsReview,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'v_rev_2',
        workId: 'w_rev_2',
        sourceId: 'src_beta',
        relativePath: 'AnimeB/01.mkv',
        fileName: '01.mkv',
        fileSize: 100,
      ),
    );

    final controller = SourceScrapeController(
      databases: db,
      storageRoot: TestStorageRoot(tempRoot.path),
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: httpClient,
      gatewayFactory: _FakeGatewayFactory(),
    );
    addTearDown(controller.dispose);

    final alphaItems = await controller.listNeedsReviewForSource('src_alpha');
    expect(alphaItems.length, 1);
    expect(alphaItems.first.work.id, 'w_rev_1');
    expect(alphaItems.first.sampleRelativePath, 'AnimeA/01.mkv');
  });

  test('自动归并有未完成步骤时仍显示已完成及迁移提示', () {
    final phase = ScrapeTaskPhase.fromProgress(
      const ScrapeProgress(
        phase: ScrapePhase.completed,
        errorMessage: '1 部已合并，播放历史未完整迁移',
        processedWorks: 3,
        totalWorks: 3,
        matchedWorks: 3,
      ),
    );
    expect(phase, isA<ScrapeCompletedPhase>());
    expect(phase.fraction, 1);
    expect(phase.matchedWorks, 3);
    expect(phase.errorMessage, '1 部已合并，播放历史未完整迁移');
  });

  test('ScrapeTaskPhase 准确投影归组状态、已扫目录视频统计及根作用域计数', () async {
    final phase = ScrapeTaskPhase.fromProgress(
      const ScrapeProgress(
        phase: ScrapePhase.grouping,
        sourceId: 'src_group',
        sourceLabel: '归组测试源',
        currentItemName: 'BDRip 解析',
        scannedDirectories: 3,
        foundFiles: 15,
        selectedRoots: <String>['2024', 'OVA'],
        folderVideoCounts: <String, int>{
          '2024/Frieren': 12,
          '2024/Bocchi': 6,
          'OVA/Special': 2,
        },
        completedFolders: <String>{'2024/Frieren'},
      ),
    );

    expect(phase, isA<ScrapeScanningPhase>());
    expect((phase as ScrapeScanningPhase).isGrouping, isTrue);
    expect(phase.totalVideos, 20);
    expect(phase.videosUnderRoot('2024'), 18);
    expect(phase.videosUnderRoot('OVA'), 2);
    expect(phase.visitedFolders, [
      '2024/Bocchi',
      '2024/Frieren',
      'OVA/Special',
    ]);
    expect(phase.statusLabel, contains('归组'));

    final controller = SourceScrapeController(
      databases: db,
      storageRoot: TestStorageRoot(tempRoot.path),
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: httpClient,
      gatewayFactory: _FakeGatewayFactory(),
    );
    addTearDown(controller.dispose);
    expect(await controller.runOngoingWorksAutoSyncIfDue(), 0);
  });
}
