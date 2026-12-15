import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';
import '../support/test_helpers.dart';

void main() {
  for (final missing in [false, true]) {
    test('同一详情页再次刷新获取最新番组与分集，首次未命中=$missing', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const work = Work(
        id: 'work',
        title: '相似的条目',
        year: 2021,
        bangumiId: 456,
        overview: '原有简介',
        bangumiScore: 8.0,
        scrapeStatus: ScrapeStatus.matched,
      );
      await repo.upsertWork(work);
      await repo.upsertMediaSource(
        const MediaSource(
          id: 'src',
          kind: MediaSourceKind.local,
          label: '模拟媒体库',
          location: 'D:/fixture',
        ),
      );
      await repo.upsertEpisode(
        const Episode(
          id: 'first',
          workId: 'work',
          seasonNumber: 1,
          episodeNumber: 1,
          title: '旧标题',
        ),
      );
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'main',
          workId: 'work',
          episodeId: 'first',
          sourceId: 'src',
          relativePath: '相似的条目/相似的条目 - 01.mkv',
          fileName: '相似的条目 - 01.mkv',
          fileSize: 10,
        ),
      );
      final requests = <String>[];
      var round = 1;
      final client = KonataHttpClient(
        config: const KonataNetworkConfig(
          credential: '',
          bangumiBackupApiBase: '',
          tmdbBackupApiBase: '',
        ),
        scheduler: PriorityHttpScheduler(maxRetries: 0),
        httpClient: MockClient((req) async {
          final path = req.url.path;
          requests.add(path);
          if (missing && round == 1) return jsonResponse({}, 404);
          final subject = {
            'id': 456,
            'name': '相似的条目',
            'name_cn': '相似的条目',
            'summary': '当前条目的简介$round',
            'date': '2021-01-01',
            'type': 2,
            'eps': 1,
            'rating': {'score': 8.4},
          };
          if (path.endsWith('/subjects/456')) return jsonResponse(subject);
          if (path.contains('/search/')) {
            return jsonResponse({
              'data': [subject],
              'list': [subject],
              'total': 1,
            });
          }
          if (path.endsWith('/episodes')) {
            return jsonResponse({
              'total': 1,
              'data': [
                {
                  'id': 888,
                  'ep': 1,
                  'sort': 1,
                  'type': 0,
                  'name_cn': '远端集名$round',
                },
              ],
            });
          }
          return jsonResponse({'data': <Object>[]});
        }),
      );
      addTearDown(client.close);
      final pipeline = ScrapePipeline(
        repository: repo,
        tmdbService: TmdbService(httpClient: client),
        bangumiService: BangumiService(httpClient: client),
        gatewayBuilder: (source) async => throw StateError('不应读取媒体'),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );

      await pipeline.autoBindOrBackfillWorkTmdb('work', interactive: true);
      round = 2;
      await pipeline.autoBindOrBackfillWorkTmdb('work', interactive: true);
      final latest = (await repo.findWorkById('work'))!;
      final episode = (await repo.getEpisodesByWork('work')).single;
      expect(latest.overview, '当前条目的简介2');
      expect(episode.title, '远端集名2');
      expect(requests.where((p) => p.endsWith('/episodes')), hasLength(2));
      expect(requests.where((p) => p.endsWith('/subjects/456')), hasLength(2));
    });
  }
  for (final configured in [false, true]) {
    for (final detail in [true, false]) {
      for (final interactive in [true, false]) {
        test(
          '绑定番组有更相似的同名搜索结果，详情可用 $detail，手动刷新 $interactive，配置 TMDB $configured',
          () async {
            final repo = openTestScrapeDatabase().repository;
            const original = Work(
              id: 'work',
              title: '相似的条目',
              year: 2021,
              bangumiId: 456,
              overview: '原有简介',
              bangumiScore: 8.0,
              scrapeStatus: ScrapeStatus.matched,
            );
            await repo.upsertWork(original);
            await repo.upsertMediaSource(
              const MediaSource(
                id: 'src',
                kind: MediaSourceKind.local,
                label: '模拟媒体库',
                location: 'D:/fixture',
              ),
            );
            await repo.upsertEpisode(
              const Episode(
                id: 'first',
                workId: 'work',
                seasonNumber: 1,
                episodeNumber: 1,
                title: '旧标题',
              ),
            );
            await repo.upsertMediaVariant(
              const MediaVariant(
                id: 'main',
                workId: 'work',
                episodeId: 'first',
                sourceId: 'src',
                relativePath: '相似的条目/相似的条目 - 01.mkv',
                fileName: '相似的条目 - 01.mkv',
                fileSize: 10,
              ),
            );
            var didSearch = false;
            final client = KonataHttpClient(
              config: KonataNetworkConfig(
                credential: configured ? 'fixture' : '',
                bangumiBackupApiBase: '',
                tmdbBackupApiBase: '',
              ),
              scheduler: PriorityHttpScheduler(maxRetries: 0),
              httpClient: MockClient((req) async {
                final path = req.url.path;
                if (path.startsWith('/3/')) {
                  return jsonResponse({
                    'results': <Object>[],
                    'total_pages': 1,
                    'page': 1,
                    'total_results': 0,
                  });
                }
                final wrong = {
                  'id': 789,
                  'name': '相似的条目',
                  'name_cn': '相似的条目',
                  'summary': '另一个条目的简介',
                  'date': '2021-01-01',
                  'type': 2,
                  'eps': 1,
                  'rating': {'score': 4.0},
                  'images': {'large': 'https://image.invalid/wrong.jpg'},
                };
                if (path.endsWith('/subjects/456')) {
                  return detail
                      ? jsonResponse({
                          'id': 456,
                          'name': 'The actual name',
                          'name_cn': '正确的公开标题',
                          'summary': '当前条目的简介',
                          'date': '2019-01-01',
                          'type': 2,
                          'eps': 12,
                          'rating': {'score': 8.4},
                        })
                      : jsonResponse({}, 404);
                }
                if (path.contains('/search/')) {
                  didSearch = true;
                  return jsonResponse({
                    'data': [wrong],
                    'list': [wrong],
                    'total': 1,
                  });
                }
                if (path.endsWith('/subjects/789')) return jsonResponse(wrong);
                return jsonResponse({'data': <Object>[]});
              }),
            );
            addTearDown(client.close);
            final pipeline = ScrapePipeline(
              repository: repo,
              tmdbService: TmdbService(httpClient: client),
              bangumiService: BangumiService(httpClient: client),
              gatewayBuilder: (source) async => throw StateError('不应读取媒体'),
              computeWorker: const ScrapeComputeWorker(useIsolate: false),
            );
            await pipeline.autoBindOrBackfillWorkTmdb(
              original.id,
              interactive: interactive,
            );
            expect(didSearch, configured);
            final latest = await repo.findWorkById(original.id);
            expect(latest?.bangumiId, 456);
            expect(latest?.overview, detail ? '当前条目的简介' : '原有简介');
            expect(latest?.title, detail ? '正确的公开标题' : '相似的条目');
            expect(latest?.bangumiScore, detail ? 8.4 : 8.0);
            expect(latest?.posterPath, isNull);
          },
        );
      }
    }
  }
}
