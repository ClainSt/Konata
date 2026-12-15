import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  for (final limited in [false, true]) {
    for (final change in [
      '正常',
      '作品新建',
      '切换媒体源',
      '移除文件',
      '锁定映射',
      '移动归属',
      '写分集失败',
      '写文件失败',
    ]) {
      test('批量匹配等待详情时$change，限流 $limited，不写入不完整的作品', () async {
        final db = openTestScrapeDatabase();
        final repo = db.repository;
        final dir = await Directory.systemTemp.createTemp('batch_test_');
        addTearDown(() => dir.delete(recursive: true));
        final source = MediaSource(
          id: 'src',
          kind: MediaSourceKind.local,
          label: '隔离盘',
          location: dir.path,
        );
        await repo.upsertMediaSource(source);
        const folder = '原作品 {tmdbmovie-73}';
        const path = '$folder/原作品.mkv';
        final file = File('${dir.path}/$path');
        await file.parent.create(recursive: true);
        await file.writeAsString('1');
        final initial = Work(
          id: ScrapeWorkPersister.deterministicId('src::$folder'),
          title: '待复核原名',
          posterPath: '/pending.jpg',
          year: 2001,
          folderTmdbHint: 73,
          scrapeStatus: ScrapeStatus.needsReview,
        );
        final variant = MediaVariant(
          id: 'v1',
          workId: initial.id,
          sourceId: 'src',
          relativePath: path,
          fileName: '原作品.mkv',
          fileSize: 1,
        );
        if (change != '作品新建') {
          await repo.upsertWork(initial);
          await repo.upsertMediaVariant(variant);
          await repo.saveScrapeCandidates(initial.id, [
            ScrapeCandidateSummary(
              workId: initial.id,
              tmdbId: 73,
              mediaType: TmdbMediaType.movie,
              title: '保留候选',
              score: 80,
              rank: 1,
            ),
          ]);
        }
        var reached = false;
        final client = KonataHttpClient(
          config: const KonataNetworkConfig(
            credential: 'fixture',
            bangumiBackupApiBase: '',
            tmdbBackupApiBase: '',
          ),
          scheduler: PriorityHttpScheduler(maxRetries: 0),
          httpClient: MockClient((req) async {
            if (!req.url.path.endsWith('/movie/73')) {
              return http.Response('', 404);
            }
            if (!reached) {
              reached = true;
              switch (change) {
                case '作品新建':
                  await repo.upsertWork(
                    initial.copyWith(title: '新建手动条目', metadataLocked: true),
                  );
                case '切换媒体源':
                  await repo.upsertMediaSource(
                    MediaSource(
                      id: 'src',
                      kind: MediaSourceKind.local,
                      label: '变化',
                      location: '${dir.path}/新的',
                    ),
                  );
                case '移除文件':
                  db.bundle.library.engine.execute(
                    "DELETE FROM media_variants WHERE id='v1'",
                  );
                case '锁定映射':
                  await repo.upsertMediaVariant(
                    variant.copyWith(mappingLocked: true),
                  );
                case '移动归属':
                  await repo.upsertWork(
                    const Work(id: 'other', title: '另一部', isManualLocked: true),
                  );
                  await repo.upsertMediaVariant(
                    const MediaVariant(
                      id: 'v1',
                      workId: 'other',
                      sourceId: 'src',
                      relativePath: path,
                      fileName: '原作品.mkv',
                      fileSize: 1,
                      workLocked: true,
                    ),
                  );
                case '写分集失败':
                  db.bundle.library.engine.execute(
                    "CREATE TEMP TRIGGER reject_ep BEFORE INSERT ON episodes BEGIN SELECT RAISE(ABORT,'写分集失败'); END;",
                  );
                case '写文件失败':
                  db.bundle.library.engine.execute(
                    "CREATE TEMP TRIGGER reject_v BEFORE INSERT ON media_variants BEGIN SELECT RAISE(ABORT,'写文件失败'); END;",
                  );
              }
            }
            if (limited) return http.Response('', 429);
            return jsonResponse({
              'id': 73,
              'title': '新标题',
              'poster_path': '/73.jpg',
            });
          }),
        );
        addTearDown(client.close);
        final pipeline = ScrapePipeline(
          repository: repo,
          tmdbService: TmdbService(httpClient: client),
          gatewayBuilder: (src) async =>
              TestLocalSourceGateway(rootPath: src.location),
          computeWorker: const ScrapeComputeWorker(useIsolate: false),
        );
        final persisted = <String>[];
        Object? error;
        ScrapeProgress? result;
        try {
          result = await pipeline.scanAndScrapeSource(
            source,
            onWorkPersisted: (id, status, title) => persisted.add(id),
          );
        } catch (e) {
          error = e;
        }
        expect(reached, isTrue, reason: '$error');
        final current = await repo.findWorkById(initial.id);
        final active = await repo.getVariantsByWork(initial.id);
        final episodes = await repo.getEpisodesByWork(initial.id);
        if (change == '正常') {
          expect(error, isNull);
          expect(result?.phase, ScrapePhase.completed);
          if (limited) {
            expect(current?.tmdbId, isNull);
            expect(current?.scrapeStatus, ScrapeStatus.needsReview);
            expect(current?.title, '待复核原名');
            expect(current?.year, 2001);
            expect(current?.reviewReason, contains('频繁'));
            expect(current?.posterPath, '/pending.jpg');
            expect(
              (await repo.getScrapeCandidates(initial.id)).single.title,
              '保留候选',
            );
          } else {
            expect(current?.tmdbId, 73);
            expect(await repo.getScrapeCandidates(initial.id), isEmpty);
          }
          expect(persisted, contains(initial.id));
          expect(active.single.episodeId, episodes.single.id);
        } else {
          expect(current?.title, change == '作品新建' ? '新建手动条目' : '待复核原名');
          expect(current?.tmdbId, isNull);
          expect(persisted, isEmpty);
          expect(episodes, isEmpty);
          if (change != '作品新建') {
            expect(await repo.getScrapeCandidates(initial.id), hasLength(1));
          }
          if (['移动归属', '作品新建', '移除文件'].contains(change)) {
            expect(active, isEmpty);
          } else {
            expect(active.single.mappingLocked, change == '锁定映射');
            expect(active.single.episodeId, isNull);
          }
          if (change == '移动归属') {
            expect(
              (await repo.getVariantsByWork('other')).single.workLocked,
              isTrue,
            );
          }
          if (change.startsWith('写')) {
            expect(error.toString(), contains(change));
          }
        }
      });
    }
  }
}
