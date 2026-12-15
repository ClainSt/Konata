import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  group('ScrapeOrchestrator 端到端四段漏斗测试', () {
    late Directory tempRoot;
    late StorageScrapeRepository repo;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('konata_e2e_');
      repo = openTestScrapeDatabase().repository;
    });

    tearDown(() async {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    Future<void> touchFile(String relPath, [String content = '']) async {
      final file = File(p.joinAll([tempRoot.path, ...relPath.split('/')]));
      await file.parent.create(recursive: true);
      await file.writeAsString(content);
    }

    for (final scenario in ['收尾取消', '新进度覆盖旧进度', '主卡进度较新', '缺失文件历史']) {
      test('同源自动归并保护$scenario', () async {
        final source = MediaSource(
          id: 'local',
          kind: MediaSourceKind.local,
          label: '隔离盘',
          location: tempRoot.path,
        );
        await repo.upsertMediaSource(source);
        for (final id in ['a', 'b']) {
          await touchFile('$id/Show - 01.mkv', '1');
          await repo.upsertWork(
            Work(
              id: id,
              title: 'Show',
              tmdbId: 1,
              tmdbMediaType: TmdbMediaType.tv,
              matchedSeason: 1,
              scrapeStatus: ScrapeStatus.matched,
            ),
          );
          await repo.upsertEpisode(
            Episode(
              id: 'ep-$id',
              workId: id,
              seasonNumber: 1,
              episodeNumber: 1,
            ),
          );
          await repo.upsertMediaVariant(
            MediaVariant(
              id: 'v-$id',
              workId: id,
              episodeId: 'ep-$id',
              sourceId: source.id,
              relativePath: '$id/Show - 01.mkv',
              fileName: 'Show - 01.mkv',
              fileSize: 1,
            ),
          );
          await repo.recordPlayback(
            PlaybackRecord(
              id: '$id::ep-$id',
              workId: id,
              episodeId: 'ep-$id',
              variantId: 'v-$id',
              seasonNumber: 1,
              episodeNumber: 1,
              episodeTitle: '第一集',
              sourceType: source.kind,
              playedAt: DateTime.utc(
                2026,
                1,
                id == 'b' ? 2 : (scenario == '主卡进度较新' ? 3 : 1),
              ),
              positionSeconds: id == 'a' ? 10 : 70,
              durationSeconds: 120,
            ),
          );
        }
        if (scenario == '缺失文件历史') {
          await repo.recordPlayback(
            PlaybackRecord(
              id: 'b::missing',
              workId: 'b',
              episodeId: 'missing',
              variantId: 'missing-file',
              seasonNumber: 1,
              episodeTitle: '已移走的一集',
              sourceType: source.kind,
              playedAt: DateTime.utc(2026),
              positionSeconds: 40,
              durationSeconds: 120,
            ),
          );
        }
        var cancelled = false;
        final pipeline = ScrapePipeline(
          repository: repo,
          tmdbService: TmdbService(
            httpClient: TmdbHttpClient(
              config: const TmdbNetworkConfig(credential: '隔离'),
              scheduler: PriorityHttpScheduler(),
              httpClient: MockClient((_) async => throw StateError('不应请求元数据')),
            ),
          ),
          gatewayBuilder: (s) async =>
              TestLocalSourceGateway(rootPath: s.location),
          computeWorker: const ScrapeComputeWorker(useIsolate: false),
        );
        final result = await pipeline.scanAndScrapeSource(
          source,
          isCancelled: () => cancelled,
          onProgress: (progress) {
            if (scenario == '收尾取消' && progress.currentItemName.contains('收尾')) {
              cancelled = true;
            }
          },
        );
        final target = await repo.getPlaybacksByWork('a');
        final original = await repo.getPlaybacksByWork('b');
        if (scenario == '收尾取消') {
          expect(result.phase, ScrapePhase.cancelled);
          expect(await repo.getAllWorks(), hasLength(2));
          expect((await repo.findVariantById('v-b'))!.workId, 'b');
          expect(target.single.positionSeconds, 10);
          expect(original.single.positionSeconds, 70);
          return;
        }
        expect(result.phase, ScrapePhase.completed);
        expect((await repo.getAllWorks()).single.id, 'a');
        expect((await repo.findVariantById('v-b'))!.workId, 'a');
        if (scenario == '缺失文件历史') {
          expect(original.single.id, 'b::missing');
          expect(original.single.positionSeconds, 40);
        } else {
          expect(original, isEmpty);
        }
        expect(target.single.id, 'a::ep-a');
        final keepTarget = scenario == '主卡进度较新';
        expect(target.single.variantId, keepTarget ? 'v-a' : 'v-b');
        expect(target.single.positionSeconds, keepTarget ? 10 : 70);
      });
    }

    test('单作归并保留双身份链并排除无关、跨源及锁定文件', () async {
      for (final source in ['local', 'other']) {
        await repo.upsertMediaSource(
          MediaSource(
            id: source,
            kind: MediaSourceKind.local,
            label: source,
            location: 'D:/$source',
          ),
        );
      }
      Future<void> add(
        String id,
        int? bgm,
        int? tmdb, {
        bool locked = false,
        bool cross = false,
      }) async {
        await repo.upsertWork(
          Work(
            id: id,
            title: id,
            bangumiId: bgm,
            tmdbId: tmdb,
            tmdbMediaType: tmdb == null ? null : TmdbMediaType.tv,
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
        for (final source in ['local', if (cross) 'other']) {
          await repo.upsertMediaVariant(
            MediaVariant(
              id: '$id-$source',
              workId: id,
              sourceId: source,
              relativePath: '$id.mkv',
              fileName: '$id.mkv',
              fileSize: 1024,
              scopeLocked: locked,
            ),
          );
        }
      }

      await add('a', 1, null);
      await add('b', 1, 2);
      await add('c', null, 2, cross: true);
      await add('d', 3, null);
      await add('e', 3, null);
      await add('f', 1, null, locked: true);
      expect(await repo.mergeCandidateIds({'a'}), {'a', 'b', 'c', 'f'});
      final merged = await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
        repository: repo,
        sourceId: 'local',
        focusWorkIds: {'a'},
      );
      expect(merged.absorbedIds, {'a'});
      expect((await repo.findVariantById('a-local'))?.workId, 'b');
      for (final id in ['c', 'd', 'e', 'f']) {
        expect((await repo.findVariantById('$id-local'))?.workId, id);
      }

      // 唯一连接两部作品的双身份卡被用户锁定，跳过后不能用它替主卡补全身份。
      await add('g', 4, null);
      await repo.upsertWork(
        (await repo.findWorkById('g'))!.copyWith(isManualLocked: true),
      );
      await add('h', 4, 5, locked: true);
      await add('i', null, 5);
      final protected =
          await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
            repository: repo,
            sourceId: 'local',
            focusWorkIds: {'g'},
          );
      expect(protected.absorbedIds, isEmpty);
      for (final id in ['g', 'h', 'i']) {
        expect((await repo.findVariantById('$id-local'))?.workId, id);
      }
    });

    test('多压制组同集归并 + 外挂字幕 + NCOP特典 + CD/CUE保留 + 歧义Top5 + 人工锁定与目录写回', () async {
      // 1. 构造真实 BDRip 目录树：
      //    作品 A：葬送的芙莉莲 (双压制组 01 话 + 外挂 .ass + NCOP + CD/.cue)
      //    作品 B：Ambiguous Anime (故意返回两个极其接近的候选，触发 needsReview)
      await touchFile(
        'Frieren (2023)/[VCB-Studio] Frieren S01E01 [Ma10p_1080p][x265_flac].mkv',
      );
      await touchFile(
        'Frieren (2023)/[VCB-Studio] Frieren S01E01 [Ma10p_1080p][x265_flac].sc.ass',
      );
      await touchFile('Frieren (2023)/[ANK-Raws] Frieren S01E01 [1080p].mkv');
      await touchFile('Frieren (2023)/Extras/[VCB-Studio] Frieren [NCOP].mkv');
      await touchFile('Frieren (2023)/CD/OST.cue', 'TITLE "Frieren OST"');
      await touchFile('Ambiguous Show/Ambiguous Show - 01.mkv');

      const source = MediaSource(
        id: 'local-src-1',
        kind: MediaSourceKind.local,
        label: '本地测试盘',
        location: '',
      );
      final actualSource = MediaSource(
        id: source.id,
        kind: source.kind,
        label: source.label,
        location: tempRoot.path,
      );
      await repo.upsertMediaSource(actualSource);

      final mockClient = MockClient((request) async {
        final path = request.url.path;
        final query = request.url.queryParameters['query'] ?? '';
        if (path.endsWith('/search/tv')) {
          if (query.toLowerCase().contains('frieren')) {
            return jsonResponse({
              'results': [
                {
                  'id': 209867,
                  'name': '葬送的芙莉莲',
                  'original_name': '葬送のフリーレン',
                  'first_air_date': '2023-09-29',
                },
              ],
            });
          }
          return jsonResponse({
            'results': [
              {
                'id': 5001,
                'name': 'Ambiguous Show Alpha',
                'first_air_date': '2020-01-01',
              },
              {
                'id': 5002,
                'name': 'Ambiguous Show Beta',
                'first_air_date': '2021-01-01',
              },
            ],
          });
        }
        if (path.endsWith('/search/movie')) {
          return jsonResponse({'results': <Map<String, Object?>>[]});
        }
        if (path.endsWith('/tv/209867')) {
          return jsonResponse({
            'id': 209867,
            'name': '葬送的芙莉莲',
            'original_name': '葬送のフリーレン',
            'first_air_date': '2023-09-29',
            'alternative_titles': {
              'results': [
                {'title': 'Frieren'},
              ],
            },
            'seasons': [
              {
                'season_number': 1,
                'name': 'Season 1',
                'episode_count': 1,
                'air_date': '2023-09-29',
              },
            ],
          });
        }
        if (path.endsWith('/tv/209867/season/1')) {
          return jsonResponse({
            'episodes': [
              {'episode_number': 1, 'name': '冒险的终点'},
            ],
          });
        }
        if (path.endsWith('/tv/5001')) {
          return jsonResponse({'id': 5001, 'name': 'Ambiguous Show Alpha'});
        }
        if (path.endsWith('/tv/5002')) {
          return jsonResponse({'id': 5002, 'name': 'Ambiguous Show Beta'});
        }
        if (path.endsWith('/tv/5001/season/1')) {
          return jsonResponse({
            'episodes': [
              {'episode_number': 1, 'name': '手动确认第一话'},
            ],
          });
        }
        return http.Response('{}', 404);
      });

      final orchestrator = ScrapeOrchestrator(
        repository: repo,
        tmdbService: TmdbService(
          httpClient: TmdbHttpClient(
            config: const TmdbNetworkConfig(credential: 'v3_test'),
            scheduler: PriorityHttpScheduler(),
            httpClient: mockClient,
          ),
        ),
        gatewayBuilder: (s) async =>
            TestLocalSourceGateway(rootPath: s.location),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );

      final summary = await orchestrator.scanAndScrapeSource(actualSource);
      final timings = summary.performance!;
      expect(timings.slowest.length, 2);
      expect(timings.requests.keys, contains('tmdb · 详情含图集'));
      expect(timings.requests.keys, contains('tmdb · 分集'));
      expect(timings.persistMicros, greaterThan(0));
      expect(timings.lookups, greaterThan(0));
      expect(summary.totalWorks, 2);
      expect(summary.matchedWorks, 1);

      final works = await repo.getAllWorks();
      final frieren = works.firstWhere((w) => w.tmdbId == 209867);
      expect(frieren.scrapeStatus, ScrapeStatus.matched);

      // 验证多压制组同一集归并到唯一 S01E01，外加 NCOP 特典
      final episodes = await repo.getEpisodesByWork(frieren.id);
      final mainEp1 = episodes
          .where((e) => e.category == EpisodeCategory.main)
          .toList();
      final extras = episodes
          .where((e) => e.category == EpisodeCategory.extra)
          .toList();
      expect(mainEp1, hasLength(1));
      expect(mainEp1.single.title, '冒险的终点');
      expect(extras, hasLength(1));
      expect(extras.single.extraType, ExtraKind.ncop);

      // 验证 2 个不同压制组视频共用同一个 episodeId，外挂字幕挂载正确，CD/CUE 被保留为 cdAlbum
      final variants = await repo.getVariantsByWork(frieren.id);
      final ep1Variants = variants
          .where((v) => v.episodeId == mainEp1.single.id)
          .toList();
      expect(ep1Variants, hasLength(2));
      final vcbVariant = ep1Variants.firstWhere(
        (v) => v.releaseGroup == 'VCB-Studio',
      );
      expect(
        vcbVariant.externalSubtitles,
        contains(
          'Frieren (2023)/[VCB-Studio] Frieren S01E01 [Ma10p_1080p][x265_flac].sc.ass',
        ),
      );
      final cdVariants = variants
          .where((v) => v.assetKind == AssetKind.cdAlbum)
          .toList();
      expect(cdVariants, hasLength(1));

      // 验证歧义作品保存候选且可人工绑定只更新索引并保留原始路径，二次扫描锁定保护
      final ambiguous = works.firstWhere((w) => w.tmdbId != 209867);
      expect(
        ambiguous.scrapeStatus,
        anyOf(ScrapeStatus.needsReview, ScrapeStatus.unmatched),
      );
      final savedCandidates = await repo.getScrapeCandidates(ambiguous.id);
      expect(savedCandidates, isNotEmpty);

      final beforePaths = (await repo.getVariantsByWork(
        ambiguous.id,
      )).map((v) => v.relativePath).toSet();
      final rebound = await orchestrator.rebindWorkToTmdb(
        ambiguous.id,
        5001,
        TmdbMediaType.tv,
      );
      expect(rebound.isManualLocked, isTrue);
      expect(rebound.tmdbId, 5001);
      expect(await repo.getScrapeCandidates(ambiguous.id), isEmpty);
      expect(
        Directory(p.join(tempRoot.path, 'Ambiguous Show')).existsSync(),
        isTrue,
      );
      expect(
        Directory(
          p.join(tempRoot.path, 'Ambiguous Show [tmdbid=5001]'),
        ).existsSync(),
        isFalse,
      );
      expect(
        (await repo.getVariantsByWork(
          ambiguous.id,
        )).map((v) => v.relativePath).toSet(),
        beforePaths,
      );
      for (final path in beforePaths) {
        expect(File(p.join(tempRoot.path, path)).existsSync(), isTrue);
      }
      // 二次扫描时 isManualLocked 必须保护人工纠错结果不被覆盖
      await orchestrator.scanAndScrapeSource(actualSource);
      final lockedWork = await repo.findWorkById(ambiguous.id);
      expect(lockedWork?.tmdbId, 5001);
      expect(lockedWork?.isManualLocked, isTrue);
    });

    test('局部 scanRoots 重扫无变更时仅检查目标目录前缀，绝不将范围外老变体误判失联', () async {
      await touchFile('Frieren (2023)/[VCB-Studio] Frieren S01E01.mkv');
      await touchFile('OtherAnime (2022)/[VCB-Studio] OtherAnime S01E01.mkv');

      final actualSource = MediaSource(
        id: 'local-scoped-1',
        kind: MediaSourceKind.local,
        label: '本地局部测试',
        location: tempRoot.path,
      );
      await repo.upsertMediaSource(actualSource);

      var tmdbHits = 0;
      final mockClient = MockClient((request) async {
        tmdbHits++;
        final path = request.url.path;
        final query = (request.url.queryParameters['query'] ?? '')
            .toLowerCase();
        if (path.endsWith('/search/tv')) {
          if (query.contains('frieren')) {
            return jsonResponse({
              'results': [
                {
                  'id': 209867,
                  'name': '葬送的芙莉莲',
                  'first_air_date': '2023-09-29',
                },
              ],
            });
          }
          return jsonResponse({
            'results': [
              {
                'id': 300001,
                'name': 'OtherAnime',
                'first_air_date': '2022-04-01',
              },
            ],
          });
        }
        if (path.endsWith('/search/movie')) {
          return jsonResponse({'results': <Map<String, Object?>>[]});
        }
        if (path.endsWith('/tv/209867')) {
          return jsonResponse({
            'id': 209867,
            'name': '葬送的芙莉莲',
            'original_name': '葬送のフリーレン',
            'first_air_date': '2023-09-29',
            'alternative_titles': {
              'results': [
                {'title': 'Frieren'},
              ],
            },
            'seasons': [
              {'season_number': 1, 'name': 'Season 1', 'episode_count': 1},
            ],
          });
        }
        if (path.endsWith('/tv/209867/season/1')) {
          return jsonResponse({
            'episodes': [
              {'episode_number': 1, 'name': '第一话'},
            ],
          });
        }
        if (path.endsWith('/tv/300001')) {
          return jsonResponse({
            'id': 300001,
            'name': 'OtherAnime',
            'first_air_date': '2022-04-01',
            'seasons': [
              {'season_number': 1, 'name': 'Season 1', 'episode_count': 1},
            ],
          });
        }
        if (path.endsWith('/tv/300001/season/1')) {
          return jsonResponse({
            'episodes': [
              {'episode_number': 1, 'name': 'EP 1'},
            ],
          });
        }
        return http.Response('{}', 404);
      });

      final countingRepo = _CountingSeriesRepo(repo);
      final orchestrator = ScrapeOrchestrator(
        repository: countingRepo,
        tmdbService: TmdbService(
          httpClient: TmdbHttpClient(
            config: const TmdbNetworkConfig(credential: 'v3_test'),
            scheduler: PriorityHttpScheduler(),
            httpClient: mockClient,
          ),
        ),
        gatewayBuilder: (s) async =>
            TestLocalSourceGateway(rootPath: s.location),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );

      await orchestrator.scanAndScrapeSource(actualSource);
      final initialWorks = await repo.getAllWorks();
      expect(initialWorks.length, 2);
      expect(
        initialWorks.every((w) => w.scrapeStatus == ScrapeStatus.matched),
        isTrue,
      );

      tmdbHits = 0;
      countingRepo.getAllSeriesGroupsCalls = 0;
      await orchestrator.scanAndScrapeSource(
        actualSource,
        scanRootsOverride: const ['Frieren (2023)'],
      );
      expect(tmdbHits, 0, reason: '未变更局部重扫必须零在线请求快跳');
      expect(
        countingRepo.getAllSeriesGroupsCalls,
        0,
        reason: '范围外 WorkB 老变体绝不可触发多余的全库 SeriesAutoLinker.reconcileAll',
      );
      expect((await repo.getAllWorks()).length, 2);
    });
  });
}

