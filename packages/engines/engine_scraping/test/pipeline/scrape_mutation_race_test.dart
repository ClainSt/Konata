import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

const _before = Work(id: 'inflight', title: '原作品', folderTmdbHint: 73, scrapeStatus: ScrapeStatus.needsReview);

const _manual = Work(
  id: 'inflight',
  title: '手动校正',
  tmdbId: 246,
  tmdbMediaType: TmdbMediaType.movie,
  bangumiId: 562,
  posterPath: '/local-poster.png',
  scrapeStatus: ScrapeStatus.matched,
  isManualLocked: true,
  metadataLocked: true,
  posterLocked: true,
);

final class _Rename implements WorkArtworkStoragePort {
  _Rename(this.onRename);

  final Future<void> Function(String id) onRename;
  @override
  Future<void> renameWorkFolderIfNeeded(String workId, String newTitle) => onRename(workId);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ScrapePipeline _pipeline(
  StorageScrapeRepository repo,
  MockClientHandler handler, {
  bool scan = false,
  WorkArtworkStoragePort? photos,
  Future<String?> Function(String, List<String>)? selectTextlessVariant,
}) {
  final client = KonataHttpClient(
    config: const KonataNetworkConfig(credential: 'fixture', bangumiBackupApiBase: '', tmdbBackupApiBase: ''),
    scheduler: PriorityHttpScheduler(maxRetries: 0),
    httpClient: MockClient(handler),
  );
  addTearDown(client.close);
  return ScrapePipeline(
    repository: repo,
    photosStorage: photos,
    selectTextlessVariant: selectTextlessVariant,
    tmdbService: TmdbService(httpClient: client),
    gatewayBuilder: (source) async =>
        scan ? TestLocalSourceGateway(rootPath: source.location) : throw StateError('重新匹配不应访问媒体源'),
    computeWorker: const ScrapeComputeWorker(useIsolate: false),
  );
}

void main() {
  for (final mode in ['更新候选', '清理失败', '目录只读']) {
    test('扫描保存后重命名图片目录期间$mode，不覆盖新候选或撤销发布', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      final dir = await Directory.systemTemp.createTemp('konata_review_');
      addTearDown(() => dir.delete(recursive: true));
      final source = MediaSource(id: 'src', kind: MediaSourceKind.local, label: '隔离盘', location: dir.path);
      await repo.upsertMediaSource(source);
      const path = '待确认电影/待确认电影.mkv';
      final file = File('${dir.path}/$path');
      await file.parent.create(recursive: true);
      await file.writeAsString('1');
      await repo.upsertWork(const Work(id: 'w', title: '待确认电影', scrapeStatus: ScrapeStatus.needsReview));
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'file',
          workId: 'w',
          sourceId: 'src',
          relativePath: path,
          fileName: '待确认电影.mkv',
          fileSize: 1,
        ),
      );
      Future<void> save(int id) => repo.saveScrapeCandidates('w', [
        ScrapeCandidateSummary(
          workId: 'w',
          rank: 1,
          title: '候选',
          tmdbId: id,
          mediaType: TmdbMediaType.movie,
          score: .8,
        ),
      ]);
      await save(70);
      if (mode == '清理失败') {
        db.bundle.cache.engine.execute(
          "CREATE TRIGGER fail_cache BEFORE DELETE ON scrape_candidates BEGIN SELECT RAISE(ABORT, '缓存失败'); END;",
        );
      }
      var renamed = false;
      final pipeline = _pipeline(
        repo,
        (req) async => jsonResponse({'results': <Object>[]}),
        scan: true,
        photos: _Rename((id) async {
          renamed = true;
          if (mode == '更新候选') await save(99);
          if (mode == '目录只读') throw const FileSystemException('无法移动图片');
        }),
      );
      final published = <String>[];
      final result = await pipeline.scanAndScrapeSource(
        source,
        onWorkPersisted: (id, status, title) => published.add(id),
      );
      expect(renamed, isTrue);
      expect(result.phase, ScrapePhase.completed);
      expect(published, ['w']);
      expect((await repo.getScrapeCandidates('w')).map((c) => c.tmdbId), mode == '更新候选' ? [99] : isEmpty);
    });
  }

  const sourceWork = Work(
    id: 'rebind',
    title: '误识别的旧剧集',
    tmdbId: 314,
    tmdbMediaType: TmdbMediaType.tv,
    matchedSeason: 2,
    tvdbId: 910,
    bangumiId: 561,
    bangumiScore: 8.4,
    year: 1998,
    posterPath: '/旧海报.jpg',
    backdropPath: '/旧背景.jpg',
    portraitBackdropPath: '/旧竖图.jpg',
    bangumiPosterPath: 'https://fixture.invalid/旧番组.jpg',
    logoPath: '/旧徽标.png',
    seriesId: 'old',
    seriesLabel: '旧系列',
    seriesOrder: 2,
    scrapeStatus: ScrapeStatus.matched,
  );
  const newMovie = Work(
    id: 'rebind',
    title: '另一部电影',
    tmdbId: 73,
    tmdbMediaType: TmdbMediaType.movie,
    scrapeStatus: ScrapeStatus.matched,
  );
  for (final lock in [false, true]) {
    test('孤立电影改为母剧特别篇保留同一番组，竖图锁 $lock', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      final existing = newMovie.copyWith(
        bangumiId: 77,
        bangumiScore: 7.9,
        portraitBackdropLocked: lock,
        portraitBackdropPath: 'photos/custom.jpg',
        isManualLocked: true,
      );
      await repo.upsertWork(existing);
      final pipeline = _pipeline(repo, (req) async => jsonResponse({'id': 789, 'name': '母剧', 'vote_count': 40}));
      final result = await pipeline.rebindWorkToTmdb(
        existing.id,
        789,
        TmdbMediaType.tv,
        matchedSeasonOverride: 0,
        markManualLocked: false,
        clearManualLockIfNoFieldLock: true,
      );
      final stored = (await repo.findWorkById(existing.id))!;
      for (final work in [result, stored]) {
        expect(work.bangumiId, 77);
        expect(work.bangumiScore, 7.9);
        expect(work.matchedSeason, 0);
        expect(work.isManualLocked, lock);
        if (lock) {
          expect(work.portraitBackdropPath, 'photos/custom.jpg');
        }
      }
    });
  }
  for (final reset in [false, true]) {
    test('手动绑定无关电影后，持久化的同步身份只指向新条目，重置锁 $reset', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      await repo.upsertWork(sourceWork.copyWith(clearSeries: true));
      final pipeline = _pipeline(repo, (req) async => jsonResponse({'id': 73, 'title': '另一部电影', 'vote_count': 25}));
      final updated = await pipeline.rebindWorkToTmdb(sourceWork.id, 73, TmdbMediaType.movie, resetManualLocks: reset);
      final stored = (await repo.findWorkById(sourceWork.id))!;
      expect(stored.tmdbId, 73);
      expect(stored.bangumiId, isNull);
      expect(stored.tvdbId, isNull);
      expect(stored.matchedSeason, isNull);
      expect(stored.year, isNull);
      expect(stored.bangumiScore, isNull);
      expect(stored.bangumiPosterPath, isNull);
      expect(stored.posterPath, isNull);
      expect(stored.backdropPath, isNull);
      expect(stored.logoPath, isNull);
      expect(updated.bangumiId, isNull);
      expect(
        db.bundle.library.engine.select("SELECT canonical_key FROM works WHERE id='rebind'").single['canonical_key'],
        'tmdb:movie:73:s0',
      );
    });
  }

  test('锁定空图时不回填主图、备用图及横竖背景，显式重置后可重新选图', () {
    const existing = Work(
      id: 'art',
      title: '锁空',
      posterLocked: true,
      backdropLocked: true,
      portraitBackdropLocked: true,
      logoLocked: true,
    );
    const candidate = Work(
      id: 'art',
      title: '新候选',
      posterPath: '/poster.jpg',
      posterFallback: '/fallback.jpg',
      backdropPath: '/landscape.jpg',
      portraitBackdropPath: '/portrait.jpg',
      logoPath: '/logo.png',
    );
    final merged = ScrapeWorkPersister.mergeWorkWithLocks(existing: existing, candidate: candidate);
    expect(merged.posterPath, isNull);
    expect(merged.posterFallback, isNull);
    expect(merged.backdropPath, isNull);
    expect(merged.portraitBackdropPath, isNull);
    expect(merged.logoPath, isNull);
    expect(merged.posterLocked && merged.backdropLocked && merged.portraitBackdropLocked && merged.logoLocked, isTrue);
    expect(
      ScrapeWorkPersister.mergeWorkWithLocks(existing: existing, candidate: candidate, resetManualLocks: true),
      same(candidate),
    );
  });

  test('同季普通重扫不让候选的系列备用图重新进入已保留的海报', () {
    const existing = Work(
      id: 'art',
      title: '第二季',
      tmdbId: 314,
      tmdbMediaType: TmdbMediaType.tv,
      matchedSeason: 2,
      posterPath: '/s2.jpg',
    );
    final candidate = existing.copyWith(posterPath: '/new.jpg', posterFallback: '/series.jpg');
    final merged = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: existing,
      candidate: candidate,
      preserveScanArtwork: true,
    );
    expect(merged.posterPath, existing.posterPath);
    expect(merged.posterFallback, isNull);
    expect(
      ScrapeWorkPersister.mergeWorkWithLocks(existing: existing, candidate: candidate).posterFallback,
      '/series.jpg',
    );
  });

  test('重新自动选图使用本季海报，仅允许已知远程备用图更新为系列图', () async {
    final repo = openTestScrapeDatabase().repository;
    final pipeline = _pipeline(repo, (req) async {
      if (req.url.path.endsWith('/tv/314')) {
        return jsonResponse({
          'id': 314,
          'name': '测试作品',
          'poster_path': '/series.jpg',
          'seasons': [
            {'season_number': 2, 'episode_count': 2, 'name': '第二季', 'poster_path': '/s2.jpg'},
          ],
        });
      }
      if (req.url.path.endsWith('/season/2')) {
        return jsonResponse({'season_number': 2, 'poster_path': '/s2.jpg', 'episodes': <Object>[]});
      }
      return http.Response('{}', 404);
    });
    for (final old in ['cover://custom.png', 'https://old.example.org/custom.jpg', '/previous.jpg']) {
      final work = Work(
        id: 'art',
        title: '第二季',
        tmdbId: 314,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 2,
        posterPath: '/old.jpg',
        posterFallback: old,
      );
      await repo.upsertWork(work);
      await pipeline.resetWorkFieldsToAuto('art', {WorkResetField.poster}, expectedArtwork: work);
      final saved = (await repo.findWorkById('art'))!;
      expect(saved.posterPath, '/s2.jpg');
      expect(saved.posterFallback, old == '/previous.jpg' ? '/series.jpg' : old);
      expect(saved.posterLocked, isFalse);
    }
  });

  for (final mode in ['命中同图', '无同图', '返回候选外地址', '比对异常']) {
    test('重新自动选图只比对本季海报和原横图的合格无字候选，未命中保留主视觉 · $mode', () async {
      final repo = openTestScrapeDatabase().repository;
      const work = Work(
        id: 'art',
        title: '测试作品 第二季',
        tmdbId: 314,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 2,
        posterPath: '/old.jpg',
        posterLocked: true,
        backdropPath: '/old-wide.jpg',
        backdropLocked: true,
        logoPath: '/manual.png',
        logoLocked: true,
      );
      await repo.upsertWork(work);
      Map<String, Object?> image(String path, {String? lang, bool wide = false, bool tiny = false}) => {
        'file_path': path,
        'iso_639_1': lang,
        'width': tiny ? 200 : (wide ? 1920 : 1000),
        'height': tiny ? 300 : (wide ? 1080 : 1500),
      };
      final calls = <(String, List<String>)>[];
      final pipeline = _pipeline(
        repo,
        (req) async {
          if (req.url.path.endsWith('/tv/314')) {
            return jsonResponse({
              'id': 314,
              'name': '测试作品',
              'poster_path': '/series.jpg',
              'backdrop_path': '/wide.jpg',
              'seasons': [
                {'season_number': 1, 'poster_path': '/s1.jpg'},
                {'season_number': 2, 'poster_path': '/s2.jpg'},
              ],
              'images': {
                'posters': [image('/series.jpg', lang: 'ja'), image('/series-clean.jpg')],
                'backdrops': [
                  image('/wide.jpg', wide: true, lang: 'ja'),
                  image('/wide-en.jpg', wide: true, lang: 'en'),
                  image('/wide-clean.jpg', wide: true),
                ],
              },
            });
          }
          if (req.url.path.endsWith('/season/2')) {
            return jsonResponse({
              'season_number': 2,
              'poster_path': '/s2.jpg',
              'episodes': <Object>[],
              'images': {
                'posters': [
                  image('/s2.jpg', lang: 'ja'),
                  image('/s2-en.jpg', lang: 'en'),
                  image('/s2-tiny.jpg', tiny: true),
                  image('/s2-clean.jpg'),
                ],
              },
            });
          }
          return http.Response('{}', 404);
        },
        selectTextlessVariant: (primary, candidates) async {
          calls.add((primary, candidates));
          return switch (mode) {
            '命中同图' => candidates.single,
            '返回候选外地址' => '/series-clean.jpg',
            '比对异常' => throw const SocketException('缩略图不可用'),
            _ => null,
          };
        },
      );
      final result = await pipeline.resetWorkFieldsToAuto(work.id, {
        WorkResetField.poster,
        WorkResetField.backdrop,
      }, expectedArtwork: work);
      // 比对异常由引擎回退处理，调用参数须在回调外核验。
      expect(calls, hasLength(2));
      expect(Map.fromEntries(calls.map((call) => MapEntry(call.$1, call.$2))), {
        '/s2.jpg': ['/s2-clean.jpg'],
        '/wide.jpg': ['/wide-clean.jpg'],
      });
      for (final saved in [result!, (await repo.findWorkById(work.id))!]) {
        expect(saved.matchedSeason, 2);
        expect(saved.posterPath, mode == '命中同图' ? '/s2-clean.jpg' : '/s2.jpg');
        expect(saved.backdropPath, mode == '命中同图' ? '/wide-clean.jpg' : '/wide.jpg');
        expect(saved.posterLocked || saved.backdropLocked, isFalse);
        expect(saved.logoPath, work.logoPath);
        expect(saved.logoLocked, isTrue);
      }
    });
  }

  test('新条目的确切编号不会沿用旧评分、旧海报或旧分组', () {
    final updated = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: sourceWork,
      candidate: newMovie.copyWith(bangumiId: 892),
    );
    expect(updated.bangumiId, 892);
    expect(updated.bangumiScore, isNull);
    expect(updated.bangumiPosterPath, isNull);
    expect(updated.posterPath, isNull);
    expect(updated.seriesId, isNull);
    expect(updated.tvdbId, isNull);
  });
  test('已有明确季号改季后不得以原季编号上报完播', () {
    final updated = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: sourceWork,
      candidate: const Work(id: 'rebind', title: '第三季', tmdbId: 314, tmdbMediaType: TmdbMediaType.tv, matchedSeason: 3),
    );
    expect(updated.bangumiId, isNull);
    expect(updated.bangumiScore, isNull);
    expect(updated.tvdbId, sourceWork.tvdbId);
  });
  test('同名同编号跨电影和剧集时不误用旧绑定', () {
    final updated = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: sourceWork,
      candidate: newMovie.copyWith(tmdbId: sourceWork.tmdbId),
    );
    expect(updated.bangumiId, isNull);
    expect(updated.tvdbId, isNull);
  });
  test('单独更换番组编号时不复用旧番组评分或封面', () {
    final updated = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: sourceWork,
      candidate: const Work(
        id: 'rebind',
        title: '正确番组',
        tmdbId: 314,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 2,
        bangumiId: 123,
      ),
    );
    expect(updated.bangumiId, 123);
    expect(updated.bangumiScore, isNull);
    expect(updated.bangumiPosterPath, isNull);
  });
  test('同一季刷新缺少补充数据时保留原绑定及艺术图', () {
    final updated = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: sourceWork,
      candidate: const Work(
        id: 'rebind',
        title: '同一部剧',
        tmdbId: 314,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 2,
      ),
    );
    expect(updated.bangumiId, sourceWork.bangumiId);
    expect(updated.tvdbId, sourceWork.tvdbId);
    expect(updated.bangumiScore, sourceWork.bangumiScore);
    expect(updated.posterPath, sourceWork.posterPath);
    expect(updated.seriesId, sourceWork.seriesId);
  });
  test('已人工锁定的艺术图和系列归属在重新绑定时继续保留', () {
    final updated = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: sourceWork.copyWith(seriesLocked: true, posterLocked: true, portraitBackdropLocked: true),
      candidate: newMovie,
    );
    expect(updated.seriesId, sourceWork.seriesId);
    expect(updated.posterPath, sourceWork.posterPath);
    expect(updated.portraitBackdropPath, sourceWork.portraitBackdropPath);
    expect(updated.logoPath, isNull);
    expect(updated.bangumiId, isNull);
  });

  for (final change in ['正常', '删除', '改绑']) {
    test('全库扫描等待详情时$change，其他作品照常写入', () async {
      final repo = openTestScrapeDatabase().repository;
      final dir = await Directory.systemTemp.createTemp('konata_scan_conflict_');
      addTearDown(() => dir.delete(recursive: true));
      final source = MediaSource(id: 'src', kind: MediaSourceKind.local, label: '隔离盘', location: dir.path);
      await repo.upsertMediaSource(source);
      const path = '原作品 {tmdbmovie-73}/原作品.mkv';
      for (final rel in [path, '另一部 {tmdbmovie-84}/另一部.mkv']) {
        final file = File('${dir.path}/$rel');
        await file.parent.create(recursive: true);
        await file.writeAsString('1');
      }
      await repo.upsertWork(_before);
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'variant',
          workId: 'inflight',
          sourceId: 'src',
          relativePath: path,
          fileName: '原作品.mkv',
          fileSize: 1,
        ),
      );
      var reached = false;
      final pipeline = _pipeline(repo, (req) async {
        final id = int.tryParse(req.url.pathSegments.last);
        if (id == 73 && !reached) {
          reached = true;
          if (change == '改绑') await repo.upsertWork(_manual);
          if (change == '删除') await repo.deleteWork(_before.id);
        }
        if (id == 73 || id == 84) {
          return jsonResponse({'id': id, 'title': id == 73 ? '旧响应' : '另一部', 'poster_path': '/$id.jpg'});
        }
        return http.Response('', 404);
      }, scan: true);
      final result = await pipeline.scanAndScrapeSource(source);
      expect(reached, isTrue);
      expect(result.phase, ScrapePhase.completed);
      expect(result.processedWorks, 2);
      expect((await repo.getAllWorks()).any((e) => e.tmdbId == 84), isTrue);
      final current = await repo.findWorkById(_before.id);
      switch (change) {
        case '正常':
          expect(current?.tmdbId, 73);
        case '删除':
          expect(current, isNull);
          expect(await repo.getVariantsByWork(_before.id), isEmpty);
        case '改绑':
          expect(current?.tmdbId, _manual.tmdbId);
          expect(current?.posterLocked, isTrue);
      }
    });
  }

  for (final locked in [false, true]) {
    test('重新匹配无命中保留${locked ? "手动确认" : "已上墙"}的原绑定与分集', () async {
      final repo = openTestScrapeDatabase().repository;
      final work = _manual.copyWith(isManualLocked: locked, metadataLocked: locked);
      await repo.upsertWork(work);
      const ep = Episode(id: 'ep-stable', workId: 'inflight', seasonNumber: 1, episodeNumber: 1, title: '保留第一集');
      await repo.upsertEpisode(ep);
      final before = (await repo.findWorkById(work.id))!;
      final pipeline = _pipeline(repo, (_) async => jsonResponse({'results': <Object?>[], 'total_results': 0}));
      final result = await pipeline.rematchReviewWork(work.id, expectedWork: before);
      expect(result.outcome, RematchWorkOutcome.unmatched);
      expect((await repo.findWorkById(work.id))!.scrapeStatus, ScrapeStatus.matched);
      expect((await repo.findWorkById(work.id))!.hasSameScrapeState(before), isTrue);
      expect(result.work!.hasSameScrapeState(before), isTrue);
      expect((await repo.getEpisodesByWork(work.id)).single.title, ep.title);
    });
  }

  test('没有其他编辑时正常匹配并保留手动选择的海报', () async {
    final repo = openTestScrapeDatabase().repository;
    await repo.upsertWork(_before.copyWith(posterPath: '/cover.jpg', posterLocked: true));
    final pipeline = _pipeline(
      repo,
      (req) async => req.url.path.endsWith('/movie/73')
          ? jsonResponse({'id': 73, 'title': '远程片名', 'poster_path': '/remote.jpg'})
          : http.Response('', 404),
    );
    final result = await pipeline.rematchReviewWork(_before.id);
    expect(result.outcome, RematchWorkOutcome.matched);
    final after = await repo.findWorkById(_before.id);
    expect(after?.title, '远程片名');
    expect(after?.tmdbId, 73);
    expect(after?.posterPath, '/cover.jpg');
    expect(after?.posterLocked, isTrue);
  });

  test('已匹配作品遇到限流时保持原匹配状态与人工锁定', () async {
    final repo = openTestScrapeDatabase().repository;
    await repo.upsertWork(_manual.copyWith(folderTmdbHint: 246));
    final before = await repo.findWorkById(_manual.id);
    final pipeline = _pipeline(repo, (_) async => http.Response('', 429));
    final result = await pipeline.rematchReviewWork(_manual.id);
    expect(result.outcome, RematchWorkOutcome.networkError);
    expect((await repo.findWorkById(_manual.id))!.hasSameScrapeState(before!), isTrue);
  });

  test('后台补图等待期间手动更新作品时不会把旧编号写回', () async {
    final repo = openTestScrapeDatabase().repository;
    await repo.upsertWork(
      _before.copyWith(tmdbId: 73, tmdbMediaType: TmdbMediaType.movie, scrapeStatus: ScrapeStatus.matched),
    );
    var changed = false;
    final pipeline = _pipeline(repo, (req) async {
      if (!changed) {
        changed = true;
        await repo.upsertWork(_manual);
      }
      return jsonResponse({'id': 73, 'title': '旧片名', 'poster_path': '/old.jpg'});
    });
    try {
      await pipeline.autoBindOrBackfillWorkTmdb(_before.id);
    } on ScrapeWorkConflict {
      // 后台任务发现冲突退出，保留新版本。
    }
    expect(changed, isTrue);
    expect((await repo.findWorkById(_before.id))?.tmdbId, _manual.tmdbId);
  });

  for (final delete in [false, true]) {
    for (final action in ['失败', '无候选', '自动绑定', '手动重绑']) {
      test('等待响应期间${delete ? '删除作品' : '手动改绑'}，旧请求$action 不得写回', () async {
        final repo = openTestScrapeDatabase().repository;
        await repo.upsertWork(_before);
        var changed = false;
        final pipeline = _pipeline(repo, (req) async {
          if (!changed) {
            changed = true;
            if (delete) {
              await repo.deleteWork(_before.id);
            } else {
              await repo.upsertWork(_manual);
            }
          }
          if (action == '失败') return http.Response('', 429);
          if (action == '无候选' || !req.url.path.endsWith('/movie/73')) {
            return http.Response('', 404);
          }
          return jsonResponse({'id': 73, 'title': '旧请求的候选', 'vote_count': 25});
        });
        Object? conflict;
        try {
          if (action == '手动重绑') {
            await pipeline.rebindWorkToTmdb(_before.id, 73, TmdbMediaType.movie);
          } else {
            await pipeline.rematchReviewWork(_before.id);
          }
        } catch (error) {
          conflict = error;
        }
        expect(changed, isTrue);
        final after = await repo.findWorkById(_before.id);
        if (delete) {
          expect(after, isNull);
        } else {
          expect(after?.title, _manual.title);
          expect(after?.tmdbId, _manual.tmdbId);
          expect(after?.bangumiId, _manual.bangumiId);
          expect(after?.posterPath, _manual.posterPath);
          expect(after?.posterLocked, isTrue);
          expect(after?.isManualLocked, isTrue);
          expect(after?.scrapeStatus, ScrapeStatus.matched);
        }
        expect(conflict, isA<ScrapeWorkConflict>());
      });
    }
  }
}
