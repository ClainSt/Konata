import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  for (final action in ['改绑', '重抓', '重置映射', '番组刷新']) {
    for (final samePath in [true, false]) {
      for (final mode in [
        '正序',
        '倒序',
        if (!samePath) ...['第二源写入失败', '交换集号', '进度写入失败'],
      ]) {
        final reverse = mode == '倒序';
        final fail = mode.endsWith('写入失败');
        final swap = mode == '交换集号' || mode == '进度写入失败';
        int original(int i) => swap ? 3 - i : i;
        test('$action保留多源物理身份，重名=$samePath，$mode', () async {
          final db = openTestScrapeDatabase();
          final repo = db.repository;
          final bgmOnly = action == '番组刷新';
          for (final name in ['a', 'b']) {
            await repo.upsertMediaSource(
              MediaSource(
                id: name,
                kind: MediaSourceKind.local,
                label: name,
                location: 'D:/模拟/$name',
              ),
            );
          }
          final work = Work(
            id: 'work',
            title: '测试番剧',
            tmdbId: bgmOnly ? null : 123,
            tmdbMediaType: bgmOnly ? null : TmdbMediaType.tv,
            matchedSeason: bgmOnly ? null : 1,
            bangumiId: bgmOnly ? 456 : null,
            scrapeStatus: ScrapeStatus.matched,
          );
          await repo.upsertWork(work);
          await repo.upsertWork(
            const Work(
              id: 'other',
              title: '独立条目',
              scrapeStatus: ScrapeStatus.matched,
            ),
          );
          for (final i in [1, 2]) {
            await repo.upsertEpisode(
              Episode(
                id: 'ep$i',
                workId: 'work',
                seasonNumber: 1,
                episodeNumber: i,
                title: '原第$i话',
              ),
            );
          }
          final expected = <MediaVariant>[];
          for (final i in (reverse ? [2, 1] : [1, 2])) {
            final name = i == 1 ? 'a' : 'b';
            final pathIndex = samePath ? 1 : i;
            final file = '测试番剧 - 0$pathIndex.mkv';
            final main = MediaVariant(
              id: '$name-file',
              sourceId: name,
              workId: 'work',
              episodeId: 'ep${original(pathIndex)}',
              relativePath: '测试番剧/$file',
              fileName: file,
              fileSize: 1000 + i,
              remoteFileId: '$name-cloud',
              externalSubtitles: ['测试番剧/$name.ass'],
              videoCodec: 'HEVC',
              resolution: '3840x2160',
              audioCodec: 'FLAC',
              bitDepth: '10bit',
              releaseGroup: '发行组-$name',
              mappingLocked: action == '重置映射',
            );
            expected.add(main);
            await repo.upsertMediaVariant(main);
            if (!samePath) {
              final other = MediaVariant(
                id: '$name-other',
                sourceId: i == 1 ? 'b' : 'a',
                workId: 'other',
                relativePath: '测试番剧/$file',
                fileName: file,
                fileSize: 9000 + i,
                remoteFileId: '$name-other-cloud',
              );
              expected.add(other);
              await repo.upsertMediaVariant(other);
            }
          }
          for (final i in [1, if (!samePath) 2]) {
            await repo.recordPlayback(
              PlaybackRecord(
                id: 'rec$i',
                workId: 'work',
                episodeId: 'ep${original(i)}',
                variantId: i == 1 ? 'a-file' : 'b-file',
                seasonNumber: 1,
                episodeNumber: original(i),
                episodeTitle: '原第${original(i)}话',
                sourceType: MediaSourceKind.local,
                playedAt: DateTime.fromMillisecondsSinceEpoch(1000 + i),
                positionSeconds: 400 + i,
                durationSeconds: 900,
                isCompleted: i == 2,
              ),
            );
          }
          final second = (await repo.getVariantsByWork('work')).last;
          if (mode == '进度写入失败') {
            db.bundle.userState.engine.execute(
              "CREATE TEMP TRIGGER reject_history BEFORE INSERT ON playback_records BEGIN SELECT RAISE(ABORT,'进度写入失败'); END;",
            );
          } else if (fail) {
            db.bundle.library.engine.execute(
              "CREATE TEMP TRIGGER reject_multi BEFORE UPDATE ON media_variants WHEN OLD.id='${second.id}' BEGIN SELECT RAISE(ABORT,'第二源写入失败'); END;",
            );
          }
          var seasonCalls = 0;
          final client = KonataHttpClient(
            config: KonataNetworkConfig(
              credential: bgmOnly ? '' : 'fixture',
              bangumiBackupApiBase: '',
              tmdbBackupApiBase: '',
            ),
            scheduler: PriorityHttpScheduler(maxRetries: 0),
            httpClient: MockClient((req) async {
              final path = req.url.path;
              if (path.endsWith('/tv/123')) {
                return jsonResponse({
                  'id': 123,
                  'name': '测试番剧',
                  'vote_count': 35,
                  'seasons': [
                    {'season_number': 1, 'episode_count': 2, 'name': '第一季'},
                  ],
                });
              }
              if (path.endsWith('/season/1') || path.endsWith('/episodes')) {
                seasonCalls++;
              }
              if (path.endsWith('/season/1')) {
                return jsonResponse({
                  'season_number': 1,
                  'episodes': [
                    for (final i in [1, 2])
                      {
                        'id': 100 + i,
                        'season_number': 1,
                        'episode_number': i,
                        'name': '正式第$i话',
                      },
                  ],
                });
              }
              if (path.endsWith('/subjects/456')) {
                return jsonResponse({
                  'id': 456,
                  'name': '测试番剧',
                  'name_cn': '测试番剧',
                  'type': 2,
                  'rating': {'score': 8.0},
                });
              }
              if (path.endsWith('/episodes')) {
                return jsonResponse({
                  'total': 2,
                  'data': [
                    for (final i in [1, 2])
                      {
                        'id': 880 + i,
                        'ep': i,
                        'sort': i,
                        'type': 0,
                        'name_cn': '正式第$i话',
                      },
                  ],
                });
              }
              return jsonResponse({'data': <Object>[], 'results': <Object>[]});
            }),
          );
          addTearDown(client.close);
          final pipeline = ScrapePipeline(
            repository: repo,
            tmdbService: TmdbService(httpClient: client),
            bangumiService: bgmOnly ? BangumiService(httpClient: client) : null,
            gatewayBuilder: (source) async => throw StateError('不应读取媒体'),
            computeWorker: const ScrapeComputeWorker(useIsolate: false),
          );
          Object? error;
          try {
            switch (action) {
              case '改绑':
                await pipeline.rebindWorkToTmdb('work', 123, TmdbMediaType.tv);
              case '重置映射':
                await pipeline.resetWorkFieldsToAuto('work', {
                  WorkResetField.mappings,
                });
              default:
                await pipeline.autoBindOrBackfillWorkTmdb(
                  'work',
                  interactive: true,
                );
            }
          } catch (e) {
            error = e;
          }
          if (fail) {
            expect(error.toString(), contains(mode));
            expect(
              (await repo.findWorkById('work'))!.hasSameScrapeState(work),
              isTrue,
            );
          } else {
            expect(error, isNull);
          }
          expect(seasonCalls, 1);
          final history = await repo.getPlaybacksByWork('work');
          expect(history, hasLength(samePath ? 1 : 2));
          expect(await repo.getPlaybacksByWork('other'), isEmpty);
          for (final record in history) {
            final i = record.variantId == 'a-file' ? 1 : 2;
            expect(
              record.episodeId,
              (await repo.findVariantById(record.variantId))?.episodeId,
            );
            expect(record.positionSeconds, 400 + i);
            expect(record.episodeNumber, fail ? original(i) : i);
            expect(record.isCompleted, i == 2);
          }
          final actual = [
            ...await repo.getVariantsByWork('work'),
            ...await repo.getVariantsByWork('other'),
          ];
          List<String> summary(List<MediaVariant> values) =>
              (values
                  .map(
                    (v) => [
                      v.id,
                      v.workId,
                      v.sourceId,
                      v.relativePath,
                      v.fileSize,
                      v.remoteFileId,
                      v.externalSubtitles.join(','),
                      v.videoCodec,
                      v.resolution,
                      v.audioCodec,
                      v.bitDepth,
                      v.releaseGroup,
                    ].join(' / '),
                  )
                  .toList()
                ..sort());
          expect(summary(actual), summary(expected));
          final episodes = {
            for (final ep in await repo.getEpisodesByWork('work')) ep.id: ep,
          };
          for (final v in actual.where((v) => v.workId == 'work')) {
            expect(v.mappingLocked, fail && action == '重置映射');
            final number = samePath || v.sourceId == 'a' ? 1 : 2;
            final index = fail ? original(number) : number;
            expect(episodes[v.episodeId]?.episodeNumber, index);
            expect(
              episodes[v.episodeId]?.title,
              fail ? '原第$index话' : '正式第$index话',
            );
          }
        });
      }
    }
  }
}
