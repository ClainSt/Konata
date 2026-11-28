import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final failure in ['归属', '墓碑']) {
    test('详情独立拆包的关系$failure故障不得留下部分提交', () async {
      final harness = await _seed();
      final db = harness.databases;
      final controller = harness.createController(
        const WorkId.trusted('split_from'),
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
      final before = snapshot();
      if (failure == '归属') {
        db.library.engine.execute("""
          CREATE TRIGGER reject_split BEFORE UPDATE ON media_variants
          WHEN NEW.id = 'split_var_2' AND NEW.work_id != 'split_from'
          BEGIN SELECT RAISE(ABORT, '注入拆包归属失败'); END;
        """);
      } else {
        db.library.engine.execute("""
          CREATE TRIGGER reject_split BEFORE UPDATE ON works
          WHEN NEW.id = 'split_from' AND NEW.deleted_at_ms IS NOT NULL
          BEGIN SELECT RAISE(ABORT, '注入拆包墓碑失败'); END;
        """);
      }
      await expectLater(
        controller.splitVariantsToIndependentWork(
          variantIds: ['split_var_1', 'split_var_2'],
          tmdbTarget: (tmdbId: 100, mediaType: TmdbMediaType.tv),
        ),
        throwsA(
          predicate((error) => error.toString().contains('注入拆包$failure失败')),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(snapshot(), before);
      expect(events, isEmpty);
      for (var i = 1; i <= 2; i++) {
        expect(File('${harness.tempRoot.path}/$i.mkv').readAsBytesSync(), [
          i,
          2,
          3,
        ]);
      }
    });
  }

  test('绑定失败后归属已提交，保留仅剩的 CD 与扫图', () async {
    final harness = await _seed();
    final repo = harness.repository;
    for (final kind in [AssetKind.cdAlbum, AssetKind.scanGallery]) {
      await repo.upsertMediaVariant(
        MediaVariant(
          id: kind.name,
          workId: 'split_from',
          sourceId: 'split_source',
          relativePath: kind.name,
          fileName: kind.name,
          fileSize: 3,
          assetKind: kind,
          scopeLocked: true,
        ),
      );
    }
    final controller = harness.createController(
      const WorkId.trusted('split_from'),
    );
    final result = await controller.splitVariantsToIndependentWork(
      variantIds: ['split_var_1', 'split_var_2'],
      tmdbTarget: (tmdbId: 100, mediaType: TmdbMediaType.tv),
    );
    expect(result.followUpFailures, contains(WorkSplitFollowUp.binding));
    expect(result.sourceWorkDeleted, isFalse);
    expect(result.targetWork.scrapeStatus, ScrapeStatus.needsReview);
    expect(await repo.findWorkById('split_from'), isNotNull);
    final remaining = await repo.getVariantsByWork('split_from');
    expect(
      remaining.map((v) => v.assetKind),
      unorderedEquals([AssetKind.cdAlbum, AssetKind.scanGallery]),
    );
    expect(remaining.every((v) => v.scopeLocked), isTrue);
    final variants = await repo.getVariantsByWork(result.targetWork.id);
    expect(
      variants.map((v) => v.id),
      unorderedEquals(['split_var_1', 'split_var_2']),
    );
    expect(variants.every((v) => v.workLocked), isTrue);
    final history = (await repo.getPlaybacksByWork(
      result.targetWork.id,
    )).single;
    expect(history.variantId, 'split_var_1');
    expect(
      history.episodeId,
      variants.singleWhere((v) => v.id == history.variantId).episodeId,
    );
    expect(history.positionSeconds, 67);
    expect(await repo.getPlaybacksByWork('split_from'), isEmpty);
  });

  test('重叠并发与重复拆包拒绝过期归属，不创建额外作品', () async {
    final harness = await _seed();
    final repo = harness.repository;
    final controller = harness.createController(
      const WorkId.trusted('split_from'),
    );
    Future<WorkSplitOutcome> split(List<String> ids) =>
        controller.splitVariantsToIndependentWork(
          variantIds: ids,
          tmdbTarget: (tmdbId: 100, mediaType: TmdbMediaType.tv),
        );
    final first = split(['split_var_1']);
    await expectLater(split(['split_var_1', 'split_var_2']), throwsStateError);
    final result = await first;
    await expectLater(split(['split_var_1']), throwsStateError);
    expect(
      (await repo.getAllWorks()).map((w) => w.id),
      unorderedEquals(['split_from', result.targetWork.id]),
    );
    expect(
      (await repo.getVariantsByWork('split_from')).single.id,
      'split_var_2',
    );
    expect(
      (await repo.getVariantsByWork(result.targetWork.id)).single.id,
      'split_var_1',
    );
  });

  for (final hybrid in [false, true]) {
    for (final failHistory in [false, true]) {
      test('实际绑定后迁移历史（混合：$hybrid，故障：$failHistory）', () async {
        final harness = await _seed();
        final repo = harness.repository;
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'split_history_2',
            workId: 'split_from',
            episodeId: 'split_ep_2',
            variantId: 'split_var_2',
            seasonNumber: 1,
            episodeNumber: 2,
            episodeTitle: '第2话',
            sourceType: MediaSourceKind.local,
            playedAt: DateTime.utc(2025, 1, 2),
            positionSeconds: 123,
            durationSeconds: 1441,
          ),
        );
        final db = harness.databases.userState.engine;
        List<Map<String, Object?>> snapshot() => [
          for (final row in db.select(
            'SELECT * FROM playback_records ORDER BY id',
          ))
            Map<String, Object?>.from(row),
        ];
        final before = snapshot();
        if (failHistory) {
          db.execute("""
            CREATE TRIGGER reject_split_history BEFORE INSERT ON playback_records
            WHEN NEW.work_id != 'split_from' AND NEW.variant_id = 'split_var_2'
            BEGIN SELECT RAISE(ABORT, '注入拆包历史失败'); END;
          """);
        }
        final controller = harness.createController(
          const WorkId.trusted('split_from'),
        );
        const subject = BangumiSubjectCandidate(
          id: 2345,
          name: '目标作品',
          summary: '隔离摘要',
          score: 8,
        );
        final result = await controller.splitVariantsToIndependentWork(
          variantIds: ['split_var_1', 'split_var_2'],
          bangumiOnlySubject: hybrid ? null : subject,
          hybridRequest: hybrid
              ? const HybridMatchRequest(
                  bangumiSubject: subject,
                  tmdbDetail: TmdbWorkDetail(
                    tmdbId: 100,
                    mediaType: TmdbMediaType.tv,
                    title: '目标作品',
                  ),
                  tmdbSeasonNumber: 2,
                  startEpisodeNumber: 7,
                )
              : null,
        );
        expect(
          result.followUpFailures,
          failHistory ? {WorkSplitFollowUp.playbackHistory} : isEmpty,
        );
        expect(result.sourceWorkDeleted, isTrue);
        expect(await repo.findWorkById('split_from'), isNull);
        expect(result.targetWork.scrapeStatus, ScrapeStatus.matched);
        expect(result.targetWork.isManualLocked, isTrue);
        final variants = await repo.getVariantsByWork(result.targetWork.id);
        final episodes = await repo.getEpisodesByWork(result.targetWork.id);
        expect(variants, hasLength(2));
        expect(variants.every((v) => v.workLocked && v.mappingLocked), isTrue);
        expect(
          episodes.map((e) => e.id),
          containsAll(variants.map((v) => v.episodeId)),
        );
        if (failHistory) {
          expect(snapshot(), before);
          expect(await repo.getPlaybacksByWork(result.targetWork.id), isEmpty);
        } else {
          expect(await repo.getPlaybacksByWork('split_from'), isEmpty);
          final history = await repo.getPlaybacksByWork(result.targetWork.id);
          expect(history, hasLength(2));
          for (final record in history) {
            final variant = variants.singleWhere(
              (v) => v.id == record.variantId,
            );
            final episode = episodes.singleWhere(
              (e) => e.id == variant.episodeId,
            );
            expect(record.episodeId, episode.id);
            expect(record.seasonNumber, episode.seasonNumber);
            expect(record.episodeNumber, episode.episodeNumber);
            expect(
              record.positionSeconds,
              variant.id == 'split_var_1' ? 67 : 123,
            );
          }
        }
      });
    }
  }

  test('TMDB 成功绑定按最终分集迁移历史，保留归属锁', () async {
    final harness = await _seed();
    harness.httpClient.setHandler((_, uri) {
      if (uri.path.endsWith('/tv/100')) {
        return KonataHttpResponse.text(
          '{"id":100,"name":"目标作品","first_air_date":"2025-01-01","seasons":[{"season_number":1,"episode_count":2}]}',
          statusCode: 200,
        );
      }
      if (uri.path.endsWith('/tv/100/season/1')) {
        return KonataHttpResponse.text(
          '{"episodes":[{"episode_number":1,"name":"新第一话"},{"episode_number":2,"name":"新第二话"}]}',
          statusCode: 200,
        );
      }
      return KonataHttpResponse.text('{}', statusCode: 404);
    });
    final repo = harness.repository;
    final controller = harness.createController(
      const WorkId.trusted('split_from'),
    );
    final result = await controller.splitVariantsToIndependentWork(
      variantIds: ['split_var_1', 'split_var_2'],
      tmdbTarget: (tmdbId: 100, mediaType: TmdbMediaType.tv),
    );
    expect(result.followUpFailures, isEmpty);
    expect(result.targetWork.tmdbId, 100);
    expect(result.targetWork.scrapeStatus, ScrapeStatus.matched);
    expect(result.targetWork.isManualLocked, isTrue);
    expect(result.sourceWorkDeleted, isTrue);
    final variants = await repo.getVariantsByWork(result.targetWork.id);
    expect(
      variants.map((v) => v.id),
      unorderedEquals(['split_var_1', 'split_var_2']),
    );
    expect(variants.every((v) => v.workLocked), isTrue);
    final history = (await repo.getPlaybacksByWork(
      result.targetWork.id,
    )).single;
    expect(
      history.episodeId,
      variants.singleWhere((v) => v.id == history.variantId).episodeId,
    );
    expect(history.positionSeconds, 67);
    expect(await repo.getPlaybacksByWork('split_from'), isEmpty);
  });

  test('仅剩特典的源作品及分集保留原分类和映射锁', () async {
    final harness = await _seed();
    final repo = harness.repository;
    await repo.upsertEpisode(
      const Episode(
        id: 'extra_ep',
        workId: 'split_from',
        seasonNumber: 0,
        episodeNumber: 1,
        category: EpisodeCategory.extra,
        extraType: ExtraKind.ncop,
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'extra_var',
        workId: 'split_from',
        episodeId: 'extra_ep',
        sourceId: 'split_source',
        relativePath: 'NCOP.mkv',
        fileName: 'NCOP.mkv',
        fileSize: 3,
        mappingLocked: true,
        workLocked: true,
      ),
    );
    final controller = harness.createController(
      const WorkId.trusted('split_from'),
    );
    final result = await controller.splitVariantsToIndependentWork(
      variantIds: ['split_var_1', 'split_var_2'],
      bangumiOnlySubject: const BangumiSubjectCandidate(id: 2345, name: '目标作品'),
    );
    expect(result.followUpFailures, isEmpty);
    expect(result.sourceWorkDeleted, isFalse);
    expect(await repo.findWorkById('split_from'), isNotNull);
    final extra = (await repo.getVariantsByWork('split_from')).single;
    expect(extra.id, 'extra_var');
    expect(extra.mappingLocked && extra.workLocked, isTrue);
    final episode = (await repo.getEpisodesByWork('split_from')).single;
    expect(episode.id, 'extra_ep');
    expect(episode.category, EpisodeCategory.extra);
    expect(episode.extraType, ExtraKind.ncop);
  });

  for (final retired in [false, true]) {
    test('目标主键冲突拒绝事务（墓碑：$retired）', () async {
      final harness = await _seed();
      final repo = harness.repository;
      await repo.upsertWork(const Work(id: 'collision', title: '已有目标'));
      if (retired) {
        repo.deleteWorkRelations('collision', ignoreFolderOnRescan: false);
      }
      final db = harness.databases.library.engine;
      List<Map<String, Object?>> snapshot() => [
        for (final table in ['works', 'episodes', 'media_variants'])
          for (final row in db.select('SELECT * FROM $table ORDER BY id'))
            Map<String, Object?>.from(row),
      ];
      final before = snapshot();
      expect(
        () => repo.applyWorkSplit(
          sourceWorkId: 'split_from',
          plan: (source, episodes, variants) => (
            target: const Work(id: 'collision', title: '新目标'),
            episodes: <Episode>[],
            variants: <MediaVariant>[],
            retiredEpisodeIds: <String>[],
            retireSource: false,
          ),
        ),
        throwsStateError,
      );
      expect(snapshot(), before);
    });
  }
}

