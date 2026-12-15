import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

final class _Photos implements WorkArtworkStoragePort {
  final renamed = <String>[];
  @override
  Future<void> renameWorkFolderIfNeeded(String workId, String newTitle) async {
    renamed.add(workId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final scan in [false, true]) {
    for (final action in [
      '正常',
      '目标较新',
      '目标较旧',
      '编号冲突',
      '改绑',
      '改集号',
      '写第二部失败',
      '写播放记录失败',
      '替换媒体源',
      '移除作品',
      '晚到的第二部',
      '手动锁定第二个文件',
      if (!scan) ...['已有归属锁', '已有映射锁', '已有范围锁'],
      if (scan) '取消扫描',
      if (scan) '写入时取消',
    ]) {
      test('${scan ? '扫描' : '交互'}拆分两部独立特别篇时$action，文件和候选保持一致', () async {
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
          tmdbId: 123,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 0,
          bangumiId: 456,
          scrapeStatus: scan ? ScrapeStatus.needsReview : ScrapeStatus.matched,
        );
        await repo.upsertWork(work);
        for (final n in [1, 2]) {
          await repo.upsertEpisode(
            Episode(
              id: 'ep$n',
              workId: work.id,
              seasonNumber: 0,
              episodeNumber: n,
              title: '旧标题$n',
            ),
          );
          final name = 'Accel World [EX0$n].mkv';
          final file = File('${temp.path}/Accel World EX/$name');
          await file.parent.create(recursive: true);
          await file.writeAsString('1');
          await repo.upsertMediaVariant(
            MediaVariant(
              id: 'ex$n',
              workId: work.id,
              episodeId: 'ep$n',
              sourceId: src.id,
              relativePath: 'Accel World EX/$name',
              fileName: name,
              fileSize: 800000000,
              workLocked: n == 2 && action == '已有归属锁',
              mappingLocked: n == 2 && action == '已有映射锁',
              scopeLocked: n == 2 && action == '已有范围锁',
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
        for (final n in [1, 2]) {
          await repo.recordPlayback(
            PlaybackRecord(
              id: 'work::ep$n',
              workId: 'work',
              episodeId: 'ep$n',
              variantId: 'ex$n',
              seasonNumber: 0,
              episodeNumber: n,
              episodeTitle: '旧标题$n',
              sourceType: MediaSourceKind.local,
              playedAt: DateTime.fromMillisecondsSinceEpoch(5000 + n),
              positionSeconds: 300 + n,
              durationSeconds: 1000,
              isCompleted: n == 2,
            ),
          );
        }
        final sibling = ScrapeWorkPersister.deterministicId(
          'src::s0split::457::Accel World EX/Accel World [EX02].mkv',
        );
        final secondId = ScrapeWorkPersister.deterministicId(
          '$sibling::main:0:2::',
        );
        if (action.startsWith('目标') || action == '编号冲突') {
          final collision = action == '编号冲突';
          await repo.recordPlayback(
            PlaybackRecord(
              id: collision ? '$sibling::$secondId' : '目标存档',
              workId: collision ? 'other' : sibling,
              episodeId: collision ? 'other-ep' : secondId,
              variantId: collision ? 'other-v' : 'ex2',
              seasonNumber: 0,
              episodeNumber: 2,
              episodeTitle: '先前记录',
              sourceType: MediaSourceKind.local,
              playedAt: DateTime.fromMillisecondsSinceEpoch(
                action == '目标较旧' ? 1000 : 8000,
              ),
              positionSeconds: 433,
              durationSeconds: 1000,
            ),
          );
        }
        var performed = false;
        var regularSeasonRequests = 0;
        var primaryRequests = 0;
        var cancelled = false;
        var requestsToSecond = 0;
        final persisted = <String>[];
        final photos = _Photos();
        final seen = <String>{};
        var partial = false;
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
            if (path.endsWith('/season/1')) regularSeasonRequests++;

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
                  {'season_number': 0, 'episode_count': 2, 'name': '特别篇'},
                  {'season_number': 1, 'episode_count': 24, 'name': '第一季'},
                ],
              });
            }
            if (path.endsWith('/season/0')) {
              return jsonResponse({
                'season_number': 0,
                'episodes': [
                  for (final n in [1, 2])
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
              primaryRequests++;
              return jsonResponse(subject(1));
            }
            if (path.endsWith('/subjects/457')) {
              return jsonResponse(subject(2));
            }
            if (path.contains('/search/subjects')) {
              return jsonResponse({
                'data': [subject(1), subject(2)],
                'total': 2,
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
              seen.add(id);
              final n = int.parse(id) - 455;
              final current = await repo.findWorkById('work');
              partial |=
                  current?.title != work.title ||
                  (await repo.getAllWorks()).length != 1;
              if (id == '457' &&
                  ++requestsToSecond >= (scan && action == '取消扫描' ? 2 : 1) &&
                  !performed) {
                performed = true;
                switch (action) {
                  case '取消扫描':
                    cancelled = true;
                  case '手动锁定第二个文件':
                    final original = await repo.findVariantById('ex2');
                    await repo.upsertMediaVariant(
                      original!.copyWith(mappingLocked: true),
                    );
                  case '改绑':
                    await repo.upsertWork(
                      work.copyWith(
                        title: '手动另绑',
                        metadataLocked: true,
                        bangumiId: 777,
                      ),
                    );
                  case '改集号':
                    await repo.upsertEpisode(
                      const Episode(
                        id: 'ep2',
                        workId: 'work',
                        seasonNumber: 0,
                        episodeNumber: 9,
                        title: '手动改集',
                      ),
                    );
                  case '移除作品':
                    await repo.deleteWork(work.id);
                  case '替换媒体源':
                    await repo.upsertMediaSource(
                      src.copyWith(location: 'D:/replacement'),
                    );
                  case '写播放记录失败':
                    db.bundle.userState.engine.execute(
                      "CREATE TEMP TRIGGER reject_progress BEFORE INSERT ON playback_records WHEN NEW.work_id != 'work' BEGIN SELECT RAISE(ABORT,'写播放记录失败'); END;",
                    );
                  case '写第二部失败':
                    db.bundle.library.engine.execute(
                      "CREATE TEMP TRIGGER reject_second BEFORE INSERT ON episodes WHEN NEW.work_id != 'work' BEGIN SELECT RAISE(ABORT,'写第二部失败'); END;",
                    );
                  case '晚到的第二部':
                    await repo.upsertWork(
                      Work(
                        id: sibling,
                        title: '其他项目',
                        bangumiId: 898,
                        isManualLocked: true,
                      ),
                    );
                }
              }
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
          photosStorage: photos,
          tmdbService: TmdbService(httpClient: client),
          bangumiService: BangumiService(httpClient: client),
          mappingIndex: BangumiTmdbIndex.fromBytes(
            BangumiTmdbIndex.encode([
              for (final n in [1, 2])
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
        Object? error;
        try {
          if (scan) {
            final result = await pipeline.scanAndScrapeSource(
              src,
              onWorkPersisted: (id, status, title) => persisted.add(id),
              isCancelled: () {
                if (action == '写入时取消' && !cancelled) {
                  cancelled = db.bundle.library.engine
                      .select(
                        "SELECT id FROM works WHERE id='work' AND title != 'Accel World EX'",
                      )
                      .isNotEmpty;
                }
                return cancelled;
              },
            );
            if (action.contains('取消')) {
              expect(result.phase, ScrapePhase.cancelled);
            }
          } else {
            await pipeline.rebindWorkToTmdb(
              work.id,
              123,
              TmdbMediaType.tv,
              matchedSeasonOverride: 0,
            );
          }
        } catch (e) {
          error = e;
        }
        final latest = await repo.findWorkById(work.id);
        final works = await repo.getAllWorks();
        final files = await repo.getAllVariants();
        final eps = await repo.getEpisodesByWork(work.id);
        if (action.startsWith('已有')) {
          expect(error.toString(), contains('文件已锁定'));
          final locked = (await repo.findVariantById('ex2'))!;
          expect(locked.workLocked, action == '已有归属锁');
          expect(locked.mappingLocked, action == '已有映射锁');
          expect(locked.scopeLocked, action == '已有范围锁');
        } else {
          expect(seen, containsAll(['456', '457']), reason: '$error');
          if (action != '写入时取消') expect(performed, isTrue);
        }
        if (action == '正常' || action.startsWith('目标') || action == '编号冲突') {
          expect(error, isNull);
          expect(regularSeasonRequests, 0);
          expect(primaryRequests, 1);
          expect(photos.renamed, unorderedEquals([work.id, sibling]));
          if (scan) expect(persisted, [work.id]);
          expect(works.map((w) => w.bangumiId), unorderedEquals([456, 457]));
          expect(files, hasLength(2));
          for (final entry in works) {
            final variant = (await repo.getVariantsByWork(entry.id)).single;
            final episode = (await repo.getEpisodesByWork(entry.id)).single;
            final number = entry.bangumiId! - 455;
            expect(variant.episodeId, episode.id);
            expect(variant.id, 'ex$number');
            final history = await repo.getPlaybacksByWork(entry.id);
            expect(history, hasLength(1));
            expect(history.single.episodeId, episode.id);
            expect(history.single.workId, entry.id);
            expect(history.single.variantId, variant.id);
            final targetIsNewer = action == '目标较新' && number == 2;
            expect(
              history.single.positionSeconds,
              targetIsNewer ? 433 : 300 + number,
            );
            expect(history.single.isCompleted, number == 2 && !targetIsNewer);
            if (number == 2) {
              expect(episode.id, secondId);
              if (action.startsWith('目标')) expect(history.single.id, '目标存档');
            }
            expect(episode.title, '独立篇$number');
            expect(episode.seasonNumber, 0);
            expect(episode.episodeNumber, number);
            expect(entry.posterPath, 'https://image.invalid/$number.jpg');
          }
          expect(await repo.getScrapeCandidates(work.id), isEmpty);
          expect(partial, isFalse);
          if (action == '编号冲突') {
            final other = (await repo.getPlaybacksByWork('other')).single;
            expect(other.episodeId, 'other-ep');
            expect(other.positionSeconds, 433);
          }
          return;
        }
        expect(
          (await repo.getPlaybacksByWork(work.id)).map((r) => r.episodeId),
          action == '移除作品' ? isEmpty : unorderedEquals(['ep1', 'ep2']),
        );
        expect(persisted, isEmpty);
        expect(photos.renamed, isEmpty);
        if (action == '手动锁定第二个文件') {
          expect((await repo.findVariantById('ex2'))?.mappingLocked, isTrue);
        }
        if (action == '移除作品') {
          expect(works, isEmpty);
          expect(files, isEmpty);
        } else {
          if (action == '晚到的第二部') {
            expect(works, hasLength(2));
            expect((await repo.findWorkById(sibling))?.title, '其他项目');
          } else {
            expect(works, hasLength(1));
          }
          expect(latest?.title, action == '改绑' ? '手动另绑' : 'Accel World EX');
          expect(
            files.map((v) => v.episodeId),
            unorderedEquals(['ep1', 'ep2']),
          );
          expect(
            eps.map((e) => e.episodeNumber),
            unorderedEquals([1, action == '改集号' ? 9 : 2]),
          );
          expect(await repo.getScrapeCandidates(work.id), hasLength(1));
        }
        if (action == '写第二部失败' || action == '写播放记录失败') {
          expect(error.toString(), contains(action));
        } else if (scan) {
          expect(error, isNull);
          if (action.contains('取消')) expect(cancelled, isTrue);
        } else {
          expect(error, isA<ScrapeWorkConflict>());
        }
      });
    }
  }
}