class _CountingSeriesRepo implements LibraryRepository {
  _CountingSeriesRepo(this._inner);

  final StorageScrapeRepository _inner;
  int getAllSeriesGroupsCalls = 0;

  @override
  Set<String>? deleteWorkRelations(
    String workId, {
    WorkRemovalTarget? expected,
    required bool ignoreFolderOnRescan,
  }) => _inner.deleteWorkRelations(
    workId,
    expected: expected,
    ignoreFolderOnRescan: ignoreFolderOnRescan,
  );

  @override
  WorkRelationMergePlan applyWorkMerge({
    required String sourceWorkId,
    required String targetWorkId,
    MediaSource? automaticSource,
    required WorkRelationMergePlan Function(WorkMergeSnapshot) plan,
  }) => _inner.applyWorkMerge(
    automaticSource: automaticSource,
    sourceWorkId: sourceWorkId,
    targetWorkId: targetWorkId,
    plan: plan,
  );

  @override
  WorkRelationMergePlan applyWorkSplit({
    required String sourceWorkId,
    required WorkRelationMergePlan Function(
      Work source,
      List<Episode> episodes,
      List<MediaVariant> variants,
    )
    plan,
  }) => _inner.applyWorkSplit(sourceWorkId: sourceWorkId, plan: plan);

