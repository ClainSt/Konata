import 'package:engine_scraping/engine_scraping.dart' show MediaVariant;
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
      const MediaSourceRecord(
        id: source,
        kind: MediaSourceKind.local,
        label: '本地',
        location: 'D:/Fixture',
      ),
    );
    library.works.upsert(const WorkRecord(id: work, title: '测试作品'));
    library.episodes.upsert(
      const EpisodeRecord(
        id: episode,
        workId: work,
        seasonNumber: 1,
        episodeNumber: 1,
      ),
    );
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
          assetScope: id == 'cd'
              ? SupplementaryAssetScope.seriesShared
              : SupplementaryAssetScope.workExclusive,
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
        .select(
          'SELECT * FROM ${MediaVariantsSchema.table} WHERE ${MediaVariantsSchema.colDeletedAtMs} IS NULL;',
        )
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
  });
}