Future<DetailTestHarness> _seed() async {
  final harness = await DetailTestHarness.create();
  final repo = harness.repository;
  await repo.upsertMediaSource(
    MediaSource(
      id: 'split_source',
      kind: MediaSourceKind.local,
      label: '隔离来源',
      location: harness.tempRoot.path,
    ),
  );
  await repo.upsertWork(const Work(id: 'split_from', title: '源作品'));
  for (var i = 1; i <= 2; i++) {
    await repo.upsertEpisode(
      Episode(
        id: 'split_ep_$i',
        workId: 'split_from',
        seasonNumber: 1,
        episodeNumber: i,
        title: '第$i话',
      ),
    );
    final file = File('${harness.tempRoot.path}/$i.mkv')
      ..writeAsBytesSync([i, 2, 3]);
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'split_var_$i',
        workId: 'split_from',
        episodeId: 'split_ep_$i',
        sourceId: 'split_source',
        relativePath: '$i.mkv',
        fileName: '$i.mkv',
        fileSize: file.lengthSync(),
      ),
    );
  }
  await repo.recordPlayback(
    PlaybackRecord(
      id: 'split_history',
      workId: 'split_from',
      episodeId: 'split_ep_1',
      variantId: 'split_var_1',
      seasonNumber: 1,
      episodeNumber: 1,
      episodeTitle: '第1话',
      sourceType: MediaSourceKind.local,
      playedAt: DateTime.utc(2025),
      positionSeconds: 67,
      durationSeconds: 1441,
    ),
  );
  return harness;
}