  @override
  bool migrateWorkPlaybackHistory({
    required String sourceWorkId,
    required Map<String, Map<String, Episode?>> movedVariantEpisodesByTarget,
    required bool sourceRetired,
  }) => _inner.migrateWorkPlaybackHistory(
    sourceWorkId: sourceWorkId,
    movedVariantEpisodesByTarget: movedVariantEpisodesByTarget,
    sourceRetired: sourceRetired,
  );

  @override
  Future<Set<String>> getUnmappedVideoIds(String sourceId) =>
      _inner.getUnmappedVideoIds(sourceId);

  @override
  Future<List<SeriesGroup>> getAllSeriesGroups() {
    getAllSeriesGroupsCalls++;
    return _inner.getAllSeriesGroups();
  }

  @override
  Future<void> addIgnoredFolder(String sourceId, String relativePath) =>
      _inner.addIgnoredFolder(sourceId, relativePath);

  @override
  Future<void> clearPlaybackHistory({String? workId}) =>
      _inner.clearPlaybackHistory(workId: workId);

  @override
  Future<List<EpisodeWatchResult>> markEpisodesWatched(
    String workId, {
    String? episodeId,
    EpisodeWatchTarget? expected,
  }) => _inner.markEpisodesWatched(
    workId,
    episodeId: episodeId,
    expected: expected,
  );

