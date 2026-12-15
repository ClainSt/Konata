import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

final class _Artwork implements WorkArtworkStoragePort {
  final deleted = <String>[];

  @override
  Future<bool> deleteManagedStill(String workId, String path) async {
    deleted.add(path);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final action in ['仅替换一个引用', '相同路径含相对段', '两个引用均替换']) {
    test('本地抽帧被多集引用时按需回收 · $action', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const work = Work(
        id: 'a',
        title: '剧集',
        tmdbId: 123,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        scrapeStatus: ScrapeStatus.matched,
        posterLocked: true,
        backdropLocked: true,
        logoLocked: true,
      );
      const still = 'thumbs/video_still_01.png';
      final retained = action == '相同路径含相对段'
          ? 'thumbs/temp/../video_still_01.png'
          : still;
      await repo.upsertWork(work);
      await repo.upsertEpisode(
        const Episode(
          id: 'ep',
          workId: 'a',
          seasonNumber: 1,
          episodeNumber: 1,
          stillPath: still,
        ),
      );
      await repo.upsertEpisode(
        Episode(
          id: 'ep2',
          workId: 'a',
          seasonNumber: 1,
          episodeNumber: 2,
          stillPath: retained,
        ),
      );
      final http = KonataHttpClient(
        config: const KonataNetworkConfig(
          credential: 'fixture',
          bangumiBackupApiBase: '',
          tmdbBackupApiBase: '',
        ),
        scheduler: PriorityHttpScheduler(maxRetries: 0),
        httpClient: MockClient(
          (req) async => jsonResponse({
            'season_number': 1,
            'episodes': [
              {'episode_number': 1, 'name': '首集', 'still_path': '/first.jpg'},
              if (action == '两个引用均替换')
                {
                  'episode_number': 2,
                  'name': '次集',
                  'still_path': '/second.jpg',
                },
            ],
          }),
        ),
      );
      addTearDown(http.close);
      final photos = _Artwork();
      final pipeline = ScrapePipeline(
        repository: repo,
        tmdbService: TmdbService(httpClient: http),
        photosStorage: photos,
        gatewayBuilder: (source) async => throw StateError('补图不能访问媒体源'),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );
      await pipeline.autoBindOrBackfillWorkTmdb(work.id);
      final episodes = await repo.getEpisodesByWork('a');
      expect(episodes.firstWhere((e) => e.id == 'ep').stillPath, '/first.jpg');
      expect(
        episodes.firstWhere((e) => e.id == 'ep2').stillPath,
        action == '两个引用均替换' ? '/second.jpg' : retained,
      );
      expect(photos.deleted, action == '两个引用均替换' ? [still] : isEmpty);
    });
  }

  for (final action in [
    '正常',
    '修改标题',
    '手选剧照',
    '改集号',
    '移除分集',
    '移除作品',
    '切换绑定',
    '将正片改为特典',
    '改动另一集',
  ]) {
    test('补拉剧照期间$action', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const work = Work(
        id: 'a',
        title: '剧集',
        tmdbId: 123,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        scrapeStatus: ScrapeStatus.matched,
        posterLocked: true,
        backdropLocked: true,
        logoLocked: true,
      );
      const ep = Episode(
        id: 'ep',
        workId: 'a',
        seasonNumber: 1,
        episodeNumber: 1,
        title: '第 1 集',
      );
      await repo.upsertWork(work);
      await repo.upsertEpisode(ep);
      const second = Episode(
        id: 'ep2',
        workId: 'a',
        seasonNumber: 1,
        episodeNumber: 2,
        title: '第 2 集',
      );
      await repo.upsertEpisode(second);
      var requested = false;
      final http = KonataHttpClient(
        config: const KonataNetworkConfig(
          credential: 'fixture',
          bangumiBackupApiBase: '',
          tmdbBackupApiBase: '',
        ),
        scheduler: PriorityHttpScheduler(maxRetries: 0),
        httpClient: MockClient((req) async {
          if (!req.url.path.endsWith('/tv/123/season/1')) {
            throw StateError('意外请求');
          }
          requested = true;
          switch (action) {
            case '修改标题':
              await repo.upsertEpisode(ep.copyWith(title: '手动集名'));
            case '手选剧照':
              await repo.upsertEpisode(
                ep.copyWith(stillPath: 'photos/custom.jpg'),
              );
            case '改集号':
              await repo.upsertEpisode(ep.copyWith(episodeNumber: 9));
            case '移除分集':
              await repo.deleteOrphanEpisodes(work.id);
            case '移除作品':
              await repo.deleteWork(work.id);
            case '切换绑定':
              await repo.upsertWork(work.copyWith(tmdbId: 567, title: '新条目'));
            case '将正片改为特典':
              await repo.upsertEpisode(
                ep.copyWith(category: EpisodeCategory.extra),
              );
            case '改动另一集':
              await repo.upsertEpisode(
                second.copyWith(title: '另一集的手动标题', overview: '用户简介'),
              );
          }
          return jsonResponse({
            'season_number': 1,
            'episodes': [
              {
                'episode_number': 1,
                'name': '官方集名',
                'overview': '官方简介',
                'still_path': '/first.jpg',
              },
              {
                'episode_number': 2,
                'name': '第二集',
                'overview': '第二集简介',
                'still_path': '/second.jpg',
              },
            ],
          });
        }),
      );
      addTearDown(http.close);
      final pipeline = ScrapePipeline(
        repository: repo,
        tmdbService: TmdbService(httpClient: http),
        gatewayBuilder: (source) async => throw StateError('补图不能访问媒体源'),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );
      Object? error;
      try {
        await pipeline.autoBindOrBackfillWorkTmdb(work.id);
      } catch (e) {
        error = e;
      }
      expect(requested, isTrue);
      final result = await repo.getEpisodesByWork(work.id);
      if (action == '移除作品' || action == '移除分集') {
        expect(result, isEmpty);
        if (action == '移除作品') expect(await repo.findWorkById(work.id), isNull);
        expect(error, anyOf(isNull, isA<ScrapeWorkConflict>()));
        return;
      }
      final first = result.firstWhere((v) => v.id == ep.id);
      final last = result.firstWhere((v) => v.id == second.id);
      if (action == '切换绑定') {
        expect((await repo.findWorkById(work.id))?.tmdbId, 567);
        expect(first.stillPath, isNull);
        expect(last.stillPath, isNull);
        expect(error, anyOf(isNull, isA<ScrapeWorkConflict>()));
        return;
      }
      expect(error, isNull);
      if (action == '改集号' || action == '将正片改为特典') {
        if (action == '改集号') expect(first.episodeNumber, 9);
        if (action == '将正片改为特典') expect(first.category, EpisodeCategory.extra);
        expect(first.stillPath, isNull);
      } else {
        expect(first.title, action == '修改标题' ? '手动集名' : '官方集名');
        expect(
          first.stillPath,
          action == '手选剧照' ? 'photos/custom.jpg' : '/first.jpg',
        );
      }
      expect(last.stillPath, '/second.jpg');
      if (action == '改动另一集') {
        expect(last.title, '另一集的手动标题');
        expect(last.overview, '用户简介');
      }
    });
  }
}
