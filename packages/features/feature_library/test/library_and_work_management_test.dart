import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_library/feature_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/test_storage_root.dart';

class _FakeHttpClient implements KonataHttpClientPort {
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
    statusCode: 404,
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

final class _DuringBinding extends _FakeHttpClient {
  _DuringBinding(this.onRequest, {this.movie});
  final String? movie;
  final Future<void> Function() onRequest;
  @override
  Future<KonataHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const {},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) async {
    await onRequest();
    if (movie != null && uri.path.endsWith('/movie/84')) {
      return KonataHttpResponse.text(movie!, statusCode: 200);
    }
    return KonataHttpResponse.text('{}', statusCode: 404);
  }
}

void main() {
  late Directory tempRoot;
  late KonataDatabaseBundle db;
  late ScopedPrefsStore prefs;
  late InMemoryDomainEventBus eventBus;
  late PhotosStorage photos;
  late StorageRootPort storageRoot;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('konata_lib_mgmt_');
    db = KonataDatabaseBundle.openInMemory();
    prefs = ScopedPrefsStore(db.userState);
    eventBus = InMemoryDomainEventBus();
    storageRoot = TestStorageRoot(tempRoot.path);
    photos = PhotosStorage(storageRoot: storageRoot);
  });

  tearDown(() async {
    await eventBus.dispose();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  for (final replaced in [false, true]) {
    test('复核队列采纳保留手选海报且拒绝同编号异类型替换 · $replaced', () async {
      final repo = StorageScrapeRepository(db);
      const work = Work(
        id: 'w',
        title: '待复核',
        scrapeStatus: ScrapeStatus.needsReview,
        posterPath: '/selected.jpg',
        posterLocked: true,
      );
      await repo.upsertWork(work);
      final displayed = await repo.findWorkById('w');
      await repo.saveScrapeCandidates('w', const [
        ScrapeCandidateSummary(
          workId: 'w',
          tmdbId: 84,
          mediaType: TmdbMediaType.movie,
          title: '新作',
          score: .91,
          rank: 1,
        ),
      ]);

      var triggered = false;
      final client = _DuringBinding(
        () async {
          if (replaced && !triggered) {
            triggered = true;
            await repo.saveScrapeCandidates('w', const [
              ScrapeCandidateSummary(
                workId: 'w',
                tmdbId: 84,
                mediaType: TmdbMediaType.tv,
                title: '另一部',
                score: .93,
                rank: 1,
              ),
            ]);
          }
        },
        movie:
            '{"id":84,"title":"新作","poster_path":"/remote.jpg","vote_count":85}',
      );
      client.updateConfig(const KonataNetworkConfig(credential: 'fixture'));
      final ctrl = WorkManagementController(
        databases: db,
        storageRoot: storageRoot,
        scopedPrefs: prefs,
        eventBus: eventBus,
        httpClient: client,
        photosStorage: photos,
      );
      final action = ctrl.bindWorkToTmdb(
        workId: 'w',
        tmdbId: 84,
        mediaType: TmdbMediaType.movie,
        expectedWork: displayed,
        requireReviewCandidate: true,
      );
      if (replaced) {
        await expectLater(action, throwsA(isA<ScrapeWorkConflict>()));
        expect(triggered, isTrue);
        expect(
          (await repo.getScrapeCandidates('w')).single.mediaType,
          TmdbMediaType.tv,
        );
        expect((await repo.findWorkById('w'))!.tmdbId, isNull);
        return;
      }
      await action;
      final updated = (await repo.findWorkById('w'))!;
      expect(updated.tmdbId, 84);
      expect(updated.title, '新作');
      expect(updated.posterPath, '/selected.jpg');
      expect(updated.posterLocked, isTrue);
      expect(await repo.getScrapeCandidates('w'), isEmpty);
    });
  }

  for (final action in ['保留原名', '应用候选', '重新匹配']) {
    test('复核队列对改绑后的条目拒绝$action', () async {
      final repo = StorageScrapeRepository(db);
      const work = Work(
        id: 'review',
        title: '我的原名',
        scrapeStatus: ScrapeStatus.needsReview,
      );
      await repo.upsertWork(work);
      var calls = 0;
      final ctrl = WorkManagementController(
        databases: db,
        storageRoot: storageRoot,
        scopedPrefs: prefs,
        eventBus: eventBus,
        httpClient: _DuringBinding(() async {
          calls++;
        }),
        photosStorage: photos,
      );
      final displayed = (await repo.findWorkById(work.id))!;
      await repo.upsertWork(
        work.copyWith(tmdbId: 55, scrapeStatus: ScrapeStatus.matched),
      );
      final result = switch (action) {
        '保留原名' => ctrl.dismissWorkReview(work.id, expectedWork: displayed),
        '应用候选' => ctrl.bindWorkToTmdb(
          workId: work.id,
          expectedWork: displayed,
          tmdbId: 66,
          mediaType: TmdbMediaType.tv,
        ),
        _ => ctrl.rematchReviewWork(work.id, expectedWork: displayed),
      };
      await expectLater(result, throwsA(isA<ScrapeWorkConflict>()));
      expect(calls, 0);
      expect((await repo.findWorkById(work.id))!.tmdbId, 55);
    });
  }

  test('无命中作品仍可从复核中心找回，确认后只在海报墙显示', () async {
    final repo = StorageScrapeRepository(db);
    const missed = Work(
      id: 'missing',
      title: '未识别文件',
      scrapeStatus: ScrapeStatus.unmatched,
    );
    await repo.upsertWork(missed);
    await repo.upsertMediaSource(
      const MediaSource(
        id: 's',
        label: '测试源',
        kind: MediaSourceKind.local,
        location: 'D:/test',
      ),
    );
    await repo.upsertWork(const Work(id: 'album', title: '仅有附册'));
    await repo.upsertWork(const Work(id: 'none', title: '空记录'));
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'f',
        workId: 'missing',
        sourceId: 's',
        relativePath: '测试/01.mkv',
        fileName: '01.mkv',
        fileSize: 42,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'a',
        workId: 'album',
        sourceId: 's',
        relativePath: '附册',
        fileName: '附册',
        fileSize: 42,
        assetKind: AssetKind.scanGallery,
      ),
    );

    await repo.upsertWork(
      const Work(
        id: 'locked',
        title: '人工确认',
        scrapeStatus: ScrapeStatus.unmatched,
        isManualLocked: true,
      ),
    );
    await repo.upsertWork(const Work(id: 'deleted', title: '已移除'));
    await repo.deleteWork('deleted');
    final ctrl = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      autoStart: false,
    );
    addTearDown(ctrl.dispose);
    await ctrl.reload();
    expect(ctrl.reviewWorks.map((w) => w.id), ['missing']);
    expect(ctrl.allVisibleItems.map((x) => x.work.id), ['locked']);
    final mgmt = WorkManagementController(
      databases: db,
      storageRoot: storageRoot,
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: _FakeHttpClient(),
      photosStorage: photos,
    );
    await mgmt.dismissWorkReview(
      missed.id,
      expectedWork: ctrl.reviewWorks.single,
    );
    await ctrl.reload();
    expect(ctrl.reviewWorks, isEmpty);
    expect(
      ctrl.allVisibleItems.map((x) => x.work.id),
      unorderedEquals(['locked', 'missing']),
    );
  });

  test('媒体库人工保留原名后，后续元数据刷新也不能替换该标题', () async {
    final repo = StorageScrapeRepository(db);
    const work = Work(
      id: 'review',
      title: '我的原名',
      scrapeStatus: ScrapeStatus.needsReview,
      reviewReason: '需确认',
    );
    await repo.upsertWork(work);
    final ctrl = WorkManagementController(
      databases: db,
      storageRoot: storageRoot,
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: _FakeHttpClient(),
      photosStorage: photos,
    );
    final accepted = await ctrl.dismissWorkReview('review');
    final persisted = (await repo.findWorkById('review'))!;
    final refreshed = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: persisted,
      candidate: persisted.copyWith(title: '新刮削名'),
    );
    expect(refreshed.title, work.title);
    expect(accepted.metadataLocked, isTrue);
    expect(persisted.metadataLocked, isTrue);
    expect(persisted.isManualLocked, isTrue);
    expect(persisted.reviewReason, isNull);
  });

  for (final hybrid in [false, true]) {
    test('手动绑定${hybrid ? "混合" : "纯番组"}保留原分集断点、缺集与片头分类', () async {
      final repo = StorageScrapeRepository(db);
      final ctrl = WorkManagementController(
        databases: db,
        storageRoot: storageRoot,
        scopedPrefs: prefs,
        eventBus: eventBus,
        httpClient: _FakeHttpClient(),
        photosStorage: photos,
      );
      await repo.upsertMediaSource(
        const MediaSource(
          id: 'src',
          kind: MediaSourceKind.local,
          label: '测试库',
          location: 'D:/fixture',
        ),
      );
      await repo.upsertWork(const Work(id: 'old', title: '原剧集', bangumiId: 28));
      await repo.upsertEpisode(
        const Episode(
          id: 'imported',
          workId: 'old',
          seasonNumber: 1,
          episodeNumber: 3,
          title: '人工保留集名',
          stillPath: '/old-03.jpg',
        ),
      );
      for (final (id, name) in [
        ('one', '作品 - 01.mkv'),
        ('three', '作品 - 03.mkv'),
        ('opening', 'NCOP 01.mkv'),
      ]) {
        await repo.upsertMediaVariant(
          MediaVariant(
            id: id,
            workId: 'old',
            sourceId: 'src',
            episodeId: id == 'three' ? 'imported' : null,
            relativePath: id == 'opening' ? '作品/SP/$name' : '作品/$name',
            fileName: name,
            fileSize: 100,
          ),
        );
      }
      db.userState.playbackRecords.upsert(
        const PlaybackRecordEntity(
          id: 'old::imported',
          workId: WorkId.trusted('old'),
          episodeId: EpisodeId.trusted('imported'),
          variantId: VariantId.trusted('three'),
          playedAtMs: 1000,
          positionSeconds: 257,
          durationSeconds: 1500,
        ),
      );
      const subject = BangumiSubjectCandidate(
        id: 28,
        name: '作品',
        score: 8.0,
        summary: '简介',
        posterUrl: 'https://fixture.invalid/poster.jpg',
      );
      const request = HybridMatchRequest(
        bangumiSubject: subject,
        tmdbDetail: TmdbWorkDetail(
          tmdbId: 89,
          mediaType: TmdbMediaType.tv,
          title: '作品',
        ),
        tmdbSeasonNumber: 1,
        startEpisodeNumber: 1,
      );
      await (hybrid
          ? ctrl.bindWorkHybrid(workId: 'old', request: request)
          : ctrl.bindWorkBangumiOnly(workId: 'old', bangumiSubject: subject));
      final episodes = {
        for (final e in await repo.getEpisodesByWork('old')) e.id: e,
      };
      final byFile = {
        for (final v in await repo.getVariantsByWork('old'))
          v.id: episodes[v.episodeId],
      };
      expect(byFile['opening']?.category, EpisodeCategory.extra);
      expect(byFile['one']?.episodeNumber, 1);
      final three = byFile['three']!;
      expect(three.episodeNumber, 3);
      expect(
        db.userState.playbackRecords
            .findLatestByEpisode(EpisodeId(three.id))
            ?.positionSeconds,
        257,
      );
      expect(three.title, '人工保留集名');
      expect(three.stillPath, '/old-03.jpg');
    });
    for (final change in ['正常', '删作品', '改名称', '改文件归属锁', '写分集失败']) {
      test('手动绑定${hybrid ? "混合" : "纯番组"} · $change', () async {
        final repo = StorageScrapeRepository(db);
        await repo.upsertMediaSource(
          const MediaSource(
            id: 'src',
            kind: MediaSourceKind.local,
            label: '测试库',
            location: 'D:/fixture',
          ),
        );
        const work = Work(
          id: 'old',
          title: '旧剧集',
          tmdbId: 7,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 3,
          tvdbId: 888,
          bangumiId: 999,
          year: 1998,
          bangumiScore: 9.8,
          voteAverage: 8.2,
          posterPath: '/old.jpg',
          logoPath: '/old-logo.png',
          backdropPath: '/old-back.jpg',
          seriesLabel: '旧标签',
          portraitBackdropPath: 'photos/locked.jpg',
          portraitBackdropLocked: true,
        );
        await repo.upsertWork(work);
        await repo.saveScrapeCandidates(work.id, const [
          ScrapeCandidateSummary(
            workId: 'old',
            tmdbId: 7,
            mediaType: TmdbMediaType.tv,
            title: '候选',
            score: 78,
            rank: 1,
          ),
        ]);
        const video = MediaVariant(
          id: 'v',
          sourceId: 'src',
          workId: 'old',
          relativePath: '作品/作品 - 01.mkv',
          fileName: '作品 - 01.mkv',
          fileSize: 100,
        );
        await repo.upsertMediaVariant(video);
        if (change == '写分集失败') {
          db.library.engine.execute(
            "CREATE TEMP TRIGGER fail_episode BEFORE INSERT ON episodes BEGIN SELECT RAISE(ABORT,'分集写入失败'); END;",
          );
        }
        var reached = false;
        Future<void> onRequest() async {
          if (reached) return;
          reached = true;
          switch (change) {
            case '删作品':
              await repo.deleteWork('old');
            case '改名称':
              await repo.upsertWork(
                work.copyWith(title: '已人工编辑', metadataLocked: true),
              );
            case '改文件归属锁':
              await repo.upsertMediaVariant(video.copyWith(workLocked: true));
          }
        }

        const subject = BangumiSubjectCandidate(
          id: 28,
          name: 'New',
          nameCn: '新作品',
          summary: '新简介',
          posterUrl: 'https://fixture.invalid/new.jpg',
        );
        const request = HybridMatchRequest(
          bangumiSubject: subject,
          tmdbDetail: TmdbWorkDetail(
            tmdbId: 73,
            mediaType: TmdbMediaType.movie,
            title: '新电影',
          ),
          tmdbSeasonNumber: 1,
          startEpisodeNumber: 1,
        );
        final ctrl = WorkManagementController(
          databases: db,
          storageRoot: storageRoot,
          scopedPrefs: prefs,
          eventBus: eventBus,
          httpClient: _DuringBinding(onRequest),
          photosStorage: photos,
        );
        final binding = hybrid
            ? ctrl.bindWorkHybrid(workId: 'old', request: request)
            : ctrl.bindWorkBangumiOnly(workId: 'old', bangumiSubject: subject);
        Object? failure;
        try {
          await binding;
        } catch (e) {
          failure = e;
        }
        expect(reached, isTrue);
        final actual = await repo.findWorkById('old');
        if (change == '正常') {
          expect(failure, isNull);
          expect(actual?.bangumiId, 28);
          expect(actual?.tmdbId, hybrid ? 73 : null);
          expect(actual?.tmdbMediaType, hybrid ? TmdbMediaType.movie : null);
          expect(actual?.matchedSeason, isNull);
          expect(actual?.tvdbId, isNull);
          expect(actual?.year, isNull);
          expect(actual?.bangumiScore, isNull);
          expect(actual?.voteAverage, isNull);
          expect(actual?.logoPath, isNull);
          expect(actual?.backdropPath, isNull);
          expect(actual?.portraitBackdropPath, 'photos/locked.jpg');
          expect((await repo.getScrapeCandidates('old')), isEmpty);
          expect(
            (await repo.getVariantsByWork('old')).single.episodeId,
            isNotNull,
          );
        } else if (change == '删作品') {
          expect(actual, isNull);
          expect(failure, isA<ScrapeWorkConflict>());
        } else {
          expect(actual?.title, change == '改名称' ? '已人工编辑' : '旧剧集');
          expect(actual?.bangumiId, 999);
          expect(await repo.getScrapeCandidates('old'), hasLength(1));
          expect(await repo.getEpisodesByWork('old'), isEmpty);
          final current = (await repo.getVariantsByWork('old')).single;
          expect(current.episodeId, isNull);
          expect(current.workLocked, change == '改文件归属锁');
          if (change == '写分集失败') {
            expect(failure.toString(), contains('分集写入失败'));
          } else {
            expect(failure, isA<ScrapeWorkConflict>());
          }
        }
      });
    }
  }

  test('KLG1 LibraryController 多维筛选、排序持久化与跨源角标识别', () async {
    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_local',
        kind: MediaSourceKind.local,
        label: '本地盘',
        location: 'D:/Anime',
      ),
    );
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_dav',
        kind: MediaSourceKind.webdav,
        label: '云盘',
        location: 'https://dav.local/anime',
      ),
    );

    await repo.upsertWork(
      const Work(
        id: 'w_frieren_local',
        title: '葬送的芙莉莲',
        year: 2023,
        tmdbId: 209867,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        bangumiScore: 8.6,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'v_f1',
        workId: 'w_frieren_local',
        sourceId: 'src_local',
        relativePath: 'Frieren/[VCB-Studio] Frieren - 01.mkv',
        fileName: '[VCB-Studio] Frieren - 01.mkv',
        fileSize: 1000,
      ),
    );

    await repo.upsertWork(
      const Work(
        id: 'w_frieren_dav',
        title: '葬送的芙莉莲',
        year: 2023,
        tmdbId: 209867,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        bangumiScore: 8.6,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'v_f2',
        workId: 'w_frieren_dav',
        sourceId: 'src_dav',
        relativePath: 'Frieren/[SweetSub] Frieren - 01.mkv',
        fileName: '[SweetSub] Frieren - 01.mkv',
        fileSize: 1200,
      ),
    );

    await repo.upsertWork(
      const Work(
        id: 'w_hidden',
        title: '隐藏番剧',
        year: 2020,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_review',
        title: '待复核番剧',
        scrapeStatus: ScrapeStatus.needsReview,
      ),
    );

    final controller = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
    );
    await controller.reload();

    expect(controller.allVisibleItems.length, 3);
    expect(controller.prefs.sortMode, LibrarySortMode.libraryOrder);
    expect(controller.displayedItems.map((e) => e.work.id), [
      'w_frieren_local',
      'w_frieren_dav',
      'w_hidden',
    ]);
    expect(
      controller.allVisibleItems
          .where((e) => e.work.id != 'w_hidden')
          .every((e) => e.crossSourceBadgeLabel != null),
      isTrue,
    );
    expect(controller.reviewWorks.map((w) => w.id), ['w_review']);
    controller.setOnlyMultiSource(true);
    expect(controller.displayedItems, isEmpty);
    expect(
      controller.allVisibleItems
          .where((e) => e.work.id != 'w_hidden')
          .every((e) => e.crossSourceBadgeLabel != null),
      isTrue,
    );
    controller.setOnlyMultiSource(false);
    controller.setSourceIdFilter('src_dav');
    expect(controller.displayedItems.single.work.id, 'w_frieren_dav');
    expect(controller.displayedItems.single.crossSourceBadgeLabel, '云盘');
    controller.setSourceIdFilter(null);

    controller.setReleaseGroupFilter('VCB-Studio');
    expect(controller.displayedItems.map((e) => e.work.id), [
      'w_frieren_local',
    ]);

    controller.setSortMode(LibrarySortMode.score);
    controller.setSortOrder(LibrarySortOrder.descending);
    controller.dispose();

    final restored = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      autoStart: false,
    );
    addTearDown(restored.dispose);
    expect(restored.prefs.sortMode, LibrarySortMode.score);
    expect(restored.prefs.sortOrder, LibrarySortOrder.descending);
    expect(restored.prefs.releaseGroupFilter, 'VCB-Studio');

    expect(restored.shouldEnableDesktopKeepAlive, isTrue);
    restored.setVideoPlaybackActive(true);
    expect(restored.shouldEnableDesktopKeepAlive, isFalse);
  });

  test('KLG1 海报版本角标只由正片可比较压制组或字幕组证明', () async {
    final repo = StorageScrapeRepository(db);
    for (final sourceId in ['src_a', 'src_b']) {
      await repo.upsertMediaSource(
        MediaSource(
          id: sourceId,
          kind: MediaSourceKind.webdav,
          label: sourceId,
          location: 'https://fixture.invalid/$sourceId',
        ),
      );
    }

    Future<void> seed(
      String workId,
      List<MediaVariant> variants, {
      bool hasMain = true,
      String? title,
      ExtraKind? extraType,
    }) async {
      await repo.upsertWork(
        Work(
          id: workId,
          title: title ?? workId,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      if (hasMain) {
        await repo.upsertEpisode(
          Episode(
            id: '${workId}_main',
            workId: workId,
            seasonNumber: 1,
            episodeNumber: 1,
          ),
        );
      }
      await repo.upsertEpisode(
        Episode(
          id: '${workId}_extra',
          workId: workId,
          seasonNumber: 0,
          episodeNumber: 1,
          category: EpisodeCategory.extra,
          extraType: extraType,
        ),
      );
      await repo.upsertMediaVariantsBatch(variants);
    }

    MediaVariant variant(
      String workId,
      String id,
      String path, {
      String? slot = 'main',
      String sourceId = 'src_a',
      String? remoteId,
      AssetKind kind = AssetKind.video,
      String? resolution,
      List<String> subtitles = const [],
      String? releaseGroup = 'VCB-Studio',
      String? subtitleGroup,
      String fileName = '[VCB-Studio] Fixture - 01.mkv',
    }) => MediaVariant(
      id: '${workId}_$id',
      workId: workId,
      episodeId: slot == null ? null : '${workId}_$slot',
      sourceId: sourceId,
      relativePath: path,
      fileName: fileName,
      fileSize: 100,
      remoteFileId: remoteId,
      assetKind: kind,
      releaseGroup: releaseGroup,
      subtitleGroup: subtitleGroup,
      resolution: resolution,
      audioCodec: 'FLAC+Aac',
      externalSubtitles: subtitles,
    );

    await seed('single', [
      variant(
        'single',
        'episode',
        'BD/01.mkv',
        subtitles: ['01.sc.ass', '01.tc.ass'],
      ),
      for (var i = 1; i <= 3; i++)
        variant('single', 'x$i', 'BD/SP/$i.mkv', slot: 'extra'),
      variant('single', 'cd', 'BD/CD', kind: AssetKind.cdAlbum),
      variant('single', 'scan', 'BD/Scan', kind: AssetKind.scanGallery),
    ]);
    await seed('stable_alias', [
      variant('stable_alias', 'a', 'A/01.mkv', remoteId: 'known-id'),
      variant('stable_alias', 'b', 'B/01.mkv', remoteId: 'known-id'),
    ]);
    await seed('same_path', [
      variant('same_path', 'a', 'A/01.mkv'),
      variant('same_path', 'b', 'A/01.mkv'),
    ]);
    await seed('cross_source', [
      variant('cross_source', 'a', 'BD/01.mkv', remoteId: 'same-id'),
      variant(
        'cross_source',
        'b',
        'BD/01.mkv',
        remoteId: 'same-id',
        sourceId: 'src_b',
      ),
    ]);
    await seed('real_versions', [
      variant('real_versions', 'a', 'BD/1080p/01.mkv', resolution: '1080p'),
      variant('real_versions', 'b', 'BD/2160p/01.mkv', resolution: '2160p'),
    ]);
    await seed('unknown_identity', [
      variant('unknown_identity', 'a', ''),
      variant('unknown_identity', 'b', ''),
    ]);
    await seed('partial_identity', [
      variant('partial_identity', 'known', 'BD/01.mkv', remoteId: 'known-id'),
      variant('partial_identity', 'unknown', 'BD/01.mkv'),
    ]);
    await seed('unlabeled', [
      variant('unlabeled', 'a', 'BOX1/01.mkv', releaseGroup: null),
      variant('unlabeled', 'b', 'BOX2/01.mkv', releaseGroup: null),
    ]);
    await seed('spellings', [
      variant('spellings', 'a', 'BOX1/01.mkv'),
      variant(
        'spellings',
        'b',
        'BOX2/01.mkv',
        releaseGroup: ' vcb _ studio [v2] ',
      ),
    ]);
    await seed('known_release', [
      variant('known_release', 'a', 'BOX1/01.mkv'),
      variant(
        'known_release',
        'b',
        'BOX2/01.mkv',
        sourceId: 'src_b',
        releaseGroup: 'UHA-WINGS',
      ),
    ]);
    await seed('known_subtitle', [
      variant('known_subtitle', 'a', 'BOX1/01.mkv', subtitleGroup: 'Sakura'),
      variant('known_subtitle', 'b', 'BOX2/01.mkv', subtitleGroup: 'Orchid'),
    ]);
    await seed('one_known', [
      variant('one_known', 'a', 'BOX1/01.mkv', subtitleGroup: 'Sakura'),
      variant(
        'one_known',
        'b',
        'BOX2/01.mkv',
        releaseGroup: null,
        subtitleGroup: '未知',
      ),
    ]);
    await seed('conflicting_alias', [
      variant('conflicting_alias', 'a', 'BOX1/01.mkv', remoteId: 'same'),
      variant(
        'conflicting_alias',
        'alias',
        'BOX2/01.mkv',
        remoteId: 'same',
        releaseGroup: 'UHA-WINGS',
      ),
      variant(
        'conflicting_alias',
        'b',
        'BOX3/01.mkv',
        releaseGroup: 'UHA-WINGS',
      ),
    ]);
    await seed('cross_field', [
      variant('cross_field', 'a', 'BOX1/01.mkv'),
      variant(
        'cross_field',
        'b',
        'BOX2/01.mkv',
        releaseGroup: null,
        subtitleGroup: 'Sakura',
      ),
    ]);
    await seed('three_proven', [
      variant('three_proven', 'a', 'BOX1/01.mkv', subtitleGroup: 'Sakura'),
      variant('three_proven', 'b', 'BOX2/01.mkv', subtitleGroup: 'Orchid'),
      variant('three_proven', 'c', 'BOX3/01.mkv', releaseGroup: 'UHA-WINGS'),
    ]);
    for (final suffix in ['a', 'b']) {
      final mirror = 'mirror_$suffix';
      await seed(mirror, [
        variant(
          mirror,
          'episode',
          'BD/Main/01.mkv',
          sourceId: 'src_$suffix',
          remoteId: 'copied-entry',
          releaseGroup: null,
          fileName: '01.mkv',
        ),
      ], title: '跨来源的无组正片');
      final menu = 'menu_only_$suffix';
      await seed(
        menu,
        [
          for (final box in [1, 2, 3])
            variant(
              menu,
              'box$box',
              'BOX$box/SPs/MENU01.mkv',
              sourceId: 'src_$suffix',
              slot: 'extra',
              releaseGroup: null,
              fileName: 'MENU01.mkv',
            ),
        ],
        hasMain: false,
        title: '跨来源的盒装菜单',
        extraType: ExtraKind.menu,
      );
    }
    await seed('only_extra', [
      variant('only_extra', 'x1', 'Extras/1.mkv', slot: 'extra'),
      variant('only_extra', 'x2', 'Extras/2.mkv', slot: 'extra'),
      variant('only_extra', 'loose', 'Import/file.mkv', slot: null),
    ], hasMain: false);

    final controller = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.reload();
    await controller.reload();

    final byId = {
      for (final item in controller.allVisibleItems) item.work.id: item,
    };
    const expected = {
      'single': 1,
      'stable_alias': 1,
      'same_path': 1,
      'cross_source': 1,
      'real_versions': 1,
      'unknown_identity': 1,
      'partial_identity': 1,
      'unlabeled': 1,
      'spellings': 1,
      'known_release': 2,
      'known_subtitle': 2,
      'one_known': 1,
      'conflicting_alias': 1,
      'cross_field': 1,
      'three_proven': 3,
      'mirror_a': 1,
      'mirror_b': 1,
      'menu_only_a': 1,
      'menu_only_b': 1,
      'only_extra': 1,
    };
    final persisted = await repo.getAllVariants();
    for (final entry in expected.entries) {
      expect(
        byId[entry.key]!.variants.map((variant) => variant.id),
        persisted
            .where((variant) => variant.workId == entry.key)
            .map((variant) => variant.id),
      );
    }
    expect(
      byId['real_versions']!.variants.map((variant) => variant.resolution),
      ['1080p', '2160p'],
    );
    expect(byId['single']!.releaseGroups, ['VCB-Studio']);
    expect(byId['single']!.sourceIds, ['src_a']);
    expect(byId['cross_source']!.sourceIds, ['src_a', 'src_b']);
    expect(byId['single']!.episodeCount, 1);
    expect(byId['only_extra']!.episodeCount, 3);
    expect({
      for (final entry in byId.entries)
        entry.key: entry.value.maxEpisodeVariantCount,
    }, expected);

    const sourceBadged = ['mirror_a', 'mirror_b', 'menu_only_a', 'menu_only_b'];
    for (final id in sourceBadged) {
      expect(byId[id]!.crossSourceBadgeLabel, isNotNull, reason: id);
    }
    expect(byId['known_release']!.maxEpisodeVariantCount, 2);
    expect(byId['known_subtitle']!.maxEpisodeVariantCount, 2);

    controller.setOnlyMultiSource(true);
    expect(
      controller.displayedItems.map((item) => item.work.id),
      unorderedEquals(
        expected.entries
            .where((entry) => entry.value > 1)
            .map((entry) => entry.key),
      ),
    );
    controller.setOnlyMultiSource(false);
    expect(
      controller.displayedItems.map((item) => item.work.id),
      containsAll(sourceBadged),
    );
    controller.setSourceIdFilter('src_b');
    final sourceMatches = {
      for (final item in controller.displayedItems) item.work.id: item,
    };
    expect(sourceMatches['mirror_b']!.crossSourceBadgeLabel, 'src_b');
    expect(sourceMatches['menu_only_b']!.crossSourceBadgeLabel, 'src_b');
    expect(sourceMatches, isNot(contains('mirror_a')));
    expect(sourceMatches, isNot(contains('menu_only_a')));
    expect(
      sourceMatches['menu_only_b']!.variants.map((variant) => variant.id),
      unorderedEquals([
        'menu_only_b_box1',
        'menu_only_b_box2',
        'menu_only_b_box3',
      ]),
    );
  });

  test('同一轮重复刷新合并，加载期间新增作品仍会重新读取', () async {
    final controller = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    var notifications = 0;
    Future<void>? trailing;
    controller.addListener(() {
      notifications++;
      if (notifications != 1) return;
      db.library.works.upsert(
        WorkRecord(
          id: WorkId('late-work'),
          title: 'Late work',
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      trailing = controller.reload();
    });
    final requests = [
      controller.reload(),
      controller.reload(),
      controller.reload(),
    ];
    await Future.wait(requests);
    await trailing;
    expect(notifications, 2);
    expect(controller.displayedItems.map((item) => item.work.id), [
      'late-work',
    ]);
    await controller.reload();
    expect(notifications, 3);
  });

  test('释放控制器后不执行已排队的刷新通知', () async {
    final controller = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      autoStart: false,
    );
    var notifications = 0;
    controller.addListener(() => notifications++);
    final pending = controller.reload();
    controller.dispose();
    await pending;
    await controller.reload();
    expect(notifications, 0);
  });
  test('入库序切换方向时保留相关性分层，稀疏筛选和刷新后按新数据排序', () async {
    void put(int i) => db.library.works.upsert(
      WorkRecord(
        id: WorkId('w$i'),
        title: i.isEven ? 'Anime ${40 - i}' : 'New Anime $i',
        year: i % 16 == 0 ? 2025 : 2024,
        scrapeStatus: i == 3 ? ScrapeStatus.needsReview : ScrapeStatus.matched,
      ),
    );
    for (var i = 0; i < 32; i++) {
      put(i);
    }
    final controller = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.reload();
    final initial = controller.displayedItems;
    final raw = controller.allVisibleItems;
    final visible = [
      for (var i = 0; i < 32; i++)
        if (i != 3) i,
    ];
    Iterable<String> ids() => controller.displayedItems.map((e) => e.work.id);
    expect(ids(), [for (final i in visible) 'w$i']);
    controller.setSearchQuery('Anime');
    var notifications = 0;
    controller.addListener(() => notifications++);
    controller.toggleSortOrder();
    controller.setSortOrder(LibrarySortOrder.descending);
    expect(notifications, 1);
    expect(ids(), [
      for (final i in visible.reversed)
        if (i.isEven) 'w$i',
      for (final i in visible.reversed)
        if (i.isOdd) 'w$i',
    ]);
    expect(controller.allVisibleItems, same(raw));
    expect(initial.first.work.id, 'w0');
    controller.setSearchQuery('');
    expect(ids(), [for (final i in visible.reversed) 'w$i']);
    expect(() => controller.displayedItems.clear(), throwsUnsupportedError);
    controller.setYearFilter(2025);
    expect(ids(), ['w16', 'w0']);
    controller.toggleSortOrder();
    expect(ids(), ['w0', 'w16']);
    controller.setYearFilter(1900);
    controller.toggleSortOrder();
    expect(ids(), isEmpty);
    db.library.works.softDelete(WorkId('w16'), deletedAtMs: 100);
    put(32);
    await controller.reload();
    controller.setYearFilter(2025);
    expect(ids(), ['w32', 'w0']);
    controller.toggleSortOrder();
    expect(ids(), ['w0', 'w32']);
    controller.setSortMode(LibrarySortMode.year);
    controller.toggleSortOrder();
    expect(ids(), ['w32', 'w0']);
    controller.toggleSortOrder();
    expect(ids(), ['w32', 'w0']);
  });

  test('偏好通知中断后切换入库方向会重新应用筛选', () async {
    for (final year in [2024, 2025]) {
      db.library.works.upsert(
        WorkRecord(
          id: WorkId('w$year'),
          title: '作品 $year',
          year: year,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
    }
    var fail = false;
    final controller = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      nowMs: () => fail ? throw StateError('中断通知') : 100,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.reload();
    expect(controller.displayedItems, hasLength(2));
    fail = true;
    expect(() => controller.setYearFilter(2025), throwsStateError);
    fail = false;
    controller.toggleSortOrder();
    expect(controller.displayedItems.single.work.id, 'w2025');
  });

  test('搜索复用有序快照且筛选排序及数据变更使快照失效', () async {
    void put(String id, String title, int year) {
      db.library.works.upsert(
        WorkRecord(
          id: WorkId(id),
          title: title,
          year: year,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
    }

    put('ten', 'Anime 10', 2020);
    put('two', 'Anime 2', 2021);
    put('other', 'Other', 2020);
    final controller = LibraryController(
      databases: db,
      scopedPrefs: prefs,
      eventBus: eventBus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.reload();
    controller.setSortMode(LibrarySortMode.title);
    List<String> ids() =>
        controller.displayedItems.map((item) => item.work.id).toList();
    controller.setSearchQuery('Anime');
    expect(ids(), ['two', 'ten']);
    controller.setSearchQuery('Anime 10');
    expect(ids(), ['ten']);
    controller.setSearchQuery('Anime');
    controller.setSortOrder(LibrarySortOrder.descending);
    expect(ids(), ['ten', 'two']);
    controller.setYearFilter(2021);
    expect(ids(), ['two']);
    put('three', 'Anime 3', 2021);
    await controller.reload();
    expect(ids(), ['three', 'two']);
    controller.setSearchQuery('');
    expect(ids(), ['three', 'two']);
    expect(() => controller.displayedItems.clear(), throwsUnsupportedError);
    controller.setYearFilter(null);
    expect(ids(), ['other', 'ten', 'three', 'two']);
    controller.setSearchQuery('Anime');
    expect(ids(), ['ten', 'three', 'two']);
    put('three', 'Renamed 3', 2021);
    await controller.reload();
    expect(ids(), ['ten', 'two']);
    controller.setSearchQuery('Renamed');
    expect(ids(), ['three']);
  });

  test('WorkManagementController 软删除仅清本地缓存与数据库墓碑，绝不触碰源文件', () async {
    final mediaDir = Directory('${tempRoot.path}/source_media/MyAnime');
    mediaDir.createSync(recursive: true);
    final videoFile = File('${mediaDir.path}/01.mkv');
    videoFile.writeAsStringSync('do-not-delete-user-media');

    await photos.writeArtwork(
      workId: 'w_del_1',
      subfolder: PhotoSubfolder.posters,
      cacheKey: 'poster.jpg',
      bytes: Uint8List.fromList([1, 2, 3]),
      title: '测试删除',
    );
    expect(
      await photos.readArtwork(
        workId: 'w_del_1',
        subfolder: PhotoSubfolder.posters,
        cacheKey: 'poster.jpg',
        title: '测试删除',
      ),
      isNotNull,
    );

    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(
      MediaSource(
        id: 'src_del',
        kind: MediaSourceKind.local,
        label: '本地源',
        location: '${tempRoot.path}/source_media',
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_del_1',
        title: '测试删除',
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertEpisode(
      const Episode(
        id: 'ep_del_1',
        workId: 'w_del_1',
        seasonNumber: 1,
        episodeNumber: 1,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_del_1',
        workId: 'w_del_1',
        episodeId: 'ep_del_1',
        sourceId: 'src_del',
        relativePath: 'MyAnime/01.mkv',
        fileName: '01.mkv',
        fileSize: 24,
      ),
    );

    final mgmt = WorkManagementController(
      databases: db,
      storageRoot: storageRoot,
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: _FakeHttpClient(),
      photosStorage: photos,
      nowMs: () => 99999,
    );

    final workEvents = <LibraryWorkChangedEvent>[];
    final sub = eventBus.on<LibraryWorkChangedEvent>().listen(workEvents.add);
    addTearDown(() => unawaited(sub.cancel()));

    final priorVariant = db.library.mediaVariants.findById(
      const VariantId.trusted('var_del_1'),
    )!;
    db.library.engine.execute("""
      CREATE TRIGGER reject_delete_variant BEFORE UPDATE ON media_variants
      WHEN NEW.id = 'var_del_1' AND NEW.deleted_at_ms IS NOT NULL
      BEGIN SELECT RAISE(ABORT, '注入删除媒体墓碑失败'); END;
    """);
    await expectLater(
      mgmt.deleteWork('w_del_1', ignoreFolderOnRescan: true),
      throwsA(predicate((error) => error.toString().contains('注入删除媒体墓碑失败'))),
    );
    await Future<void>.delayed(Duration.zero);
    expect(await repo.getIgnoredFolders('src_del'), isEmpty);
    expect(await repo.findWorkById('w_del_1'), isNotNull);
    expect(await repo.getEpisodesByWork('w_del_1'), hasLength(1));
    expect(await repo.getVariantsByWork('w_del_1'), hasLength(1));
    expect(workEvents, isEmpty);
    expect(
      await photos.readArtwork(
        workId: 'w_del_1',
        subfolder: PhotoSubfolder.posters,
        cacheKey: 'poster.jpg',
        title: '测试删除',
      ),
      isNotNull,
    );
    expect(videoFile.readAsStringSync(), 'do-not-delete-user-media');
    db.library.engine.execute('DROP TRIGGER reject_delete_variant');
    await mgmt.deleteWork('w_del_1', ignoreFolderOnRescan: true);
    await Future<void>.delayed(Duration.zero);

    expect(await repo.findWorkById('w_del_1'), isNull);
    expect(await repo.getEpisodesByWork('w_del_1'), isEmpty);
    expect(await repo.getVariantsByWork('w_del_1'), isEmpty);
    expect(
      db.library.mediaVariants
          .findById(const VariantId.trusted('var_del_1'), includeDeleted: true)
          ?.deletedAtMs,
      priorVariant.updatedAtMs > 99999 ? priorVariant.updatedAtMs : 99999,
    );
    expect(await repo.getIgnoredFolders('src_del'), ['MyAnime']);
    expect(workEvents.any((e) => e.reason == 'deleted'), isTrue);

    expect(
      await photos.readArtwork(
        workId: 'w_del_1',
        subfolder: PhotoSubfolder.posters,
        cacheKey: 'poster.jpg',
        title: '测试删除',
      ),
      isNull,
    );
    expect(
      db.library.works.listAll(includeDeleted: true).first.deletedAtMs,
      99999,
    );
    expect(videoFile.existsSync(), isTrue);
    expect(videoFile.readAsStringSync(), 'do-not-delete-user-media');
  });

  for (final fault in ['cache', 'photos', 'both']) {
    test('媒体库移除独立清理失败不阻断事件：$fault', () async {
      final cacheFails = fault != 'photos';
      final photosFail = fault != 'cache';
      final repo = StorageScrapeRepository(db);
      await repo.upsertWork(const Work(id: 'w_cleanup', title: '测试清理'));
      await repo.saveScrapeCandidates('w_cleanup', const [
        ScrapeCandidateSummary(
          workId: 'w_cleanup',
          tmdbId: 100,
          mediaType: TmdbMediaType.tv,
          title: '测试清理',
          score: .95,
          rank: 1,
          reasons: ['title_exact'],
        ),
      ]);
      await photos.writeArtwork(
        workId: 'w_cleanup',
        subfolder: PhotoSubfolder.posters,
        cacheKey: 'poster.jpg',
        bytes: Uint8List.fromList([1, 2, 3]),
        title: '测试清理',
      );
      var evictionCalls = 0;
      final managedPhotos = PhotosStorage(
        storageRoot: storageRoot,
        onEvictImageFile: (_) async {
          evictionCalls++;
          if (photosFail) throw StateError('注入受管图片清理失败');
        },
      );
      final mgmt = WorkManagementController(
        databases: db,
        storageRoot: storageRoot,
        scopedPrefs: prefs,
        eventBus: eventBus,
        httpClient: _FakeHttpClient(),
        photosStorage: managedPhotos,
        nowMs: () => 99999,
      );
      final events = <LibraryWorkChangedEvent>[];
      final sub = eventBus.on<LibraryWorkChangedEvent>().listen(events.add);
      addTearDown(sub.cancel);
      if (cacheFails) {
        db.cache.engine.execute("""
          CREATE TRIGGER reject_library_cache BEFORE DELETE ON scrape_candidates
          WHEN OLD.work_id = 'w_cleanup'
          BEGIN SELECT RAISE(ABORT, '注入候选清理失败'); END;
        """);
      }
      final result = await mgmt.deleteWork('w_cleanup');
      expect(result.removed, isTrue);
      expect(result.followUpComplete, isFalse);
      expect(result.followUpFailures, {
        if (cacheFails) WorkRemovalFollowUp.scrapeCandidates,
        if (photosFail) WorkRemovalFollowUp.photos,
      });
      await Future<void>.delayed(Duration.zero);
      expect(await repo.findWorkById('w_cleanup'), isNull);
      expect(
        await repo.getScrapeCandidates('w_cleanup'),
        hasLength(cacheFails ? 1 : 0),
      );
      expect(
        await photos.readArtwork(
          workId: 'w_cleanup',
          subfolder: PhotoSubfolder.posters,
          cacheKey: 'poster.jpg',
          title: '测试清理',
        ),
        photosFail ? isNotNull : isNull,
      );
      expect(events.map((event) => event.reason), ['deleted']);
      expect(evictionCalls, 1);
      final repeated = await mgmt.deleteWork(
        'w_cleanup',
        ignoreFolderOnRescan: true,
      );
      expect(repeated.removed, isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(evictionCalls, 1);
    });
  }

  test('作品合并途中写入失败时所有关系和锁定状态原子回滚', () async {
    final repo = StorageScrapeRepository(db, nowMs: () => 100);
    await repo.upsertMediaSource(
      MediaSource(
        id: 'src_atomic',
        kind: MediaSourceKind.local,
        label: '隔离素材',
        location: tempRoot.path,
      ),
    );
    await repo.upsertWork(const Work(id: 'w_atomic_source', title: '源作品'));
    await repo.upsertWork(const Work(id: 'w_atomic_target', title: '目标作品'));
    for (var i = 1; i <= 2; i++) {
      await repo.upsertEpisode(
        Episode(
          id: 'ep_atomic_$i',
          workId: 'w_atomic_source',
          seasonNumber: 1,
          episodeNumber: i,
          title: '第$i话',
        ),
      );
      final file = File('${tempRoot.path}/$i.mkv')..writeAsBytesSync([i, 2, 3]);
      await repo.upsertMediaVariant(
        MediaVariant(
          id: 'var_atomic_$i',
          workId: 'w_atomic_source',
          episodeId: 'ep_atomic_$i',
          sourceId: 'src_atomic',
          relativePath: '$i.mkv',
          fileName: '$i.mkv',
          fileSize: file.lengthSync(),
        ),
      );
    }
    final mgmt = WorkManagementController(
      databases: db,
      storageRoot: storageRoot,
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: _FakeHttpClient(),
      photosStorage: photos,
      nowMs: () => 200,
      sourceDeviceId: 'atomic-test',
    );
    List<Map<String, Object?>> snapshot() => [
      for (final table in ['works', 'episodes', 'media_variants'])
        for (final row in db.library.engine.select(
          'SELECT * FROM $table ORDER BY id',
        ))
          Map<String, Object?>.from(row),
    ];
    final before = snapshot();
    final tableEvents = <Set<String>>[];
    final workEvents = <LibraryWorkChangedEvent>[];
    final observedSnapshots = <List<Map<String, Object?>>>[];
    final tableSub = db.library.engine.changeBus.stream.listen((event) {
      tableEvents.add(event);
      observedSnapshots.add(snapshot());
    });
    final workSub = eventBus.on<LibraryWorkChangedEvent>().listen(
      workEvents.add,
    );
    addTearDown(tableSub.cancel);
    addTearDown(workSub.cancel);
    db.library.engine.execute("""
      CREATE TRIGGER reject_atomic_merge BEFORE UPDATE ON media_variants
      WHEN NEW.id = 'var_atomic_2' AND NEW.work_id = 'w_atomic_target'
      BEGIN SELECT RAISE(ABORT, '注入第二个媒体版本写入失败'); END;
    """);
    Future<WorkMergeOutcome> merge() => mgmt.mergeWorkIntoTarget(
      sourceWorkId: 'w_atomic_source',
      targetWorkId: 'w_atomic_target',
    );
    await expectLater(
      merge(),
      throwsA(predicate((error) => error.toString().contains('注入第二个媒体版本写入失败'))),
    );
    await Future<void>.delayed(Duration.zero);
    expect(snapshot(), before);
    expect(tableEvents, isEmpty);
    expect(workEvents, isEmpty);
    expect(await repo.getEpisodesByWork('w_atomic_target'), isEmpty);
    expect(await repo.getVariantsByWork('w_atomic_target'), isEmpty);
    expect(await repo.findWorkById('w_atomic_source'), isNotNull);
    db.library.engine.execute('DROP TRIGGER reject_atomic_merge');
    // 再在最后的墓碑写入处注入故障，验证已完成的前置写入也能回滚。
    db.library.engine.execute("""
      CREATE TRIGGER reject_atomic_tombstone BEFORE UPDATE ON works
      WHEN NEW.id = 'w_atomic_source' AND NEW.deleted_at_ms IS NOT NULL
      BEGIN SELECT RAISE(ABORT, '注入源作品墓碑写入失败'); END;
    """);
    await expectLater(
      merge(),
      throwsA(predicate((error) => error.toString().contains('注入源作品墓碑写入失败'))),
    );
    await Future<void>.delayed(Duration.zero);
    expect(snapshot(), before);
    expect(tableEvents, isEmpty);
    expect(workEvents, isEmpty);
    db.library.engine.execute('DROP TRIGGER reject_atomic_tombstone');
    final first = merge();
    final second = expectLater(merge(), throwsStateError);
    final outcome = await first;
    await second;
    await Future<void>.delayed(Duration.zero);
    expect(tableEvents, isNotEmpty);
    expect(
      tableEvents.first,
      containsAll(['works', 'episodes', 'media_variants']),
    );
    expect(observedSnapshots.first, snapshot());
    expect(
      workEvents.map((e) => e.reason),
      unorderedEquals(['merged_target', 'merged_source_deleted']),
    );
    expect(outcome.movedVariantCount, 2);
    expect(outcome.sourceDeleted, isTrue);
    expect(await repo.getVariantsByWork('w_atomic_target'), hasLength(2));
    expect(await repo.findWorkById('w_atomic_source'), isNull);
    final after = snapshot();
    await expectLater(merge(), throwsStateError);
    expect(snapshot(), after);
    for (var i = 1; i <= 2; i++) {
      expect(File('${tempRoot.path}/$i.mkv').readAsBytesSync(), [i, 2, 3]);
    }
  });

  for (final split in [false, true]) {
    for (final invalid in ['不存在', '已迁移', '重复', '空选择']) {
      test('作品关系编辑拒绝$invalid选择（拆包：$split）', () async {
        final repo = StorageScrapeRepository(db);
        await repo.upsertMediaSource(
          MediaSource(
            id: 'selection_source',
            kind: MediaSourceKind.local,
            label: '隔离来源',
            location: tempRoot.path,
          ),
        );
        for (final id in ['from', 'to', 'other']) {
          await repo.upsertWork(Work(id: id, title: id));
          await repo.upsertEpisode(
            Episode(
              id: 'ep_$id',
              workId: id,
              seasonNumber: 1,
              episodeNumber: 1,
            ),
          );
        }
        for (final (id, owner) in [
          ('valid', 'from'),
          ('kept', 'from'),
          ('moved', 'other'),
        ]) {
          File('${tempRoot.path}/$id.mkv').writeAsBytesSync([1, 2, 3]);
          await repo.upsertMediaVariant(
            MediaVariant(
              id: id,
              workId: owner,
              episodeId: 'ep_$owner',
              sourceId: 'selection_source',
              relativePath: '$id.mkv',
              fileName: '$id.mkv',
              fileSize: 3,
            ),
          );
        }
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'history',
            workId: 'from',
            episodeId: 'ep_from',
            variantId: 'valid',
            seasonNumber: 1,
            episodeNumber: 1,
            episodeTitle: '第1话',
            sourceType: MediaSourceKind.local,
            playedAt: DateTime.utc(2025),
            positionSeconds: 67,
            durationSeconds: 1441,
          ),
        );
        final mgmt = WorkManagementController(
          databases: db,
          storageRoot: storageRoot,
          scopedPrefs: prefs,
          eventBus: eventBus,
          httpClient: _FakeHttpClient(),
          photosStorage: photos,
          nowMs: () => 200,
        );
        List<Map<String, Object?>> snapshot() => [
          for (final table in ['works', 'episodes', 'media_variants'])
            for (final row in db.library.engine.select(
              'SELECT * FROM $table ORDER BY id',
            ))
              Map<String, Object?>.from(row),
          for (final row in db.userState.engine.select(
            'SELECT * FROM playback_records ORDER BY id',
          ))
            Map<String, Object?>.from(row),
          for (final row in db.cache.engine.select(
            'SELECT * FROM scrape_candidates ORDER BY work_id, rank',
          ))
            Map<String, Object?>.from(row),
        ];
        await Future<void>.delayed(Duration.zero);
        final before = snapshot();
        final tableEvents = <Set<String>>[];
        final workEvents = <LibraryWorkChangedEvent>[];
        final tableSub = db.library.engine.changeBus.stream.listen(
          tableEvents.add,
        );
        final workSub = eventBus.on<LibraryWorkChangedEvent>().listen(
          workEvents.add,
        );
        addTearDown(tableSub.cancel);
        addTearDown(workSub.cancel);
        final ids = switch (invalid) {
          '不存在' => ['valid', 'missing'],
          '已迁移' => ['valid', 'moved'],
          '重复' => ['valid', 'valid'],
          _ => <String>[],
        };
        await expectLater(
          split
              ? mgmt.splitVariantsToIndependentWork(
                  sourceWorkId: 'from',
                  variantIds: ids,
                )
              : mgmt.mergeWorkIntoTarget(
                  sourceWorkId: 'from',
                  targetWorkId: 'to',
                  onlyVariantIds: ids,
                ),
          throwsStateError,
        );
        await Future<void>.delayed(Duration.zero);
        expect(snapshot(), before);
        expect(tableEvents, isEmpty);
        expect(workEvents, isEmpty);
        for (final id in ['valid', 'kept', 'moved']) {
          expect(File('${tempRoot.path}/$id.mkv').readAsBytesSync(), [1, 2, 3]);
        }
      });
    }
  }

  for (final mode in ['整部', '部分', '拆包', '合并集', '相同分集', '特典', '音轨', '评分']) {
    test('媒体库归属变更保留正确的分集和播放记录 $mode', () async {
      final repo = StorageScrapeRepository(db);
      final ctrl = WorkManagementController(
        databases: db,
        storageRoot: storageRoot,
        scopedPrefs: prefs,
        eventBus: eventBus,
        httpClient: _FakeHttpClient(),
        photosStorage: photos,
      );
      final partial = mode == '部分' || mode == '拆包' || mode == '特典';
      final extra = mode == '特典';
      final range = mode == '合并集';
      final same = mode == '相同分集';
      final audio = mode == '音轨';
      final rating = mode == '评分';
      await repo.upsertMediaSource(
        MediaSource(
          id: 's',
          kind: MediaSourceKind.local,
          label: '测试盘',
          location: tempRoot.path,
        ),
      );
      await repo.upsertWork(
        Work(
          id: 'from',
          title: '源作品',
          bangumiId: rating ? 11 : null,
          bangumiScore: rating ? 7.8 : null,
        ),
      );
      await repo.upsertWork(
        Work(
          id: 'to',
          title: '目标作品',
          matchedSeason: 1,
          bangumiId: rating ? 12 : null,
        ),
      );
      Future<void> put(
        String owner,
        String vid,
        int number,
        int seconds, {
        bool album = false,
        bool sp = false,
        int? end,
      }) async {
        final ep = album ? 'cd::$vid' : 'e_$vid';
        if (!album) {
          await repo.upsertEpisode(
            Episode(
              id: ep,
              workId: owner,
              seasonNumber: sp ? 0 : 1,
              episodeNumber: number,
              episodeNumberEnd: end,
              category: sp ? EpisodeCategory.extra : EpisodeCategory.main,
              extraType: sp ? ExtraKind.sp : null,
            ),
          );
        }
        final name = album ? '$vid.flac' : '$vid.mkv';
        await repo.upsertMediaVariant(
          MediaVariant(
            id: vid,
            workId: owner,
            episodeId: album ? null : ep,
            sourceId: 's',
            assetKind: album ? AssetKind.cdAlbum : AssetKind.video,
            relativePath: name,
            fileName: name,
            fileSize: 10,
          ),
        );
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'r_$vid',
            workId: owner,
            episodeId: ep,
            variantId: vid,
            seasonNumber: sp ? 0 : 1,
            episodeNumber: number,
            episodeTitle: ep,
            sourceType: MediaSourceKind.local,
            playedAt: DateTime.utc(2024, 1, vid == 'v1' ? 4 : 2),
            positionSeconds: seconds,
            durationSeconds: 999,
          ),
        );
      }

      await put(
        'from',
        'v1',
        1,
        67,
        album: audio,
        sp: extra,
        end: range ? 2 : null,
      );
      if (partial) await put('from', 'v2', 3, 96);
      await put('to', 'v3', range || same || extra ? 1 : 5, 137, sp: extra);
      var dest = 'to';
      if (mode == '拆包') {
        dest = await ctrl.splitVariantsToIndependentWork(
          sourceWorkId: 'from',
          variantIds: ['v1'],
        );
      } else {
        final result = await ctrl.mergeWorkIntoTarget(
          sourceWorkId: 'from',
          targetWorkId: dest,
          onlyVariantIds: partial ? ['v1'] : null,
          categoryMode: extra
              ? MergeVideoCategoryMode.asExtra
              : audio
              ? MergeVideoCategoryMode.asMain
              : MergeVideoCategoryMode.preserve,
        );
        if (rating) {
          expect(result.targetWork.bangumiId, 12);
          expect(result.targetWork.bangumiScore, isNull);
        }
        expect(result.sourceDeleted, !partial);
      }
      final variants = await repo.getVariantsByWork(dest);
      final moved = variants.firstWhere((v) => v.id == 'v1');
      if (audio) {
        expect(moved.episodeId, isNull);
      } else {
        final eps = await repo.getEpisodesByWork(dest);
        final resolved = eps.singleWhere((e) => e.id == moved.episodeId);
        expect(resolved.episodeNumberEnd, range ? 2 : null);
        expect(resolved.episodeNumber, extra ? 2 : 1);
        if (same) expect(resolved.id, 'e_v3');
      }
      final records = await repo.getPlaybacksByWork(dest);
      expect(
        {for (final r in records) r.variantId: r.positionSeconds},
        {'v1': 67, if (!same && mode != '拆包') 'v3': 137},
      );
      expect(
        records.singleWhere((r) => r.variantId == 'v1').episodeId,
        audio ? 'cd::v1' : moved.episodeId,
      );
      final remaining = await repo.getPlaybacksByWork('from');
      expect(
        {for (final r in remaining) r.variantId: r.positionSeconds},
        {if (partial) 'v2': 96},
      );
    });
  }
  test('合并后历史库及图片冲突分别报告，保留两边原件并通知界面', () async {
    final repo = StorageScrapeRepository(db);
    final notes = DiagnosticLogStore();
    final ctrl = WorkManagementController(
      databases: db,
      storageRoot: storageRoot,
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: _FakeHttpClient(),
      photosStorage: photos,
      diagnosticLog: notes,
    );
    await repo.upsertMediaSource(
      MediaSource(
        id: 's',
        kind: MediaSourceKind.local,
        label: '测试盘',
        location: tempRoot.path,
      ),
    );
    final files = <File>[];
    for (final owner in ['from', 'to']) {
      await repo.upsertWork(Work(id: owner, title: owner));
      final folder = await photos.resolveSubfolderDirectory(
        owner,
        PhotoSubfolder.posters,
        title: owner,
      );
      folder.createSync(recursive: true);
      final file = File('${folder.path}/custom_same.jpg')
        ..writeAsStringSync(owner);
      files.add(file);
    }
    await repo.upsertEpisode(
      const Episode(id: 'a', workId: 'from', seasonNumber: 1, episodeNumber: 1),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'v',
        workId: 'from',
        episodeId: 'a',
        sourceId: 's',
        relativePath: 'a.mkv',
        fileName: 'a.mkv',
        fileSize: 10,
      ),
    );
    await repo.recordPlayback(
      PlaybackRecord(
        id: 'r',
        workId: 'from',
        episodeId: 'a',
        variantId: 'v',
        seasonNumber: 1,
        episodeNumber: 1,
        episodeTitle: '第一集',
        sourceType: MediaSourceKind.local,
        playedAt: DateTime.utc(2024),
        positionSeconds: 67,
        durationSeconds: 999,
      ),
    );
    db.userState.engine.execute('''
      CREATE TRIGGER reject_playback_move BEFORE INSERT ON playback_records
      WHEN NEW.work_id = 'to' BEGIN SELECT RAISE(ABORT, '注入写入失败'); END;
    ''');
    final changes = <String>[];
    final sub = eventBus.on<LibraryWorkChangedEvent>().listen(
      (event) => changes.add(event.workId.value),
    );
    addTearDown(sub.cancel);
    final result = await ctrl.mergeWorkIntoTarget(
      sourceWorkId: 'from',
      targetWorkId: 'to',
    );
    await Future<void>.delayed(Duration.zero);
    expect(result.sourceDeleted, isTrue);
    expect(result.followUpFailures, {
      WorkMergeFollowUp.playbackHistory,
      WorkMergeFollowUp.photos,
    });
    expect(changes, unorderedEquals(['from', 'to']));
    expect((await repo.getVariantsByWork('to')).single.id, 'v');
    expect((await repo.getPlaybacksByWork('from')).single.positionSeconds, 67);
    expect(await repo.getPlaybacksByWork('to'), isEmpty);
    expect(files.map((file) => file.readAsStringSync()), ['from', 'to']);
    expect(
      notes.snapshotEvents().map((e) => e.code),
      containsAll(['work_merge_playback_failed', 'work_merge_photos_failed']),
    );
  });
  test('作品合并与手动 Bangumi 绑定写入锁定标记并清空复核状态', () async {
    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_m',
        kind: MediaSourceKind.local,
        label: '本地',
        location: 'D:/Anime',
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_target',
        title: '目标作品',
        tmdbId: 123456,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_source',
        title: '待并入分集',
        year: 2024,
        bangumiScore: 8.1,
        scrapeStatus: ScrapeStatus.needsReview,
        reviewReason: 'ambiguous_candidates',
      ),
    );
    await repo.upsertEpisode(
      const Episode(
        id: 'ep_s2',
        workId: 'w_source',
        seasonNumber: 1,
        episodeNumber: 2,
        title: '第 02 话',
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_s2',
        workId: 'w_source',
        episodeId: 'ep_s2',
        sourceId: 'src_m',
        relativePath: 'Target/02.mkv',
        fileName: '02.mkv',
        fileSize: 500,
      ),
    );

    await repo.upsertWork(
      const Work(
        id: 'w_sibling',
        title: '目标作品第二季',
        tmdbId: 123456,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 2,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    final diagnosticLog = DiagnosticLogStore();
    db.library.engine.execute("""
      CREATE TRIGGER test_reject_series_group BEFORE INSERT ON series_groups
      BEGIN SELECT RAISE(ABORT, '注入系列编组失败'); END;
    """);
    final mgmt = WorkManagementController(
      databases: db,
      storageRoot: storageRoot,
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: _FakeHttpClient(),
      photosStorage: photos,
      nowMs: () => 77777,
      diagnosticLog: diagnosticLog,
    );

    final outcome = await mgmt.mergeWorkIntoTarget(
      sourceWorkId: 'w_source',
      targetWorkId: 'w_target',
    );
    expect(outcome.movedVariantCount, 1);
    expect(outcome.sourceDeleted, isTrue);
    expect(outcome.seriesReconciliationFailed, isTrue);
    expect(
      diagnosticLog.snapshotEvents().any(
        (e) => e.code == 'work_merge_series_reconcile_failed',
      ),
      isTrue,
    );
    db.library.engine.execute('DROP TRIGGER test_reject_series_group');
    await SeriesAutoLinker.reconcileAll(
      repository: repo,
      focusWorkIds: {'w_target'},
    );
    final groupId = (await repo.findWorkById('w_target'))?.seriesId;
    expect(groupId, isNotNull);
    expect((await repo.findWorkById('w_sibling'))?.seriesId, groupId);
    expect(outcome.targetWork.isManualLocked, isTrue);
    expect(outcome.targetWork.bangumiScore, 8.1);
    expect(await repo.findWorkById('w_source'), isNull);

    final targetVariants = await repo.getVariantsByWork('w_target');
    expect(targetVariants.length, 1);
    expect(targetVariants.first.workLocked, isTrue);

    await mgmt.bindWorkBangumiOnly(
      workId: 'w_target',
      bangumiSubject: const BangumiSubjectCandidate(
        id: 400123,
        name: 'Original Title',
        nameCn: '手工锁定新标题',
        year: 2024,
        score: 8.5,
      ),
    );
    final rebound = await repo.findWorkById('w_target');
    expect(rebound!.isManualLocked, isTrue);
    expect(rebound.bangumiId, 400123);
    expect(rebound.title, '手工锁定新标题');
    expect(rebound.scrapeStatus, ScrapeStatus.matched);
  });

  test('复核标签翻译、目录路径摘要、局部文件归类并入与独立作品拆包正确工作', () async {
    expect(
      ReviewReasonLabels.formatAll(const <String>[
        'network_error',
        'ambiguous_candidates',
        'network_error',
      ]),
      equals(<String>['元数据网络请求异常', '存在多个近似候选，需人工确认唯一条目']),
    );
    expect(ReviewReasonLabels.isNetworkDegradedReason('api_timeout'), isTrue);
    expect(
      ReviewReasonLabels.isNetworkDegradedReason('title_conflict'),
      isFalse,
    );

    final folderLabel = MediaDisplayFormatter.summarizeWorkFolderLabel(
      const <MediaVariant>[
        MediaVariant(
          id: 'v_1',
          workId: 'w_a',
          sourceId: 'src_1',
          relativePath: 'Season 1/01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
        ),
        MediaVariant(
          id: 'v_2',
          workId: 'w_a',
          sourceId: 'src_1',
          relativePath: 'Season 1/SP/NCOP.mkv',
          fileName: 'NCOP.mkv',
          fileSize: 50,
        ),
      ],
      sourcesById: const <String, MediaSource>{
        'src_1': MediaSource(
          id: 'src_1',
          kind: MediaSourceKind.local,
          label: '本机动画盘',
          location: 'D:/Anime',
        ),
      },
    );
    expect(folderLabel, equals('[本机动画盘] Season 1'));

    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_split',
        kind: MediaSourceKind.local,
        label: '本地',
        location: 'D:/Media',
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_mix',
        title: '混合作品目录',
        scrapeStatus: ScrapeStatus.needsReview,
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_keep',
        title: '目标收录作品',
        matchedSeason: 1,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertEpisode(
      const Episode(
        id: 'ep_m1',
        workId: 'w_mix',
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
        title: '第 1 集',
      ),
    );
    await repo.upsertEpisode(
      const Episode(
        id: 'ep_m2',
        workId: 'w_mix',
        seasonNumber: 1,
        episodeNumber: 2,
        category: EpisodeCategory.main,
        title: '第 2 集',
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_m1',
        workId: 'w_mix',
        episodeId: 'ep_m1',
        sourceId: 'src_split',
        relativePath: 'Mix/01.mkv',
        fileName: '01.mkv',
        fileSize: 100,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_m2',
        workId: 'w_mix',
        episodeId: 'ep_m2',
        sourceId: 'src_split',
        relativePath: 'Mix/SP01.mkv',
        fileName: 'SP01.mkv',
        fileSize: 80,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_m3',
        workId: 'w_mix',
        sourceId: 'src_split',
        relativePath: 'Mix/OVA/01.mkv',
        fileName: '01.mkv',
        fileSize: 90,
      ),
    );

    final mgmt = WorkManagementController(
      databases: db,
      storageRoot: TestStorageRoot(tempRoot.path),
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: _FakeHttpClient(),
      photosStorage: photos,
      nowMs: () => 55555,
    );

    // 部分文件按特典归类并入已有作品时，不删除仍有剩余文件的源作品。
    final partialOutcome = await mgmt.mergeWorkIntoTarget(
      sourceWorkId: 'w_mix',
      targetWorkId: 'w_keep',
      categoryMode: MergeVideoCategoryMode.asExtra,
      onlyVariantIds: const <String>['var_m2'],
    );
    expect(partialOutcome.sourceDeleted, isFalse);
    expect(partialOutcome.movedVariantCount, 1);
    expect(await repo.findWorkById('w_mix'), isNotNull);
    final keepEps = await repo.getEpisodesByWork('w_keep');
    expect(keepEps.any((e) => e.category == EpisodeCategory.extra), isTrue);

    List<Map<String, Object?>> snapshot() => [
      for (final table in ['works', 'episodes', 'media_variants'])
        for (final row in db.library.engine.select(
          'SELECT * FROM $table ORDER BY id',
        ))
          Map<String, Object?>.from(row),
    ];
    final beforeSplit = snapshot();
    db.library.engine.execute("""
      CREATE TRIGGER reject_split_variant BEFORE UPDATE ON media_variants
      WHEN NEW.id = 'var_m3' AND NEW.work_id <> 'w_mix'
      BEGIN SELECT RAISE(ABORT, '注入拆包归属失败'); END;
    """);
    await expectLater(
      mgmt.splitVariantsToIndependentWork(
        sourceWorkId: 'w_mix',
        variantIds: const <String>['var_m3'],
        initialTitle: '外传 OVA',
      ),
      throwsA(predicate((error) => error.toString().contains('注入拆包归属失败'))),
    );
    expect(snapshot(), beforeSplit);
    db.library.engine.execute('DROP TRIGGER reject_split_variant');

    // 拆出选中文件为独立待绑定作品。
    final splitWorkId = await mgmt.splitVariantsToIndependentWork(
      sourceWorkId: 'w_mix',
      variantIds: const <String>['var_m3'],
      initialTitle: '外传 OVA',
    );
    final splitWork = await repo.findWorkById(splitWorkId);
    expect(splitWork, isNotNull);
    expect(splitWork!.title, equals('外传 OVA'));
    final splitVariants = await repo.getVariantsByWork(splitWorkId);
    expect(splitVariants.length, 1);
    expect(splitVariants.first.id, equals('var_m3'));
    expect(splitVariants.first.workLocked, isTrue);
  });
}
