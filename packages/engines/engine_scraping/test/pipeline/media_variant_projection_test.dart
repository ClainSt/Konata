import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart' show MediaVariant, StorageScrapeRepository, Work;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  test('批量读取保留所有版本字段与顺序，兼容未知枚举和异常字幕，排除墓碑', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    final library = bundle.library;
    const source = SourceId.trusted('source');
    const work = WorkId.trusted('work');
    const episode = EpisodeId.trusted('episode');
    library.mediaSources.upsert(
      const MediaSourceRecord(id: source, kind: MediaSourceKind.local, label: '本地', location: 'D:/Fixture'),
    );
    library.works.upsert(const WorkRecord(id: work, title: '测试作品'));
    library.episodes.upsert(const EpisodeRecord(id: episode, workId: work, seasonNumber: 1, episodeNumber: 1));
    for (final id in ['basic', 'full', 'cd', 'scan', 'unknown', 'removed']) {
      final full = id == 'full';
      library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId.trusted(id),
          sourceId: source,
          workId: work,
          episodeId: full ? episode : null,
          relativePath: '目录/$id',
          fileName: id,
          fileSize: 12345678901,
          remoteFileId: full ? 'remote' : null,
          assetKind: switch (id) {
            'cd' => AssetKind.cdAlbum,
            'scan' => AssetKind.scanGallery,
            _ => AssetKind.video,
          },
          assetScope: id == 'cd' ? SupplementaryAssetScope.seriesShared : SupplementaryAssetScope.workExclusive,
          mappingLocked: full,
          workLocked: id == 'cd',
          scopeLocked: id == 'scan',
          videoCodec: full ? 'HEVC' : null,
          audioCodec: full ? 'FLAC' : null,
          bitDepth: full ? '10bit' : null,
          resolution: full ? '2160p' : null,
          releaseGroup: full ? '压制组' : null,
          subtitleGroup: full ? '字幕组' : null,
          externalSubtitles: full ? ['简体.ass', '繁体.srt'] : const [],
          deletedAtMs: id == 'removed' ? 1 : null,
        ),
      );
    }
    library.engine.execute(
      'UPDATE ${MediaVariantsSchema.table} SET ${MediaVariantsSchema.colAssetKind} = ?, '
      '${MediaVariantsSchema.colAssetScope} = ?, ${MediaVariantsSchema.colExternalSubtitlesJson} = ? '
      'WHERE ${MediaVariantsSchema.colId} = ?',
      ['other', 'other', '[', 'unknown'],
    );
    final expected = await repository.getVariantsBySource(source.value);
    final originalOrder = library.engine
        .select('SELECT * FROM ${MediaVariantsSchema.table} WHERE ${MediaVariantsSchema.colDeletedAtMs} IS NULL;')
        .map((row) => row[MediaVariantsSchema.colId]);
    final all = await repository.getAllVariants();
    expect(all.map((v) => v.id), orderedEquals(originalOrder));
    expect(all, hasLength(5));
    expect(all.any((v) => v.id == 'removed'), isFalse);
    List<Object?> fields(MediaVariant v) => [
      v.id,
      v.workId,
      v.episodeId,
      v.sourceId,
      v.relativePath,
      v.remoteFileId,
      v.fileName,
      v.fileSize,
      v.assetKind,
      v.releaseGroup,
      v.subtitleGroup,
      v.videoCodec,
      v.bitDepth,
      v.resolution,
      v.audioCodec,
      v.externalSubtitles,
      v.mappingLocked,
      v.workLocked,
      v.assetScope,
      v.scopeLocked,
    ];
    for (final v in expected) {
      final actual = all.singleWhere((item) => item.id == v.id);
      expect(fields(actual), fields(v), reason: v.id);
      expect(actual.externalSubtitles.clear, throwsUnsupportedError);
    }
    final slice = await repository.getLibrarySlice([work.value, work.value]);
    expect(slice.variants.map(fields), equals(all.map(fields)));
  });

  test('海报墙分批读取只返回指定作品，跨批去重并保持作品、正片及文件顺序', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    final library = bundle.library;
    const source = SourceId.trusted('source');
    library.mediaSources.upsert(
      const MediaSourceRecord(id: source, kind: MediaSourceKind.local, label: '本地', location: 'D:/Fixture'),
    );
    for (final id in ['a', 'b', 'c', 'other', 'removed']) {
      final work = WorkId.trusted(id);
      library.works.upsert(
        WorkRecord(id: work, title: '作品$id', updatedAtMs: id == 'c' ? 2 : 1, deletedAtMs: id == 'removed' ? 1 : null),
      );
      if (id == 'removed') continue;
      bundle.cache.artworkNegativeCache.upsert(
        ArtworkNegativeCacheRecord(
          workId: work,
          slot: ArtworkSlot.logo,
          negativeUntilMs: 12345,
          updatedAtMs: 1,
          probedSourceMask: id == 'a' ? 1 : 3,
        ),
      );
      for (final n in [3, 1, 2, 4]) {
        final episode = EpisodeId.trusted('$id-$n');
        library.episodes.upsert(
          EpisodeRecord(
            id: episode,
            workId: work,
            seasonNumber: 1,
            episodeNumber: n,
            category: n == 2 ? EpisodeCategory.extra : EpisodeCategory.main,
            deletedAtMs: n == 4 ? 1 : null,
          ),
        );
        library.mediaVariants.upsert(
          MediaVariantRecord(
            id: VariantId.trusted('$id-$n'),
            workId: work,
            episodeId: episode,
            sourceId: source,
            relativePath: '$id/$n.mkv',
            fileName: '$n.mkv',
            fileSize: 12345,
            deletedAtMs: n == 4 ? 1 : null,
          ),
        );
      }
    }
    final empty = await repository.getLibrarySlice([]);
    expect(empty.works, isEmpty);
    expect(empty.variants, isEmpty);
    expect(empty.mainIdsByWork, isEmpty);
    final slice = await repository.getLibrarySlice([
      'b',
      'removed',
      for (var i = 0; i < 1100; i++) 'missing-$i',
      'a',
      'b',
      'c',
    ]);
    final works = (await repository.getAllWorks()).where((w) => w.id != 'other').toList();
    final variants = await repository.getAllVariants();
    final main = await repository.getMainEpisodeIdsByWork();
    expect(slice.works.map((w) => w.id), ['c', 'a', 'b']);
    expect(slice.variants, hasLength(9));
    expect(slice.mainIdsByWork.keys, unorderedEquals(['a', 'b', 'c']));
    for (final (index, work) in works.indexed) {
      expect(slice.works[index].hasSameScrapeState(work), isTrue);
      expect(slice.mainIdsByWork[work.id], orderedEquals(main[work.id]!));
      expect(
        slice.variants.where((v) => v.workId == work.id).map((v) => v.id),
        orderedEquals(variants.where((v) => v.workId == work.id).map((v) => v.id)),
      );
    }
  });

  test('海报墙分批读取可预览事务内徽标，外部读取等待回滚且不泄漏临时状态', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    final reader = StorageScrapeRepository(bundle);
    const original = Work(id: 'a', title: '原作品', logoNegativeMask: 1);
    await repository.upsertWork(original);
    final entered = Completer<void>();
    final release = Completer<void>();
    final rollback = expectLater(
      repository.runInTransaction(() async {
        await repository.upsertWork(original.copyWith(title: '暂存', logoNegativeMask: 3));
        final preview = await repository.getLibrarySlice(['a']);
        entered.complete();
        expect(preview.works.single.logoNegativeMask, 3);
        await release.future;
        throw StateError('回滚');
      }),
      throwsStateError,
    );
    await entered.future;
    final pending = reader.getLibrarySlice(['a']);
    release.complete();
    await rollback;
    expect((await pending).works.single.hasSameScrapeState(original), isTrue);
  });
}
