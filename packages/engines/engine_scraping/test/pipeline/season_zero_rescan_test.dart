import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  for (final action in [
    '仅大小变化',
    '改过标题',
    '锁定第一部',
    '仅字幕变化',
    '删除字幕',
    '没有变化',
    '隐藏第 2 部',
    '新文件限流',
    '新文件无候选',
    '新文件候选不全',
    '锁定后加新文件',
    '新文件直接匹配',
    '新文件恢复联网',
    '新文件人工处理',
    '新文件写失败',
  ]) {
    test('重新扫描已拆分的特别篇时$action，保留先前归属', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      final temp = await Directory.systemTemp.createTemp('split_');
      addTearDown(() => temp.delete(recursive: true));
      final src = MediaSource(
        id: 'src',
        kind: MediaSourceKind.local,
        label: '内存',
        location: temp.path,
      );
      await repo.upsertMediaSource(src);
      final work = Work(
        id: 'work',
        title: 'Accel World EX',
        isManualLocked: action.startsWith('锁定'),
        tmdbId: 123,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 0,
        bangumiId: 456,
        scrapeStatus: ScrapeStatus.matched,
      );
      await repo.upsertWork(work);
      final sibling = ScrapeWorkPersister.deterministicId(
        'src::s0split::457::Accel World EX/Accel World [EX02].mkv',
      );
      final other = Work(
        id: sibling,
        title: action == '改过标题' ? '第二部自定标题' : 'Accel World EX2',
        metadataLocked: action == '改过标题',
        tmdbId: 123,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 0,
        bangumiId: 457,
        scrapeStatus: ScrapeStatus.matched,
      );
      await repo.upsertWork(other);
      if (action.contains('新文件')) {
        final added = File(
          '${temp.path}/Accel World EX/Accel World [EX03].mkv',
        );
        await added.parent.create(recursive: true);
        await added.writeAsString('1');
      }
      if (action == '仅字幕变化') {
        final sub = File('${temp.path}/Accel World EX/Accel World [EX02].ass');
        await sub.parent.create(recursive: true);
        await sub.writeAsString('test');
      }
      for (final n in [1, 2]) {
        await repo.upsertEpisode(
          Episode(
            id: 'ep$n',
            workId: n == 1 ? work.id : sibling,
            seasonNumber: 0,
            episodeNumber: n,
            title: '旧标题$n',
          ),
        );
        final name = 'Accel World [EX0$n].mkv';
        final file = File('${temp.path}/Accel World EX/$name');
        await file.parent.create(recursive: true);
        if (action != '隐藏第 2 部' || n != 2) await file.writeAsString('1');
        await repo.upsertMediaVariant(
          MediaVariant(
            id: 'ex$n',
            workId: n == 1 ? work.id : sibling,
            episodeId: 'ep$n',
            sourceId: src.id,
            relativePath: 'Accel World EX/$name',
            fileName: name,
            externalSubtitles: action == '删除字幕' && n == 2
                ? const ['Accel World EX/Accel World [EX02].ass']
                : const [],
            fileSize: ['没有变化', '仅字幕变化', '删除字幕'].contains(action)
                ? 1
                : 800000000,
          ),
        );
      }
      await repo.saveScrapeCandidates(work.id, const [
        ScrapeCandidateSummary(
          workId: 'work',
          tmdbId: 321,
          mediaType: TmdbMediaType.tv,
          title: '待复核',
          score: 81,
          rank: 1,
        ),
      ]);

      var online = action == '新文件直接匹配';
      var requests = 0;
      Map<String, Object> subject(int n) => {
        'id': 455 + n,
        'name': 'Accel World EX$n',
        'name_cn': '加速世界 EX$n',
        'platform': 'OVA',
        'date': '2012-0$n-01',
        'eps': 1,
        'total_episodes': 1,
        'summary': '独立篇$n',
        'type': 2,
        'images': {'large': 'https://image.invalid/$n.jpg'},
      };
      final client = KonataHttpClient(
        config: const KonataNetworkConfig(
          credential: 'fixture',
          bangumiBackupApiBase: '',
          tmdbBackupApiBase: '',
        ),
        scheduler: PriorityHttpScheduler(maxRetries: 0),
        httpClient: MockClient((req) async {
          final path = req.url.path;
          requests++;
          if (action == '新文件限流') return jsonResponse({'error': 'slow'}, 429);
          if (!online && action != '新文件候选不全') return jsonResponse({}, 404);
          if (action == '新文件候选不全' && path.contains('458')) {
            return jsonResponse({}, 404);
          }
          if (path.endsWith('/search/tv') || path.endsWith('/search/multi')) {
            return jsonResponse({
              'results': [
                {
                  'id': 123,
                  'name': 'Accel World',
                  'original_name': 'Accel World',
                  'media_type': 'tv',
                  'first_air_date': '2012-01-01',
                },
              ],
            });
          }
          if (path.endsWith('/tv/123')) {
            return jsonResponse({
              'id': 123,
              'name': 'Accel World',
              'seasons': [
                {'season_number': 0, 'episode_count': 3, 'name': '特别篇'},
                {'season_number': 1, 'episode_count': 24, 'name': '第一季'},
              ],
            });
          }
          if (path.endsWith('/season/0')) {
            return jsonResponse({
              'season_number': 0,
              'episodes': [
                for (final n in [1, 2, 3])
                  {
                    'episode_number': n,
                    'season_number': 0,
                    'id': 90 + n,
                    'name': '独立篇$n',
                    'air_date': '2012-0$n-01',
                  },
              ],
            });
          }
          if (path.endsWith('/subjects/456')) {
            return jsonResponse(subject(1));
          }
          if (path.endsWith('/subjects/457')) {
            return jsonResponse(subject(2));
          }
          if (path.endsWith('/subjects/458')) {
            return jsonResponse(subject(3));
          }
          if (path.contains('/search/subjects')) {
            return jsonResponse({
              'data': [subject(1), subject(2), if (online) subject(3)],
              'total': online ? 3 : 2,
            });
          }
          if (path.endsWith('/subjects/456/subjects')) {
            return jsonResponse([
              {
                'id': 457,
                'type': 2,
                'relation': '续集',
                'name': 'Accel World EX2',
              },
            ]);
          }
          if (path.endsWith('/episodes')) {
            final id = req.url.queryParameters['subject_id']!;

            final n = int.parse(id) - 455;
            return jsonResponse({
              'total': 1,
              'data': [
                {
                  'id': 880 + n,
                  'type': 0,
                  'ep': 1,
                  'sort': 1,
                  'name_cn': '独立篇$n',
                  'airdate': '2012-0$n-01',
                },
              ],
            });
          }
          if (path.endsWith('/subjects')) {
            return jsonResponse([]);
          }
          return jsonResponse({'data': <Object>[], 'results': <Object>[]});
        }),
      );
      addTearDown(client.close);
      final pipeline = ScrapePipeline(
        repository: repo,
        tmdbService: TmdbService(httpClient: client),
        bangumiService: BangumiService(httpClient: client),
        mappingIndex: BangumiTmdbIndex.fromBytes(
          BangumiTmdbIndex.encode([
            for (final n in [1, 2, 3])
              BangumiTmdbRecord(
                bangumiId: 455 + n,
                tmdbId: 123,
                type: TmdbMediaType.tv,
                season: 0,
              ),
          ], snapshotDateYyyymmdd: 20261123),
        ),
        gatewayBuilder: (source) async =>
            TestLocalSourceGateway(rootPath: source.location),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );
      final hasNew = action.contains('新文件');
      if (action == '新文件写失败') {
        db.bundle.library.engine.execute(
          "CREATE TEMP TRIGGER reject_review BEFORE INSERT ON episodes BEGIN SELECT RAISE(ABORT,'分集写入失败'); END;",
        );
        await expectLater(
          pipeline.scanAndScrapeSource(src),
          throwsA(predicate<Object>((e) => e.toString().contains('分集写入失败'))),
        );
      } else {
        final result = await pipeline.scanAndScrapeSource(src);
        expect(result.phase, ScrapePhase.completed);
        if (!hasNew && action != '隐藏第 2 部') expect(requests, 0);
        if (hasNew && !online) {
          final first = (await repo.getAllWorks()).singleWhere(
            (w) => w.scrapeStatus == ScrapeStatus.needsReview,
          );
          final added = (await repo.getVariantsByWork(first.id)).single;
          expect(added.fileName, contains('EX03'));
          expect(result.reviewWorks, 1);
          if (action == '新文件恢复联网') {
            await repo.recordPlayback(
              PlaybackRecord(
                id: 'pending-history',
                workId: first.id,
                episodeId: added.episodeId!,
                variantId: added.id,
                seasonNumber: 0,
                episodeNumber: 3,
                episodeTitle: '备用标题',
                sourceType: MediaSourceKind.local,
                playedAt: DateTime.fromMillisecondsSinceEpoch(5555),
                positionSeconds: 782,
                durationSeconds: 1320,
              ),
            );
            online = true;
          }
          if (action == '新文件人工处理') {
            await repo.upsertWork(
              first.copyWith(
                title: '人工绑定',
                isManualLocked: true,
                metadataLocked: true,
              ),
            );
            online = true;
          }
          await pipeline.scanAndScrapeSource(src);
          if (action == '新文件人工处理') {
            expect((await repo.findWorkById(first.id))?.title, '人工绑定');
            expect((await repo.findVariantById(added.id))?.workId, first.id);
          } else if (!online) {
            expect(
              (await repo.getAllWorks())
                  .singleWhere(
                    (w) => w.scrapeStatus == ScrapeStatus.needsReview,
                  )
                  .id,
              first.id,
            );
          } else {
            expect(await repo.findWorkById(first.id), isNull);
          }
        }
      }
      final works = await repo.getAllWorks();
      final files = await repo.getAllVariants();
      final eps = await repo.getAllEpisodes();
      if (online && action != '新文件人工处理') {
        final third = works.singleWhere((w) => w.bangumiId == 458);
        final last = (await repo.getVariantsByWork(third.id)).single;
        expect(last.fileName, contains('EX03'));
        if (action == '新文件恢复联网') {
          final progress = (await repo.getPlaybacksByWork(third.id)).single;
          expect(progress.variantId, last.id);
          expect(progress.episodeId, last.episodeId);
          expect(progress.positionSeconds, 782);
        }
      }
      final expectedCount = action == '隐藏第 2 部'
          ? 1
          : hasNew && action != '新文件写失败'
          ? 3
          : 2;
      expect(works, hasLength(expectedCount));
      expect(files, hasLength(expectedCount));
      expect(eps, hasLength(expectedCount));
      for (final n in [1, if (action != '隐藏第 2 部') 2]) {
        final expected = n == 1 ? work : other;
        final current = await repo.findWorkById(expected.id);
        final file = await repo.findVariantById('ex$n');
        expect(current?.bangumiId, expected.bangumiId);
        expect(file?.workId, expected.id);
        expect(file?.fileSize, action == '新文件写失败' ? 800000000 : 1);
        if (action == '隐藏第 2 部') continue;
        expect(file?.episodeId, 'ep$n');
        expect(current?.title, expected.title);
        expect(
          (await repo.getEpisodesByWork(expected.id)).single.title,
          '旧标题$n',
        );
        expect(
          file?.externalSubtitles,
          action == '仅字幕变化' && n == 2
              ? ['Accel World EX/Accel World [EX02].ass']
              : isEmpty,
        );
      }
    });
  }
}
