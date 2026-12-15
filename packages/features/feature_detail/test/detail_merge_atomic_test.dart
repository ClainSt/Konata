import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final duplicate in [false, true]) {
    test(duplicate ? '局部合并拒绝重复选择且原归属不变' : '跨季同集号合并不能把两季放入同一分集', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      await repo.upsertMediaSource(
        MediaSource(
          id: 's',
          kind: MediaSourceKind.local,
          label: '测试盘',
          location: h.tempRoot.path,
        ),
      );
      await repo.upsertWork(const Work(id: 'from', title: '源作品'));
      await repo.upsertWork(
        const Work(id: 'to', title: '目标作品', matchedSeason: 1),
      );
      for (final season in [1, 2]) {
        await repo.upsertEpisode(
          Episode(
            id: 'a$season',
            workId: 'from',
            seasonNumber: season,
            episodeNumber: 1,
          ),
        );
        await repo.upsertMediaVariant(
          MediaVariant(
            id: 'v$season',
            workId: 'from',
            episodeId: 'a$season',
            sourceId: 's',
            relativePath: '$season.mkv',
            fileName: '$season.mkv',
            fileSize: 10,
          ),
        );
      }
      final ctrl = h.createController(const WorkId.trusted('from'));
      if (duplicate) {
        await expectLater(
          ctrl.moveVariantsToExistingWork(
            variantIds: ['v1', 'v1'],
            targetWorkId: 'to',
            targetCategory: EpisodeCategory.main,
          ),
          throwsStateError,
        );
        expect(await repo.getVariantsByWork('from'), hasLength(2));
        expect(await repo.getVariantsByWork('to'), isEmpty);
      } else {
        final result = await ctrl.mergeWorkIntoExisting(targetWorkId: 'to');
        expect(result.followUpComplete, isTrue);
        final eps = await repo.getEpisodesByWork('to');
        expect(
          eps.map((e) => (e.seasonNumber, e.episodeNumber)),
          unorderedEquals([(1, 1), (2, 1)]),
        );
      }
    });
  }
  for (final mode in [
    '优先预留合并集',
    '目标季零',
    '同一合并集',
    '两个电影版本',
    '旧编号已被改用',
    '特典已占位',
  ]) {
    test('作品合并按现有映射和区间确定最终分集 $mode', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      await repo.upsertMediaSource(
        MediaSource(
          id: 's',
          kind: MediaSourceKind.local,
          label: '测试盘',
          location: h.tempRoot.path,
        ),
      );
      await repo.upsertWork(const Work(id: 'from', title: '源作品'));
      final season = mode == '目标季零' ? 0 : 1;
      final movie = mode == '两个电影版本';
      final reserve = mode == '优先预留合并集';
      final same = mode == '同一合并集';
      final oldId = mode == '旧编号已被改用';
      final extra = mode == '特典已占位';
      final destId = oldId
          ? ScrapeWorkPersister.deterministicId('to::main:1:1:')
          : 'b';
      await repo.upsertWork(
        Work(
          id: 'to',
          title: '目标作品',
          matchedSeason: movie ? null : season,
          tmdbMediaType: movie ? TmdbMediaType.movie : TmdbMediaType.tv,
        ),
      );
      Future<void> insert(Episode ep, String vid) async {
        await repo.upsertEpisode(ep);
        await repo.upsertMediaVariant(
          MediaVariant(
            id: vid,
            workId: ep.workId,
            episodeId: ep.id,
            sourceId: 's',
            relativePath: '$vid.mkv',
            fileName: '$vid.mkv',
            fileSize: 10,
          ),
        );
      }

      await insert(
        Episode(
          id: 'a',
          workId: 'from',
          seasonNumber: extra ? 0 : 1,
          episodeNumber: movie || reserve ? null : 1,
          episodeNumberEnd: same ? 3 : null,
          category: extra ? EpisodeCategory.extra : EpisodeCategory.main,
          extraType: extra ? ExtraKind.sp : null,
        ),
        'v1',
      );
      if (reserve) {
        await insert(
          const Episode(
            id: 'a2',
            workId: 'from',
            seasonNumber: 1,
            episodeNumber: 2,
            episodeNumberEnd: 4,
          ),
          'v2',
        );
      }
      await insert(
        Episode(
          id: destId,
          workId: 'to',
          seasonNumber: extra ? 0 : season,
          episodeNumber: movie
              ? null
              : oldId
              ? 7
              : 1,
          episodeNumberEnd: same ? 3 : null,
          category: extra ? EpisodeCategory.extra : EpisodeCategory.main,
          title: '保留标题',
        ),
        'v3',
      );
      final ctrl = h.createController(const WorkId.trusted('from'));
      final result = await ctrl.mergeWorkIntoExisting(targetWorkId: 'to');
      expect(result.followUpComplete, isTrue);
      final eps = await repo.getEpisodesByWork('to');
      final target = eps.singleWhere((e) => e.id == destId);
      expect(target.title, '保留标题');
      final vids = {
        for (final v in await repo.getVariantsByWork('to')) v.id: v.episodeId,
      };
      expect(vids['v3'], destId);
      expect(
        eps,
        hasLength(
          reserve
              ? 3
              : oldId || extra
              ? 2
              : 1,
        ),
      );
      final incoming = eps.singleWhere((e) => e.id == vids['v1']);
      if (reserve) {
        expect(incoming.episodeNumber, 5);
        final range = eps.singleWhere((e) => e.id == vids['v2']);
        expect((range.episodeNumber, range.episodeNumberEnd), (2, 4));
      } else if (oldId || extra) {
        expect(incoming.episodeNumber, extra ? 2 : 1);
        expect(target.episodeNumber, extra ? 1 : 7);
      } else {
        expect(incoming.id, destId);
        expect(incoming.seasonNumber, season);
        expect(incoming.episodeNumberEnd, same ? 3 : null);
      }
    });
  }
  for (final mode in ['合并集', '特典多版本', '跨集顺延', '正片多版本', '特典转正片']) {
    test('手动合并保留逻辑分集与各自断点 $mode', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      await repo.upsertMediaSource(
        MediaSource(
          id: 's',
          kind: MediaSourceKind.local,
          label: '测试盘',
          location: h.tempRoot.path,
        ),
      );
      await repo.upsertWork(const Work(id: 'from', title: '源作品'));
      await repo.upsertWork(
        const Work(id: 'to', title: '目标作品', matchedSeason: 1),
      );
      final extra = mode == '特典多版本';
      final convert = mode == '特典转正片';
      final feature = mode == '正片多版本';
      final range = mode == '跨集顺延';
      final oldExtra = extra || convert;
      await repo.upsertEpisode(
        Episode(
          id: 'a',
          workId: 'from',
          category: oldExtra ? EpisodeCategory.extra : EpisodeCategory.main,
          extraType: oldExtra ? ExtraKind.sp : null,
          seasonNumber: oldExtra ? 0 : 1,
          episodeNumber: feature || range ? null : 1,
          episodeNumberEnd: mode == '合并集' ? 2 : null,
        ),
      );
      await repo.upsertEpisode(
        Episode(
          id: 'b',
          workId: 'to',
          category: extra ? EpisodeCategory.extra : EpisodeCategory.main,
          extraType: extra ? ExtraKind.sp : null,
          seasonNumber: extra ? 0 : 1,
          episodeNumber: 1,
          episodeNumberEnd: range ? 4 : null,
        ),
      );
      for (final (id, w, ep) in [
        ('v1', 'from', 'a'),
        ('v2', 'from', 'a'),
        ('v3', 'to', 'b'),
      ]) {
        await repo.upsertMediaVariant(
          MediaVariant(
            id: id,
            workId: w,
            episodeId: ep,
            sourceId: 's',
            relativePath: '$w/$id.mkv',
            fileName: '$id.mkv',
            fileSize: 10,
          ),
        );
      }
      for (final (vid, w, ep, played) in [
        ('v1', 'from', 'a', 67),
        ('v3', 'to', 'b', 125),
      ]) {
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'r_$vid',
            workId: w,
            episodeId: ep,
            variantId: vid,
            seasonNumber: oldExtra && w == 'from' || extra ? 0 : 1,
            episodeNumber: 1,
            episodeTitle: ep,
            sourceType: MediaSourceKind.local,
            playedAt: DateTime.utc(2024, 1, w == 'from' ? 2 : 3),
            positionSeconds: played,
            durationSeconds: 999,
          ),
        );
      }
      final ctrl = h.createController(const WorkId.trusted('from'));
      final result = await ctrl.mergeWorkIntoExisting(
        targetWorkId: 'to',
        forceCategory: convert ? EpisodeCategory.main : null,
      );
      expect(result.followUpComplete, isTrue);
      final eps = await repo.getEpisodesByWork('to');
      expect(eps, hasLength(2));
      final moved = eps.firstWhere((e) => e.id != 'b');
      if (mode == '合并集') {
        expect((moved.episodeNumber, moved.episodeNumberEnd), (1, 2));
      } else {
        expect(moved.episodeNumber, range ? 5 : 2);
      }
      final variants = await repo.getVariantsByWork('to');
      expect(
        variants.where((v) => v.id != 'v3').map((v) => v.episodeId).toSet(),
        {moved.id},
      );
      expect(variants.firstWhere((v) => v.id == 'v3').episodeId, 'b');
      final records = await repo.getPlaybacksByWork('to');
      expect(
        {
          for (final record in records)
            record.episodeId: record.positionSeconds,
        },
        {'b': 125, moved.id: 67},
      );
    });
  }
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