  @override
  Future<void> clearScrapeCandidates(String workId) =>
      _inner.clearScrapeCandidates(workId);

  @override
  Future<void> deleteMediaSource(String sourceId) =>
      _inner.deleteMediaSource(sourceId);

  @override
  Future<void> deleteMediaVariantsBatch(List<String> variantIds) =>
      _inner.deleteMediaVariantsBatch(variantIds);

  @override
  Future<void> deleteOrphanEpisodes(String workId) =>
      _inner.deleteOrphanEpisodes(workId);

  @override
  Future<void> deletePlaybackRecord(String recordId) =>
      _inner.deletePlaybackRecord(recordId);

  @override
  Future<void> deleteSeriesGroup(String seriesId) =>
      _inner.deleteSeriesGroup(seriesId);

  @override
  Future<void> deleteWork(String workId) => _inner.deleteWork(workId);

  @override
  Future<SeriesGroup?> findSeriesGroupById(String seriesId) =>
      _inner.findSeriesGroupById(seriesId);

  @override
  Future<MediaSource?> findSourceById(String sourceId) =>
      _inner.findSourceById(sourceId);

  @override
  Future<Work?> findWorkById(String workId) => _inner.findWorkById(workId);

  @override
  Future<List<Episode>> getAllEpisodes() => _inner.getAllEpisodes();

