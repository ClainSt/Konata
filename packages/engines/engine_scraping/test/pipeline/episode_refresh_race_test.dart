import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

enum _Refresh {
  rebind('重新匹配'),
  refresh('Bangumi 刷新'),
  review('Bangumi 待复核');

  const _Refresh(this.title);
  final String title;
}

void main() {
  for (final mode in _Refresh.values) {
    final rebind = mode == _Refresh.rebind;
    final rematch = mode == _Refresh.review;
    for (final action in ['正常', '改绑', '改集号', '改文件归属', '移除作品', '切换源', '写分集失败', '写文件失败']) {
      test('${mode.title} 等待分集时$action，绑定和剧集应一致', () async {
        final db = openTestScrapeDatabase();
        final repo = db.repository;
        const src = MediaSource(id: 'src', kind: MediaSourceKind.local, label: '模拟媒体库', location: 'D:/fixture');
        await repo.upsertMediaSource(src);
        final original = Work(
          id: 'work',
          title: '旧条目',
          tmdbId: rebind ? 123 : null,
          tmdbMediaType: rebind ? TmdbMediaType.tv : null,
          year: rebind ? null : 2021,
          matchedSeason: 1,
          bangumiId: 456,
          bangumiScore: 8.0,
          scrapeStatus: rematch ? ScrapeStatus.needsReview : ScrapeStatus.matched,
        );
        const ep = Episode(id: 'first', workId: 'work', seasonNumber: 1, episodeNumber: 1, title: '旧标题');
        const variant = MediaVariant(
          id: 'main',
          workId: 'work',
          episodeId: 'first',
          sourceId: 'src',
          relativePath: '旧条目/旧条目 - 01.mkv',
          fileName: '旧条目 - 01.mkv',
          fileSize: 10,
        );
        await repo.upsertWork(original);
        await repo.upsertEpisode(ep);
        await repo.upsertMediaVariant(variant);
        await repo.saveScrapeCandidates('work', const [
          ScrapeCandidateSummary(
            workId: 'work',
            tmdbId: 123,
            mediaType: TmdbMediaType.tv,
            title: '待复核',
            score: 80,
            rank: 1,
          ),
        ]);
        var requested = 0;
        final client = KonataHttpClient(
          config: KonataNetworkConfig(
            credential: rebind ? 'fixture' : '',
            bangumiBackupApiBase: '',
            tmdbBackupApiBase: '',
          ),
          scheduler: PriorityHttpScheduler(maxRetries: 0),
          httpClient: MockClient((req) async {
            final path = req.url.path;
            if (rebind) {
              if (path.endsWith('/tv/123')) {
                return jsonResponse({
                  'id': 123,
                  'name': '已更新标题',
                  'vote_count': 35,
                  'seasons': [
                    {'season_number': 1, 'episode_count': 12, 'name': '第一季'},
                  ],
                });
              }
              if (path.endsWith('/season/1')) {
                return jsonResponse({'season_number': 1, 'episodes': <Object>[]});
              }
              if (path.endsWith('/subjects/456')) {
                return jsonResponse({
                  'id': 456,
                  'name': '旧条目',
                  'name_cn': '已更新标题',
                  'type': 2,
                  'rating': {'score': 8.0},
                });
              }
            } else {
              final subject = {
                'id': 456,
                'name': '旧条目',
                'name_cn': '已更新标题',
                'date': '2021-01-01',
                'type': 2,
                'eps': 1,
                'rating': {'score': 8.2},
                'images': {'large': 'https://image.invalid/bg.jpg'},
              };
              if (path.endsWith('/subjects/456')) return jsonResponse(subject);
              if (path.contains('/search/')) {
                return jsonResponse({
                  'data': [subject],
                  'list': [subject],
                  'total': 1,
                });
              }
            }
            if (path.endsWith('/episodes')) {
              requested++;
              switch (action) {
                case '改绑':
                  await repo.upsertWork(
                    original.copyWith(title: '人工另绑', tmdbId: 789, bangumiId: 999, metadataLocked: true),
                  );
                case '改集号':
                  await repo.upsertEpisode(ep.copyWith(title: '手动纠正', episodeNumber: 9));
                case '改文件归属':
                  await repo.upsertWork(const Work(id: 'other', title: '另一部'));
                  await repo.upsertMediaVariant(
                    const MediaVariant(
                      id: 'main',
                      workId: 'other',
                      sourceId: 'src',
                      relativePath: '旧条目/旧条目 - 01.mkv',
                      fileName: '旧条目 - 01.mkv',
                      fileSize: 10,
                      workLocked: true,
                    ),
                  );
                case '切换源':
                  await repo.upsertMediaSource(src.copyWith(location: 'D:/another'));
                case '移除作品':
                  await repo.deleteWork('work');
                case '写分集失败':
                  db.bundle.library.engine.execute(
                    "CREATE TEMP TRIGGER reject_ep BEFORE INSERT ON episodes BEGIN SELECT RAISE(ABORT,'写分集失败'); END;",
                  );
                case '写文件失败':
                  db.bundle.library.engine.execute(
                    "CREATE TEMP TRIGGER reject_v BEFORE INSERT ON media_variants BEGIN SELECT RAISE(ABORT,'写文件失败'); END;",
                  );
              }
              return jsonResponse({
                'total': 1,
                'data': [
                  {'id': 888, 'ep': 1, 'sort': 1, 'type': 0, 'name_cn': '远端集名'},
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
        Object? error;
        try {
          switch (mode) {
            case _Refresh.rebind:
              await pipeline.rebindWorkToTmdb('work', 123, TmdbMediaType.tv);
            case _Refresh.review:
              await pipeline.rematchReviewWork('work');
            case _Refresh.refresh:
              await pipeline.autoBindOrBackfillWorkTmdb('work', interactive: true);
          }
        } catch (e) {
          error = e;
        }
        expect(requested, 1, reason: '$error');
        final latest = await repo.findWorkById('work');
        final episodes = await repo.getEpisodesByWork('work');
        final active = await repo.getVariantsByWork('work');
        if (action == '正常') {
          expect(error, isNull);
          expect(latest?.title, '已更新标题');
          expect(episodes.single.title, '远端集名');
          expect(active.single.episodeId, episodes.single.id);
          if (rematch || rebind) {
            expect(await repo.getScrapeCandidates('work'), isEmpty);
          }
          return;
        }
        if (action == '移除作品') {
          expect(latest, isNull);
          expect(episodes, isEmpty);
          expect(active, isEmpty);
          expect(error, isA<ScrapeWorkConflict>());
          return;
        }
        expect(latest?.title, action == '改绑' ? '人工另绑' : '旧条目');
        expect(episodes.single.title, action == '改集号' ? '手动纠正' : '旧标题');
        expect(episodes.single.episodeNumber, action == '改集号' ? 9 : 1);
        if (action == '改文件归属') {
          expect(active, isEmpty);
          expect((await repo.getVariantsByWork('other')).single.workLocked, isTrue);
        } else {
          expect(active.single.episodeId, 'first');
        }
        expect(await repo.getScrapeCandidates('work'), hasLength(1));
        if (action == '切换源') {
          expect((await repo.findSourceById('src'))?.location, 'D:/another');
        }
        if (action.startsWith('写')) {
          expect(error.toString(), contains(action));
        } else {
          expect(error, isA<ScrapeWorkConflict>());
        }
      });
    }
  }
}
