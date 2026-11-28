import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final whole in [true, false]) {
    for (final historyFailure in [false, true]) {
      test('详情并入原子迁移与独立历史失败：全量=$whole，历史故障=$historyFailure', () async {
        final harness = await DetailTestHarness.create();
        final repo = harness.repository;
        final db = harness.databases;
        await repo.upsertMediaSource(
          MediaSource(
            id: 'fixture_source',
            kind: MediaSourceKind.local,
            label: '隔离来源',
            location: harness.tempRoot.path,
          ),
        );
        await repo.upsertWork(const Work(id: 'fixture_from', title: '源作品'));
        await repo.upsertWork(
          const Work(id: 'fixture_to', title: '目标作品', matchedSeason: 1),
        );
        final count = whole ? 2 : 3;
        for (var i = 1; i <= count; i++) {
          await repo.upsertEpisode(
            Episode(
              id: 'fixture_ep_$i',
              workId: 'fixture_from',
              seasonNumber: 1,
              episodeNumber: i,
              title: '第$i话',
            ),
          );
          final f = File('${harness.tempRoot.path}/$i.mkv')
            ..writeAsBytesSync([i, 2, 3]);
          await repo.upsertMediaVariant(
            MediaVariant(
              id: 'fixture_var_$i',
              workId: 'fixture_from',
              episodeId: 'fixture_ep_$i',
              sourceId: 'fixture_source',
              relativePath: '$i.mkv',
              fileName: '$i.mkv',
              fileSize: f.lengthSync(),
            ),
          );
        }
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'fixture_playback',
            workId: 'fixture_from',
            episodeId: 'fixture_ep_1',
            variantId: 'fixture_var_1',
            seasonNumber: 1,
            episodeNumber: 1,
            episodeTitle: '第1话',
            sourceType: MediaSourceKind.local,
            playedAt: DateTime.utc(2025),
            positionSeconds: 67,
            durationSeconds: 1441,
          ),
        );
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'fixture_playback_2',
            workId: 'fixture_from',
            episodeId: 'fixture_ep_2',
            variantId: 'fixture_var_2',
            seasonNumber: 1,
            episodeNumber: 2,
            episodeTitle: '第2话',
            sourceType: MediaSourceKind.local,
            playedAt: DateTime.utc(2025, 2),
            positionSeconds: 120,
            durationSeconds: 1441,
          ),
        );
        await repo.saveScrapeCandidates('fixture_from', const [
          ScrapeCandidateSummary(
            workId: 'fixture_from',
            tmdbId: 100,
            mediaType: TmdbMediaType.tv,
            title: '源作品',
            score: .95,
            rank: 1,
            reasons: ['title_exact'],
          ),
        ]);
        final controller = harness.createController(
          const WorkId.trusted('fixture_from'),
        );
        final events = <LibraryWorkChangedEvent>[];
        final sub = harness.domainEventBus.on<LibraryWorkChangedEvent>().listen(
          events.add,
        );
        addTearDown(sub.cancel);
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
        Future<WorkMergeOutcome> merge() => whole
            ? controller.mergeWorkIntoExisting(targetWorkId: 'fixture_to')
            : controller.moveVariantsToExistingWork(
                variantIds: ['fixture_var_1', 'fixture_var_2'],
                targetWorkId: 'fixture_to',
                targetCategory: EpisodeCategory.main,
              );
        final before = snapshot();
        db.library.engine.execute("""
        CREATE TRIGGER reject_detail_merge BEFORE UPDATE ON media_variants
        WHEN NEW.id = 'fixture_var_2' AND NEW.work_id = 'fixture_to'
        BEGIN SELECT RAISE(ABORT, '注入详情归属写入失败'); END;
      """);
        await expectLater(
          merge(),
          throwsA(
            predicate((error) => error.toString().contains('注入详情归属写入失败')),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(snapshot(), before);
        expect(events, isEmpty);
        db.library.engine.execute('DROP TRIGGER reject_detail_merge');
        if (whole) {
          db.library.engine.execute("""
          CREATE TRIGGER reject_detail_tombstone BEFORE UPDATE ON works
          WHEN NEW.id = 'fixture_from' AND NEW.deleted_at_ms IS NOT NULL
          BEGIN SELECT RAISE(ABORT, '注入详情源墓碑失败'); END;
        """);
          await expectLater(
            merge(),
            throwsA(
              predicate((error) => error.toString().contains('注入详情源墓碑失败')),
            ),
          );
          await Future<void>.delayed(Duration.zero);
          expect(snapshot(), before);
          expect(events, isEmpty);
          db.library.engine.execute('DROP TRIGGER reject_detail_tombstone');
        }
        List<Map<String, Object?>> userSnapshot() => [
          for (final row in db.userState.engine.select(
            'SELECT * FROM playback_records ORDER BY id',
          ))
            Map<String, Object?>.from(row),
        ];
        final userBefore = userSnapshot();
        if (historyFailure) {
          db.userState.engine.execute("""
          CREATE TRIGGER reject_history_transfer BEFORE INSERT ON playback_records
          WHEN NEW.work_id = 'fixture_to' AND NEW.variant_id = 'fixture_var_1'
          BEGIN SELECT RAISE(ABORT, '注入独立历史迁移失败'); END;
        """);
        }
        final result = await merge();
        expect(result.followUpComplete, !historyFailure);
        expect(
          result.followUpFailures.map((step) => step.name),
          historyFailure ? ['playbackHistory'] : isEmpty,
        );
        expect(result.movedVariantCount, 2);
        expect(result.sourceWorkDeleted, whole);
        expect(await repo.getVariantsByWork('fixture_to'), hasLength(2));
        expect(
          await repo.getVariantsByWork('fixture_from'),
          hasLength(whole ? 0 : 1),
        );
        final targetHistory = await repo.getPlaybacksByWork('fixture_to');
        if (historyFailure) {
          expect(targetHistory, isEmpty);
          expect(userSnapshot(), userBefore);
          db.userState.engine.execute('DROP TRIGGER reject_history_transfer');
        } else {
          expect(targetHistory, hasLength(2));
          final migrated = targetHistory.singleWhere(
            (r) => r.variantId == 'fixture_var_1',
          );
          expect(migrated.positionSeconds, 67);
          expect(migrated.durationSeconds, 1441);
          expect(migrated.id, 'fixture_to::${migrated.episodeId}');
          expect(await repo.getPlaybacksByWork('fixture_from'), isEmpty);
          expect(
            db.userState.engine.select(
              "SELECT * FROM playback_records WHERE work_id = 'fixture_from' AND deleted_at_ms IS NOT NULL",
            ),
            hasLength(2),
          );
        }
        if (whole) {
          expect(await repo.getScrapeCandidates('fixture_from'), isEmpty);
        }
        final sourceRow = db.library.works.findById(
          const WorkId.trusted('fixture_from'),
          includeDeleted: true,
        );
        expect(sourceRow, isNotNull);
        expect(sourceRow!.deletedAtMs, whole ? isNotNull : isNull);
        await Future<void>.delayed(Duration.zero);
        expect(
          events.map((event) => event.workId.value),
          containsAll(['fixture_from', 'fixture_to']),
        );
        for (var i = 1; i <= count; i++) {
          expect(File('${harness.tempRoot.path}/$i.mkv').readAsBytesSync(), [
            i,
            2,
            3,
          ]);
        }
      });
    }
  }
}
