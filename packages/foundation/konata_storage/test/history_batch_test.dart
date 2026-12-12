import 'dart:io';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  test('跨批次标记和移除均只通知一次，回滚或重复移除不覆盖墓碑', () async {
    final db = UserStateDatabase.openInMemory();
    addTearDown(db.close);
    final records = db.playbackRecords;
    final ids = {for (var i = 0; i < 1001; i++) 'id-$i'};
    db.engine.runTransaction((tx) {
      for (final id in ids) {
        records.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id: id,
            workId: WorkId('work'),
            episodeId: EpisodeId(id),
            variantId: VariantId(id),
            playedAtMs: 11,
            durationSeconds: 33,
          ),
        );
      }
    });
    records.softDelete('id-501', deletedAtMs: 50, sourceDeviceId: 'other');
    var notices = 0;
    final sub = records.watchChanges().skip(1).listen((_) => notices++);
    addTearDown(sub.cancel);
    final marked = db.engine.runTransaction(
      (tx) => records.markCompletedInTx(
        tx,
        recordIds: {...ids, '', 'missing'},
        updatedAtMs: 60,
        sourceDeviceId: 'local',
      ),
    );
    expect(marked, 1000);
    expect(
      records.completedEpisodeIds(ids.map(EpisodeId.new)),
      hasLength(1000),
    );
    expect(
      () => db.engine.runTransaction<void>((tx) {
        records.softDeleteActiveIds(ids, deletedAtMs: 70);
        throw StateError('回滚');
      }),
      throwsStateError,
    );
    expect(records.listRecent(limit: 2000), hasLength(1000));
    expect(
      records.softDeleteActiveIds(
        ids,
        deletedAtMs: 80,
        sourceDeviceId: 'local',
      ),
      1000,
    );
    expect(records.softDeleteActiveIds(ids, deletedAtMs: 90), 0);
    expect(records.softDeleteActiveIds({}, deletedAtMs: 90), 0);
    await Future<void>.delayed(Duration.zero);
    expect(notices, 2);
    final all = records.listAllWithTombstones();
    expect(all, hasLength(1001));
    final other = all.singleWhere((r) => r.id == 'id-501');
    expect(other.sourceDeviceId, 'other');
    expect(other.deletedAtMs, 50);
    expect(other.isCompleted, isFalse);
    expect(
      all
          .where((r) => r.id != other.id)
          .every(
            (r) =>
                r.deletedAtMs == 80 &&
                r.sourceDeviceId == 'local' &&
                r.positionSeconds == 33,
          ),
      isTrue,
    );
  });

  test('按剧集取最新有效记录与单查一致，覆盖并列时间、跨作品、重看和墓碑', () async {
    final db = UserStateDatabase.openInMemory();
    addTearDown(db.close);
    final records = db.playbackRecords;
    var notices = 0;
    final sub = records.watchChanges().listen((_) => notices++);
    addTearDown(sub.cancel);
    const tie = EpisodeId.trusted("ep'1");
    const replay = EpisodeId.trusted('ep2');
    const deleted = EpisodeId.trusted('ep3');
    const migrated = EpisodeId.trusted('ep4');
    final ids = [tie, replay, deleted, migrated, EpisodeId('missing'), replay];
    expect(records.findLatestByEpisodes([]), isEmpty);
    expect(records.completedEpisodeIds([]), isEmpty);
    db.engine.runTransaction((tx) {
      void add(
        String id,
        EpisodeId episode,
        int playedAt, {
        bool completed = true,
        int? deletedAt,
      }) {
        records.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id: id,
            workId: WorkId.trusted('旧归属$id'),
            episodeId: episode,
            variantId: VariantId.trusted('版本$id'),
            playedAtMs: playedAt,
            isCompleted: completed,
            deletedAtMs: deletedAt,
            positionSeconds: playedAt,
            updatedAtMs: 100 - playedAt,
          ),
        );
      }

      add('z', tie, 3);
      add('a', tie, 3, completed: false);
      add('finished', replay, 2);
      add('restart', replay, 5, completed: false);
      add('gone', deleted, 8, deletedAt: 10);
      add('earlier', migrated, 1);
      add('later', migrated, 7, completed: false, deletedAt: 9);
    });
    await Future<void>.delayed(Duration.zero);
    expect(notices, 2);
    final rows = records.findLatestByEpisodes(ids);
    expect(rows.keys, unorderedEquals([tie, replay, migrated]));
    expect(rows[migrated]?.workId.value, '旧归属earlier');
    expect(rows[replay]?.positionSeconds, 5);
    expect(records.completedEpisodeIds(ids), {
      migrated,
      if (records.findLatestByEpisode(tie)!.isCompleted) tie,
    });
    for (final id in ids) {
      expect(rows[id]?.id, records.findLatestByEpisode(id)?.id);
    }
  });

  for (final (size, stride) in [(12, 1), (1000, 20), (1000, 1)]) {
    test('批量断点和完播统计逐项对照 $size 集，间距 $stride', () {
      final db = UserStateDatabase.openInMemory();
      addTearDown(db.close);
      final records = db.playbackRecords;
      final ids = List.generate(size, (i) => EpisodeId('ep$i'));
      db.engine.runTransaction((tx) {
        for (var i = 0; i < size; i += stride) {
          records.upsertInTx(
            tx,
            PlaybackRecordEntity(
              id: 'r$i',
              workId: WorkId('w'),
              episodeId: ids[i],
              variantId: VariantId('v$i'),
              playedAtMs: i,
              isCompleted: i.isEven,
            ),
          );
        }
      });
      Map<EpisodeId, PlaybackRecordEntity> single() => {
        for (final id in ids) id: ?records.findLatestByEpisode(id),
      };
      final expected = single();
      final completed = {
        for (final r in expected.values)
          if (r.isCompleted) r.episodeId,
      };
      final withDuplicates = [...ids, ids.first, ids.last];
      expect(
        records.findLatestByEpisodes(withDuplicates).keys,
        unorderedEquals(expected.keys),
      );
      expect(records.completedEpisodeIds(withDuplicates), completed);
      final times = [<int>[], <int>[], <int>[]];
      for (var i = 0; i < 5; i++) {
        final timer = Stopwatch()..start();
        final baseline = single();
        times[0].add(timer.elapsedMicroseconds);
        timer.reset();
        final latest = records.findLatestByEpisodes(ids);
        times[1].add(timer.elapsedMicroseconds);
        timer.reset();
        final done = records.completedEpisodeIds(ids);
        times[2].add(timer.elapsedMicroseconds);
        expect(done, completed);
        expect(latest.length, baseline.length);
        for (final entry in baseline.entries) {
          expect(latest[entry.key]?.id, entry.value.id);
        }
      }
      stdout.writeln('剧集 $size 间距 $stride 单查、批量、完播耗时（微秒）$times');
    });
  }

  test('历史窗口跨批次按主键读取，正片总数覆盖窗口外剧集且排除特典与墓碑', () {
    final db = LibraryDatabase.openInMemory();
    addTearDown(db.close);
    const work = WorkId.trusted('作品');
    const gone = WorkId.trusted('已删除');
    db.works.upsert(const WorkRecord(id: work, title: '作品'));
    db.works.upsert(const WorkRecord(id: gone, title: '已删除', deletedAtMs: 9));
    final wanted = [
      work,
      for (var i = 0; i < 1100; i++) WorkId('w$i'),
      gone,
      work,
    ];
    expect(db.works.findByIds(wanted).keys, [work]);
    expect(
      db.works.findByIds(wanted, includeDeleted: true)[gone]?.isDeleted,
      isTrue,
    );
    for (var i = 0; i < 5; i++) {
      db.episodes.upsert(
        EpisodeRecord(
          id: EpisodeId('e$i'),
          workId: work,
          seasonNumber: i == 2 ? 0 : 1,
          episodeNumber: i,
          category: i == 3 ? EpisodeCategory.extra : EpisodeCategory.main,
          deletedAtMs: i == 4 ? 1 : null,
        ),
      );
    }
    expect(db.episodes.countMainByWorkIds(wanted), {work: 2});
    expect(db.episodes.findByIds([EpisodeId('e0'), EpisodeId('e4')]).keys, [
      EpisodeId('e0'),
    ]);
    expect(db.mediaVariants.findByIds([]), isEmpty);
  });
}
