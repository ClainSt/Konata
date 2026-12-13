import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/src/state/detail_bundle_loader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  test('长篇切季保留当季正片、跨季特典版本、编辑归属与原作进度', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final library = db.library;
    final repo = StorageScrapeRepository(db);
    const src = SourceId.trusted('s');
    const group = SeriesGroupId.trusted('series');
    library.mediaSources.upsert(
      const MediaSourceRecord(
        id: src,
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/测试',
      ),
    );
    library.seriesGroups.upsert(
      const SeriesGroupRecord(id: group, title: '长篇'),
    );
    const seasons = 10;
    const total = 120;
    library.engine.runTransaction((tx) {
      for (var i = 1; i <= seasons; i++) {
        final work = WorkId('s$i');
        library.works.upsertInTx(
          tx,
          WorkRecord(
            id: work,
            title: '第$i季',
            seriesId: group,
            seriesOrder: i,
            tmdbMediaType: TmdbMediaType.tv,
            tmdbId: 91,
            matchedSeason: i,
          ),
        );
        for (var j = 0; j <= total; j++) {
          final episode = EpisodeId('s$i-e$j');
          library.episodes.upsertInTx(
            tx,
            EpisodeRecord(
              id: episode,
              workId: work,
              seasonNumber: i,
              episodeNumber: j,
              category: j == 0 ? EpisodeCategory.extra : EpisodeCategory.main,
              title: '章节$j',
            ),
          );
          for (var version = 1; version <= 2; version++) {
            final id = 's$i-e$j-v$version';
            library.mediaVariants.upsertInTx(
              tx,
              MediaVariantRecord(
                id: VariantId(id),
                sourceId: src,
                workId: work,
                episodeId: episode,
                fileName: '$id.mkv',
                relativePath: '$i/$id.mkv',
                fileSize: 100,
                assetKind: AssetKind.video,
                externalSubtitles: ['$id.ass', '$id.srt'],
                assetScope: j == 0 && i.isEven
                    ? SupplementaryAssetScope.seriesShared
                    : SupplementaryAssetScope.workExclusive,
              ),
            );
          }
        }
        for (final kind in [AssetKind.cdAlbum, AssetKind.scanGallery]) {
          final id = 's$i-${kind.name}';
          library.mediaVariants.upsertInTx(
            tx,
            MediaVariantRecord(
              id: VariantId(id),
              sourceId: src,
              workId: work,
              episodeId: EpisodeId('s$i-e1'),
              fileName: '$id.flac',
              relativePath: '$i/$id.flac',
              fileSize: 80,
              assetKind: kind,
              assetScope: SupplementaryAssetScope.seriesShared,
            ),
          );
        }
      }
    });
    db.userState.engine.runTransaction((tx) {
      for (var i = 1; i <= seasons; i++) {
        for (var j = 0; j <= total; j++) {
          db.userState.playbackRecords.upsertInTx(
            tx,
            PlaybackRecordEntity(
              id: 'r$i-$j',
              workId: WorkId('s$i'),
              episodeId: EpisodeId('s$i-e$j'),
              variantId: VariantId('s$i-e$j-v1'),
              playedAtMs: i * 1000 + j,
              positionSeconds: i + j,
            ),
          );
        }
      }
    });
    for (var i = 1; i <= 1000; i++) {
      db.cache.artworkNegativeCache.upsert(
        ArtworkNegativeCacheRecord(
          workId: WorkId('s$i'),
          slot: ArtworkSlot.logo,
          probedSourceMask: i,
          negativeUntilMs: 10000 + i,
          updatedAtMs: 10,
        ),
      );
    }

    final samples = <int>[];
    for (var i = 0; i <= 5; i++) {
      final timer = Stopwatch()..start();
      final bundle = (await DetailBundleLoader.loadBundle(
        workId: const WorkId.trusted('s1'),
        repository: repo,
        platform: KonataPlatform.windows,
        detailTabs: const [],
        detailActions: const [],
        isCancelled: () => false,
      ))!;
      if (i > 0) samples.add(timer.elapsedMicroseconds);
      expect(
        bundle.seriesMembers.map((w) => w.logoNegativeMask),
        List.generate(10, (n) => n + 1),
      );
      expect(bundle.episodes, hasLength(126));
      expect(
        bundle.episodes.take(total).map((ep) => ep.id),
        List.generate(total, (j) => 's1-e${j + 1}'),
      );
      expect(bundle.latestPlayback?.id, 'r1-120');
      expect(bundle.playbackByEpisodeId, hasLength(126));
      expect(bundle.playbackByEpisodeId['s2-e0']?.id, 'r2-0');
      expect(bundle.playbackByEpisodeId.containsKey('s3-e0'), isFalse);
      expect(bundle.variantsByEpisodeId['s10-e0']!.map((v) => v.id), [
        's10-e0-v1',
        's10-e0-v2',
      ]);
      expect(bundle.variantsByEpisodeId['s10-e0']!.last.externalSubtitles, [
        's10-e0-v2.ass',
        's10-e0-v2.srt',
      ]);
      expect(bundle.cdVariants, hasLength(10));
      expect(bundle.cdVariants.first.workId, 's1');
      expect(bundle.editableSupplementaryItems, hasLength(40));
      for (final item in bundle.editableSupplementaryItems) {
        expect(item.episode?.workId, item.ownerWorkId);
      }
    }
    stdout.writeln('跨季详情 10 季 1200 集耗时（微秒）$samples');
  });
}