  @override
  Future<List<MediaVariant>> getAllVariants() => _inner.getAllVariants();

  @override
  Future<List<Work>> getAllWorks() => _inner.getAllWorks();

  @override
  Future<List<Episode>> getEpisodesByWork(String workId) =>
      _inner.getEpisodesByWork(workId);

  @override
  Future<List<Episode>> getEpisodesByWorkIds(List<String> workIds) =>
      _inner.getEpisodesByWorkIds(workIds);

  @override
  Future<List<Episode>> getEpisodesByIds(List<String> ids) =>
      _inner.getEpisodesByIds(ids);

  @override
  Future<List<String>> getIgnoredFolders(String sourceId) =>
      _inner.getIgnoredFolders(sourceId);

  @override
  Future<PlaybackRecord?> getLatestPlaybackForWork(String workId) =>
      _inner.getLatestPlaybackForWork(workId);

  @override
  Future<List<MediaSource>> getMediaSources() => _inner.getMediaSources();

  @override
  Future<List<PlaybackRecord>> getPlaybackHistory({int limit = 100}) =>
      _inner.getPlaybackHistory(limit: limit);

  @override
  Future<List<PlaybackRecord>> getPlaybacksByWork(String workId) =>
      _inner.getPlaybacksByWork(workId);

  @override
  Future<Map<String, PlaybackRecord>> getSharedVideoPlaybacks(
    Map<String, String> episodeOwners,
  ) => _inner.getSharedVideoPlaybacks(episodeOwners);

