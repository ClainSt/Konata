import 'dart:io';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  const work = WorkId.trusted('w');
  const src = SourceId.trusted('s');
  late KonataDatabaseBundle db;
  late LibraryDatabase lib;
  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    lib = db.library;
    lib.works.upsert(const WorkRecord(id: work, title: '测试'));
    lib.mediaSources.upsert(
      const MediaSourceRecord(
        id: src,
        kind: MediaSourceKind.local,
        label: '测试',
        location: '测试',
      ),
    );
  });

  EpisodeRecord episode(int i, {String? title}) => EpisodeRecord(
    id: EpisodeId('e$i'),
    workId: work,
    seasonNumber: 1,
    episodeNumber: i,
    title: title,
  );
  MediaVariantRecord variant(int i) => MediaVariantRecord(
    id: VariantId('v$i'),
    sourceId: src,
    workId: work,
    episodeId: EpisodeId('e$i'),
    relativePath: '文件/$i.mkv',
    fileName: '$i.mkv',
    fileSize: i + 1,
    externalSubtitles: ['$i.ass'],
    workLocked: i.isOdd,
    scopeLocked: i.isEven,
  );
  PlaybackRecordEntity history(int i) => PlaybackRecordEntity(
    id: 'r$i',
    workId: work,
    episodeId: EpisodeId('e$i'),
    variantId: VariantId('v$i'),
    playedAtMs: i,
    positionSeconds: i,
    isCompleted: i.isOdd,
    deletedAtMs: i == 1 ? 15 : null,
  );

  test('顺序覆盖、空批次、异常回滚和合并通知', () async {
    final changes = <Set<String>>[];
    final sub = lib.engine.changeBus.stream.listen(changes.add);
    addTearDown(sub.cancel);
    lib.engine.runTransaction(
      (tx) => lib.episodes.upsertBatchInTx(tx, const []),
    );
    expect(
      () => lib.engine.runTransaction((tx) {
        lib.episodes.upsertBatchInTx(tx, [episode(1)]);
        lib.mediaVariants.upsertBatchInTx(tx, [variant(1), variant(2)]);
      }),
      throwsA(predicate<Object>((e) => e.toString().contains('FOREIGN KEY'))),
    );
    await Future<void>.delayed(Duration.zero);
    expect(changes, isEmpty);
    expect(lib.episodes.listAll(), isEmpty);
    expect(lib.mediaVariants.listAll(), isEmpty);
    lib.engine.runTransaction((tx) {
      lib.episodes.upsertBatchInTx(tx, [
        episode(1, title: '初始'),
        episode(1, title: '覆盖'),
      ]);
      lib.mediaVariants.upsertBatchInTx(tx, [variant(1)]);
    });
    await Future<void>.delayed(Duration.zero);
    expect(changes, [
      {'episodes', 'media_variants'},
    ]);
    expect(lib.episodes.listAll().single.title, '覆盖');
    expect(lib.mediaVariants.listAll().single.externalSubtitles, ['1.ass']);
  });

  test('惰性输入中断后保留已执行行的变更登记，语句可再次执行', () async {
    final changes = <Set<String>>[];
    final sub = lib.engine.changeBus.stream.listen(changes.add);
    addTearDown(sub.cancel);
    Iterable<EpisodeRecord> interrupted() sync* {
      yield episode(1);
      throw StateError('输入失败');
    }

    lib.engine.runTransaction((tx) {
      expect(
        () => lib.episodes.upsertBatchInTx(tx, interrupted()),
        throwsStateError,
      );
    });
    await Future<void>.delayed(Duration.zero);
    expect(changes, [
      {'episodes'},
    ]);
    lib.engine.runTransaction(
      (tx) => lib.episodes.upsertBatchInTx(tx, [episode(2)]),
    );
    expect(lib.episodes.listAll(), hasLength(2));
  });

  test('一千条分集、版本与历史的单写和批量写入逐列一致', () {
    const count = 1000;
    final es = List.generate(count, episode);
    final vs = List.generate(count, variant);
    final hs = List.generate(count, history);
    final records = db.userState.playbackRecords;
    final single = <int>[], batch = <int>[];
    List<Object?>? expected;
    for (int round = 0; round <= 5; round++) {
      for (final many in [round.isOdd, round.isEven]) {
        final watch = Stopwatch()..start();
        lib.engine.runTransaction((tx) {
          if (many) {
            lib.episodes.upsertBatchInTx(tx, es);
            lib.mediaVariants.upsertBatchInTx(tx, vs);
          } else {
            for (final e in es) {
              lib.episodes.upsertInTx(tx, e);
            }
            for (final v in vs) {
              lib.mediaVariants.upsertInTx(tx, v);
            }
          }
        });
        db.userState.engine.runTransaction((tx) {
          if (many) {
            records.upsertBatchInTx(tx, hs);
          } else {
            for (final h in hs) {
              records.upsertInTx(tx, h);
            }
          }
        });
        watch.stop();
        if (round > 0) (many ? batch : single).add(watch.elapsedMicroseconds);
        final rows = [
          for (final t in ['episodes', 'media_variants'])
            lib.engine.select('SELECT * FROM $t ORDER BY id').rows,
          db.userState.engine
              .select('SELECT * FROM playback_records ORDER BY id')
              .rows,
        ];
        expect(rows, everyElement(hasLength(count)));
        expected ??= rows;
        expect(rows, expected);
        lib.engine.execute('DELETE FROM media_variants');
        lib.engine.execute('DELETE FROM episodes');
        db.userState.engine.execute('DELETE FROM playback_records');
      }
    }
    stdout.writeln('分集、版本、历史各千条写入耗时（微秒）$single $batch');
  });
}
