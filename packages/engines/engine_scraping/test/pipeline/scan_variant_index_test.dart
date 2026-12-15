import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  test('外层事务和中间保存点回滚都不向批次索引发布已撤销的文件', () async {
    final repo = openTestScrapeDatabase().repository;
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src',
        label: '测试源',
        kind: MediaSourceKind.local,
        location: 'D:/Fixture',
      ),
    );
    const work = Work(id: 'target', title: 'Series');
    await repo.upsertWork(work);
    const path = 'Series/Series - 01.mkv';
    final folder = DirectoryGrouper.groupFiles(
      sourceId: 'src',
      files: const [
        ScannedFileInput(
          relativePath: path,
          fileName: 'Series - 01.mkv',
          fileSize: 100,
          assetKind: AssetKind.video,
        ),
      ],
    ).single;
    final index = ScanVariantIndex(const []);
    Future<void> persist() => ScrapeWorkPersister(repo).syncEpisodesAndVariants(
      work: work,
      folder: folder,
      tmdbEpisodes: const [],
      scanIndex: index,
    );
    Future<void> abort() async {
      await persist();
      expect(await repo.getVariantsByWork(work.id), hasLength(1));
      throw StateError('模拟事务失败');
    }

    await expectLater(repo.runInTransaction(abort), throwsStateError);
    expect(await repo.getVariantsByWork(work.id), isEmpty);
    expect(index.findByPath('src', path), isNull);
    await repo.runInTransaction(() async {
      await expectLater(repo.runInTransaction(abort), throwsStateError);
    });
    expect(await repo.getVariantsByWork(work.id), isEmpty);
    expect(index.findByPath('src', path), isNull);
    await repo.runInTransaction(persist);
    final stored = (await repo.getVariantsByWork(work.id)).single;
    expect(index.findByPath('src', path)?.id, stored.id);
  });

  test('路径索引在重复路径、迁移、改锁与跨来源同名时逐次等价于完整重建', () {
    MediaVariant file(String id, {String source = 's'}) => MediaVariant(
      id: id,
      sourceId: source,
      workId: 'work',
      relativePath: 'Film.mkv',
      fileName: 'Film.mkv',
      fileSize: 42,
    );
    final initial = [file('a'), file('b'), file('c', source: 'other')];
    final values = {for (final v in initial) v.id: v};
    final index = ScanVariantIndex(initial);

    void verify() {
      final expected = ScrapeWorkPersister.indexVariantsByPath(values.values);
      for (final source in ['s', 'other']) {
        for (final path in ['Film.mkv', 'Moved.mkv']) {
          expect(
            index.findByPath(source, path),
            same(expected['$source::$path']),
          );
        }
      }
    }

    verify();
    for (final variant in [
      file('b').copyWith(scopeLocked: true),
      file('a').copyWith(workLocked: true),
      file('a').copyWith(relativePath: 'Moved.mkv'),
      file('b'),
      file('d').copyWith(mappingLocked: true),
      file('d').copyWith(mappingLocked: true, remoteFileId: 'new'),
      file('b').copyWith(fileSize: 123),
      file('a'),
      file('d', source: 'other'),
      file('c', source: 'other').copyWith(workLocked: true),
    ]) {
      values[variant.id] = variant;
      index.recordPersisted([variant]);
      verify();
    }
  });

  test('批量更新分集保留导入文件标识和新增文件的确定性标识', () async {
    const source = MediaSource(
      id: 's',
      label: '测试源',
      kind: MediaSourceKind.local,
      location: 'D:/Fixture',
    );
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    await repo.upsertMediaSource(source);
    final folders = [
      for (var i = 0; i < 100; i++)
        DirectoryGrouper.groupFiles(
          sourceId: source.id,
          files: [
            for (var n = 1; n <= 2; n++)
              ScannedFileInput(
                relativePath: 'Series-$i/Series-$i - 0$n.mkv',
                fileName: 'Series-$i - 0$n.mkv',
                fileSize: 1024,
                assetKind: AssetKind.video,
              ),
          ],
        ).single,
    ];
    final works = [
      for (var i = 0; i < folders.length; i++)
        Work(id: 'work-$i', title: 'Series-$i'),
    ];
    for (final work in works) {
      await repo.upsertWork(work);
    }
    final archived = [
      for (var i = 0; i < 5000; i++)
        MediaVariant(
          id: 'archived-$i',
          workId: 'older-$i',
          sourceId: source.id,
          relativePath: 'Archive/Older-$i.mkv',
          fileName: 'Older-$i.mkv',
          fileSize: 100,
        ),
    ];
    // 索引来自扫描前的文件快照。首轮先导入真实记录，后续轮次沿用已写入的文件和映射。
    await repo.upsertMediaVariantsBatch([
      for (final (i, folder) in folders.indexed)
        MediaVariant(
          id: 'imported-$i',
          workId: works[i].id,
          sourceId: source.id,
          relativePath: folder.variants.first.relativePath,
          fileName: folder.variants.first.fileName,
          fileSize: 1024,
        ),
    ]);
    final persister = ScrapeWorkPersister(repo);
    final times = <int>[];
    for (var round = 0; round <= 5; round++) {
      final existing = await repo.getVariantsBySource(source.id);
      final watch = Stopwatch()..start();
      final index = ScanVariantIndex([...archived, ...existing]);
      for (final (i, folder) in folders.indexed) {
        await persister.syncEpisodesAndVariants(
          work: works[i],
          folder: folder,
          tmdbEpisodes: const [],
          scanIndex: index,
        );
      }
      watch.stop();
      if (round > 0) times.add(watch.elapsedMicroseconds);
      for (final (i, folder) in folders.indexed) {
        final current = await repo.getVariantsByWork(works[i].id);
        final added = folder.variants.last.relativePath;
        expect(
          current.map((v) => v.id),
          unorderedEquals([
            'imported-$i',
            ScrapeWorkPersister.deterministicId('s::$added'),
          ]),
        );
        for (final v in current) {
          expect(index[v.id]?.relativePath, v.relativePath);
          expect(index[v.id]?.episodeId, v.episodeId);
        }
      }
    }
    stdout.writeln('跨作品批量写入（微秒）$times');
  });
}