  @override
  Future<List<ScrapeCandidateSummary>> getScrapeCandidates(String workId) =>
      _inner.getScrapeCandidates(workId);

  @override
  Future<MediaVariant?> findVariantById(String id) =>
      _inner.findVariantById(id);

  @override
  Future<List<MediaVariant>> getVariantsByIds(List<String> ids) =>
      _inner.getVariantsByIds(ids);

  @override
  Future<Set<String>> mergeCandidateIds(Set<String>? focus) =>
      _inner.mergeCandidateIds(focus);

  @override
  Future<List<MediaVariant>> getVariantsBySource(String sourceId) =>
      _inner.getVariantsBySource(sourceId);

  @override
  Future<List<String>> getOtherWorkPaths(
    String sourceId,
    String workId, {
    String? containing,
  }) => _inner.getOtherWorkPaths(sourceId, workId, containing: containing);

  @override
  Future<List<MediaVariant>> getVariantsByWork(String workId) =>
      _inner.getVariantsByWork(workId);

  @override
  Future<Map<String, List<SupplementaryVariant>>> getSupplementaryByWorkIds(
    List<String> workIds,
  ) => _inner.getSupplementaryByWorkIds(workIds);

  @override
  Future<List<Work>> getWorksBySeries(String seriesId) =>
      _inner.getWorksBySeries(seriesId);

