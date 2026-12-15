import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final (kind, location, fold) in [
    (MediaSourceKind.webdav, 'https://example.invalid/media/', false),
    (MediaSourceKind.cloudDrive, 'drive://fixture', false),
    (MediaSourceKind.local, 'content://tree/media', false),
    (MediaSourceKind.local, '/storage/media', false),
    (MediaSourceKind.local, 'D:/Media', true),
    (MediaSourceKind.local, '//server/folder', true),
    (MediaSourceKind.smb, 'smb://server/folder', true),
  ]) {
    test('作品详情的共享特典、扫图和音轨按来源处理文件名 $location', () async {
      final h = await DetailTestHarness.create();
      final repository = h.repository;
      await repository.upsertMediaSource(
        MediaSource(id: 'fixture', kind: kind, label: '测试', location: location),
      );
      await repository.upsertSeriesGroup(
        SeriesGroup(
          id: 'group',
          title: '系列',
          createdAt: DateTime.utc(2025),
          updatedAt: DateTime.utc(2025),
        ),
      );
      for (final (workId, season) in [('here', 1), ('other', 2), ('same', 3)]) {
        await repository.upsertWork(
          Work(
            id: workId,
            title: workId,
            seriesId: 'group',
            seriesOrder: season,
            tmdbId: 9191,
            tmdbMediaType: TmdbMediaType.tv,
            matchedSeason: season,
            bangumiScore: 7.3,
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
        await repository.upsertEpisode(
          Episode(
            id: 'episode-$workId',
            workId: workId,
            seasonNumber: 0,
            category: EpisodeCategory.extra,
            extraType: ExtraKind.sp,
            episodeNumber: 1,
          ),
        );
        for (final (type, ext) in [
          (AssetKind.scanGallery, 'jpg'),
          (AssetKind.cdAlbum, 'flac'),
          (AssetKind.video, 'mkv'),
        ]) {
          final name = workId == 'other' ? 'A.$ext' : 'a.$ext';
          await repository.upsertMediaVariant(
            MediaVariant(
              id: '$ext-$workId',
              workId: workId,
              sourceId: 'fixture',
              episodeId: type == AssetKind.video ? 'episode-$workId' : null,
              assetKind: type,
              fileName: name,
              fileSize: 412,
              relativePath: 'Share/$name',
              assetScope: SupplementaryAssetScope.seriesShared,
              remoteFileId: 'file-$ext-$workId',
            ),
          );
        }
      }
      final c = h.createController(const WorkId.trusted('here'));
      final data = (await c.load())!;
      expect(data.visibleScanCount, fold ? 1 : 2);
      expect(
        data.cdVariants.map((v) => v.id),
        unorderedEquals(['flac-here', if (!fold) 'flac-other']),
      );
      expect(
        data.extraEpisodes.map((ep) => ep.id),
        unorderedEquals(['episode-here', if (!fold) 'episode-other']),
      );
      expect(data.editableSupplementaryItems, hasLength(9));
      if (!fold) {
        expect(
          data.variantsForEpisode('episode-other').single.remoteFileId,
          'file-mkv-other',
        );
      }
    });
  }
}
