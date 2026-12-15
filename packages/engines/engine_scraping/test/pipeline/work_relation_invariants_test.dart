import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  test('跨批次修剪遇到写入失败时回滚前批，再扫描仅回收失联项', () async {
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    const source = MediaSource(
      id: 'src',
      kind: MediaSourceKind.local,
      label: '测试盘',
      location: 'D:/readonly',
    );
    await repo.upsertMediaSource(source);
    await repo.upsertWork(const Work(id: 'w', title: '合集'));
    const count = 405;
    await repo.upsertEpisodesBatch([
      for (var i = 1; i <= count; i++)
        Episode(id: 'ep$i', workId: 'w', seasonNumber: 1, episodeNumber: i),
    ]);
    await repo.upsertMediaVariantsBatch([
      for (var i = 1; i <= count; i++)
        MediaVariant(
          id: 'v$i',
          workId: 'w',
          episodeId: 'ep$i',
          sourceId: source.id,
          relativePath: 'A/$i.mkv',
          fileName: '$i.mkv',
          fileSize: 103,
        ),
    ]);
    final before = await repo.getVariantsBySource(source.id);
    Future<void> prune() => repo.pruneStaleSourceEntries(
      source: source,
      variantsBeforeScan: before,
      activeWorkIds: {'w'},
      activeVariantIds: {'v405'},
    );
    db.bundle.library.engine.execute(
      "CREATE TRIGGER fail_prune BEFORE DELETE ON episodes "
      "WHEN old.id = 'ep401' BEGIN SELECT RAISE(ABORT, '模拟分集清理失败'); END;",
    );
    await expectLater(prune(), throwsA(isA<Exception>()));
    expect(await repo.getVariantsByWork('w'), hasLength(count));
    expect(await repo.getEpisodesByWork('w'), hasLength(count));
    db.bundle.library.engine.execute('DROP TRIGGER fail_prune;');
    await prune();
    expect((await repo.getVariantsByWork('w')).single.id, 'v405');
    expect((await repo.getEpisodesByWork('w')).single.id, 'ep405');
  });

  test('重新归组后只清理失去最后一条关联的原卡', () async {
    final repo = openTestScrapeDatabase().repository;
    const source = MediaSource(
      id: 'src',
      kind: MediaSourceKind.local,
      label: '测试盘',
      location: 'D:/readonly',
    );
    await repo.upsertMediaSource(source);
    for (final id in ['prior', 'target', 'untouched']) {
      await repo.upsertWork(Work(id: id, title: id));
    }
    const before = MediaVariant(
      id: 'v',
      workId: 'prior',
      sourceId: 'src',
      relativePath: 'A/01.mkv',
      fileName: '01.mkv',
      fileSize: 1,
    );
    await repo.upsertMediaVariant(before);
    await repo.upsertMediaVariant(before.copyWith(workId: 'target'));
    await repo.pruneStaleSourceEntries(
      source: source,
      variantsBeforeScan: [before],
      activeWorkIds: {'target'},
      activeVariantIds: {'v'},
    );
    expect(await repo.findWorkById('prior'), isNull);
    expect(await repo.findWorkById('untouched'), isNotNull);
    expect((await repo.getVariantsByWork('target')).single.id, 'v');
  });

  for (final scope in [
    <String>[],
    ['A'],
  ]) {
    test('清理扫描范围 $scope 不删除无关空作品，混合来源仅回收已失联分集', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const source = MediaSource(
        id: 'source',
        kind: MediaSourceKind.local,
        label: '隔离源',
        location: 'D:/readonly',
      );
      await repo.upsertMediaSource(source);
      await repo.upsertMediaSource(source.copyWith(id: 'other'));
      for (final id in ['removed', 'mixed', 'unrelated']) {
        await repo.upsertWork(Work(id: id, title: id));
        await repo.upsertEpisode(
          Episode(id: 'ep-$id', workId: id, seasonNumber: 1, episodeNumber: 1),
        );
        if (id == 'unrelated') continue;
        await repo.upsertMediaVariant(
          MediaVariant(
            id: 'v-$id',
            workId: id,
            episodeId: 'ep-$id',
            sourceId: source.id,
            relativePath: 'A/$id.mkv',
            fileName: '$id.mkv',
            fileSize: 100,
          ),
        );
      }
      await repo.upsertEpisode(
        const Episode(
          id: 'ep-alive',
          workId: 'mixed',
          seasonNumber: 1,
          episodeNumber: 2,
        ),
      );
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'v-alive',
          workId: 'mixed',
          episodeId: 'ep-alive',
          sourceId: 'other',
          relativePath: 'B/02.mkv',
          fileName: '02.mkv',
          fileSize: 110,
        ),
      );
      await repo.pruneStaleSourceEntries(
        source: source,
        variantsBeforeScan: await repo.getVariantsBySource(source.id),
        activeWorkIds: {},
        activeVariantIds: {},
        scopedRoots: scope,
      );
      expect(await repo.findWorkById('removed'), isNull);
      expect(await repo.findWorkById('unrelated'), isNotNull);
      expect(await repo.getEpisodesByWork('unrelated'), hasLength(1));
      expect(await repo.findWorkById('mixed'), isNotNull);
      expect((await repo.getEpisodesByWork('mixed')).map((e) => e.id), [
        'ep-alive',
      ]);
      expect((await repo.getVariantsByWork('mixed')).single.id, 'v-alive');
    });
  }
  for (final split in [false, true]) {
    for (final invalid in [
      '跨作品引用',
      '占用第三方分集主键',
      '占用第三方墓碑主键',
      '重复计划分集',
      '重复退役分集',
      if (!split) '改写目标分集',
      '改写资产类型',
      '改写外挂字幕',
      '改写物理路径',
    ]) {
      test('关系事务拒绝$invalid（拆包：$split）并完整回滚', () async {
        final db = openTestScrapeDatabase();
        final repo = db.repository;
        await repo.upsertMediaSource(
          const MediaSource(
            id: 'source',
            kind: MediaSourceKind.local,
            label: '隔离源',
            location: 'D:/readonly',
          ),
        );
        const source = Work(id: 'source-work', title: '源作品');
        const target = Work(id: 'target-work', title: '目标作品');
        const other = Work(id: 'other-work', title: '第三方作品');
        await repo.upsertWork(source);
        if (!split) await repo.upsertWork(target);
        await repo.upsertWork(other);
        const sourceEpisode = Episode(
          id: 'source-episode',
          workId: 'source-work',
          seasonNumber: 1,
          episodeNumber: 1,
        );
        const otherEpisode = Episode(
          id: 'other-episode',
          workId: 'other-work',
          seasonNumber: 1,
          episodeNumber: 1,
        );
        await repo.upsertEpisode(sourceEpisode);
        await repo.upsertEpisode(otherEpisode);
        if (invalid == '占用第三方墓碑主键') {
          db.bundle.library.episodes.softDelete(
            EpisodeId.trusted(otherEpisode.id),
            deletedAtMs: 1000,
          );
        }
        const variant = MediaVariant(
          id: 'variant',
          workId: 'source-work',
          episodeId: 'source-episode',
          sourceId: 'source',
          relativePath: 'A/01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
        );
        await repo.upsertMediaVariant(variant);
        const targetEpisode = Episode(
          id: 'target-episode',
          workId: 'target-work',
          seasonNumber: 1,
          episodeNumber: 1,
        );
        if (invalid == '重复退役分集') {
          await repo.upsertEpisode(
            const Episode(
              id: 'extra',
              workId: 'source-work',
              seasonNumber: 1,
              episodeNumber: 2,
            ),
          );
        }
        if (invalid == '改写目标分集') {
          await repo.upsertEpisode(
            targetEpisode.copyWith(episodeNumber: 5, title: '人工标题'),
          );
        }
        final episodes = switch (invalid) {
          '跨作品引用' => <Episode>[],
          '占用第三方分集主键' || '占用第三方墓碑主键' => [
            const Episode(
              id: 'other-episode',
              workId: 'target-work',
              seasonNumber: 1,
              episodeNumber: 1,
            ),
          ],
          '重复计划分集' => [targetEpisode, targetEpisode],
          _ => [targetEpisode],
        };
        final plan = (
          target: target,
          episodes: episodes,
          variants: [
            variant.copyWith(
              workId: target.id,
              episodeId:
                  invalid == '跨作品引用' ||
                      invalid == '占用第三方分集主键' ||
                      invalid == '占用第三方墓碑主键'
                  ? otherEpisode.id
                  : targetEpisode.id,
              assetKind: invalid == '改写资产类型' ? AssetKind.cdAlbum : null,
              externalSubtitles: invalid == '改写外挂字幕' ? ['B/02.ass'] : null,
              relativePath: invalid == '改写物理路径' ? 'B/02.mkv' : null,
              workLocked: true,
            ),
          ],
          retiredEpisodeIds: [
            sourceEpisode.id,
            if (invalid == '重复退役分集') sourceEpisode.id,
          ],
          retireSource: true,
        );
        final library = db.bundle.library;
        List<List<Map<String, Object?>>> snapshot() => [
          for (final table in ['works', 'episodes', 'media_variants'])
            library.engine
                .select('SELECT * FROM $table ORDER BY id')
                .map((row) => Map<String, Object?>.from(row))
                .toList(),
        ];
        final before = snapshot();
        expect(
          () => split
              ? repo.applyWorkSplit(
                  sourceWorkId: source.id,
                  plan: (_, _, _) => plan,
                )
              : repo.applyWorkMerge(
                  sourceWorkId: source.id,
                  targetWorkId: target.id,
                  plan: (_) => plan,
                ),
          throwsStateError,
        );
        expect(snapshot(), before);
      });
    }
  }
}