  @override
  Future<void> pruneStaleSourceEntries({
    required MediaSource source,
    required List<MediaVariant> variantsBeforeScan,
    required Set<String> activeWorkIds,
    required Set<String> activeVariantIds,
    List<String> scopedRoots = const [],
    bool Function()? isCancelled,
  }) => _inner.pruneStaleSourceEntries(
    source: source,
    variantsBeforeScan: variantsBeforeScan,
    isCancelled: isCancelled,
    activeWorkIds: activeWorkIds,
    activeVariantIds: activeVariantIds,
    scopedRoots: scopedRoots,
  );

  @override
  Future<void> recordPlayback(PlaybackRecord record) =>
      _inner.recordPlayback(record);

  @override
  Future<void> removeIgnoredFolder(String sourceId, String relativePath) =>
      _inner.removeIgnoredFolder(sourceId, relativePath);

  @override
  Future<void> applyManualEdit(
    String workId,
    Future<void> Function(ManualLibraryEdit edit) prepare,
  ) => _inner.applyManualEdit(workId, prepare);

  @override
  Future<T> runInTransaction<T>(Future<T> Function() action) =>
      _inner.runInTransaction(action);

  @override
  Future<void> saveScrapeCandidates(
    String workId,
    List<ScrapeCandidateSummary> candidates,
  ) => _inner.saveScrapeCandidates(workId, candidates);

  @override
  Future<void> upsertEpisode(Episode episode) => _inner.upsertEpisode(episode);

  @override
  Future<void> upsertEpisodesBatch(List<Episode> episodes) =>
      _inner.upsertEpisodesBatch(episodes);

  @override
  Future<void> upsertMediaSource(MediaSource source) =>
      _inner.upsertMediaSource(source);

  @override
  Future<void> upsertMediaVariant(MediaVariant variant) =>
      _inner.upsertMediaVariant(variant);

  @override
  Future<void> upsertMediaVariantsBatch(List<MediaVariant> variants) =>
      _inner.upsertMediaVariantsBatch(variants);

  @override
  Future<void> upsertSeriesGroup(SeriesGroup group) =>
      _inner.upsertSeriesGroup(group);

  @override
  Future<void> upsertWork(Work work, {Work? expected}) =>
      _inner.upsertWork(work, expected: expected);
}
