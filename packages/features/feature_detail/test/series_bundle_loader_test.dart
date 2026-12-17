import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/src/state/detail_bundle_loader.dart';
import 'package:feature_detail/src/state/detail_supplementary_view_data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  group('系列横图按作品隔离', () {
    const first = Work(
      id: 'flcl',
      title: '特别的她',
      year: 2000,
      tmdbId: 5895,
      tmdbMediaType: TmdbMediaType.tv,
      seriesId: 'flcl-all',
      matchedSeason: 1,
      backdropPath: '/show.jpg',
    );
    const sequel = Work(
      id: 'sequel',
      title: 'FLCL: Grunge',
      year: 2023,
      tmdbId: 5895,
      tmdbMediaType: TmdbMediaType.tv,
      seriesId: 'flcl-all',
      matchedSeason: 4,
      backdropPath: '/show.jpg',
    );
    const stills = [
      Episode(id: 'other', workId: 'sequel', seasonNumber: 4, episodeNumber: 1, stillPath: '/wrong.jpg'),
      Episode(id: 'sp', workId: 'flcl', seasonNumber: 0, category: EpisodeCategory.extra, stillPath: '/extra.jpg'),
      Episode(id: 'ep2', workId: 'flcl', seasonNumber: 1, episodeNumber: 2, stillPath: '/second.jpg'),
      Episode(id: 'ep1', workId: 'flcl', seasonNumber: 1, episodeNumber: 1, stillPath: '/first.jpg'),
    ];
    WorkDetailBundle bundle(Work current, {Work sibling = sequel, List<Episode> episodes = stills}) => WorkDetailBundle(
      work: current,
      seriesMembers: [current, sibling],
      episodes: episodes,
      sourcesById: const {},
      variants: const [],
      latestPlayback: null,
    );

    test('整剧横图跨季重复时仅用本作正片的首张有效远程剧照', () {
      final data = bundle(first);
      expect(data.effectiveHeroBackdropPath, '/first.jpg');
      expect(data.effectiveHeroBackdropOwnerId, first.id);
      expect(data.effectiveHeroBackdrop?.isShared, isFalse);
      expect(data.work.backdropPath, '/show.jpg');
      expect(bundle(sequel, sibling: first).effectiveHeroBackdropPath, '/wrong.jpg');
      expect(
        bundle(first, sibling: sequel.copyWith(matchedSeason: 1, title: '特别的她 第二季')).effectiveHeroBackdropPath,
        '/first.jpg',
      );
    });

    test('缺失本季素材时回退海报，不从续作借图', () {
      expect(bundle(first, episodes: stills.take(2).toList()).effectiveHeroBackdrop, isNull);
      expect(bundle(first.copyWith(backdropPath: ''), episodes: const []).effectiveHeroBackdrop, isNull);
      expect(bundle(first.copyWith(backdropPath: '', backdropLocked: true)).effectiveHeroBackdrop, isNull);
    });

    test('保留独立横图、手动选图与本地素材', () {
      expect(bundle(first.copyWith(backdropPath: '/own.jpg')).effectiveHeroBackdropPath, '/own.jpg');
      expect(bundle(first.copyWith(backdropLocked: true)).effectiveHeroBackdropPath, '/show.jpg');
      expect(
        bundle(
          first.copyWith(backdropPath: 'cover://manual'),
          sibling: sequel.copyWith(backdropPath: 'cover://manual'),
        ).effectiveHeroBackdropPath,
        'cover://manual',
      );
    });

    test('竖图跨季重复时回退独立海报，锁定竖图不参与替换', () {
      final current = first.copyWith(portraitBackdropPath: '/shared.jpg', posterPath: '/poster.jpg');
      final other = sequel.copyWith(portraitBackdropPath: '/shared.jpg');
      expect(bundle(current, sibling: other).portraitArtwork, ('', '/poster.jpg'));
      expect(bundle(current.copyWith(portraitBackdropLocked: true), sibling: other).portraitArtwork, (
        '/shared.jpg',
        '/poster.jpg',
      ));
      expect(
        bundle(
          current.copyWith(bangumiPosterPath: '/season.jpg'),
          sibling: other.copyWith(posterPath: '/poster.jpg'),
        ).portraitArtwork,
        ('', '/season.jpg'),
      );
    });

    test('第零季独立作品保留本作正片剧照和存档横图，忽略特典、其他作品及正季剧照', () {
      const special = Work(
        id: 'extra',
        title: '刀剑神域 Extra Edition',
        matchedSeason: 0,
        seriesId: 'flcl-all',
        tmdbMediaType: TmdbMediaType.tv,
        tmdbId: 5895,
        backdropPath: '/show.jpg',
      );
      final members = [first, special, sequel];
      const main = Episode(id: 'main', workId: 'extra', seasonNumber: 0, episodeNumber: 10, stillPath: '/s00e10.jpg');
      const unrelated = [
        Episode(id: 'other', workId: 'flcl', seasonNumber: 0, episodeNumber: 1, stillPath: '/other.jpg'),
        Episode(id: 'sp', workId: 'extra', seasonNumber: 0, category: EpisodeCategory.extra, stillPath: '/bonus.jpg'),
        Episode(id: 'wrong', workId: 'extra', seasonNumber: 1, episodeNumber: 1, stillPath: '/s01e01.jpg'),
      ];
      WorkDetailBundle resolve(Work work, List<Episode> episodes) => WorkDetailBundle(
        work: work,
        seriesMembers: members,
        episodes: episodes,
        sourcesById: const {},
        variants: const [],
        latestPlayback: null,
      );
      final data = resolve(special, [...unrelated, main]);
      expect(data.effectiveHeroBackdropPath, '/s00e10.jpg');
      expect(data.effectiveHeroBackdropOwnerId, special.id);
      expect(resolve(special, unrelated).effectiveHeroBackdropPath, '/show.jpg');
      expect(resolve(special.copyWith(backdropLocked: true), [main]).effectiveHeroBackdropPath, '/show.jpg');
      expect(resolve(special.copyWith(backdropPath: '/own.jpg'), [main]).effectiveHeroBackdropPath, '/own.jpg');
      expect(resolve(special.copyWith(clearBackdropPath: true), unrelated).effectiveHeroBackdrop, isNull);
      expect(resolve(first, [main]).effectiveHeroBackdrop, isNull);
    });

    test('季零特别篇只用同一母剧第一季横图', () {
      final special = sequel.copyWith(matchedSeason: 0, clearBackdropPath: true);
      expect(bundle(special, sibling: first, episodes: const []).effectiveHeroBackdropOwnerId, first.id);
      expect(bundle(special, sibling: first.copyWith(tmdbId: 8), episodes: const []).effectiveHeroBackdrop, isNull);
      const duplicate = Work(
        id: 'third',
        title: '另一部续作',
        seriesId: 'flcl-all',
        matchedSeason: 3,
        backdropPath: 'https://image.tmdb.org/t/p/w780/show.jpg',
      );
      expect(
        SeriesSeasonFormatter.resolveEffectiveHeroBackdrop(work: special, seriesMembers: [special, first, duplicate]),
        isNull,
      );
    });
  });

  test('长篇切季保留当季正片、跨季特典版本、编辑归属与原作进度', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final library = db.library;
    final repo = StorageScrapeRepository(db);
    const src = SourceId.trusted('s');
    const group = SeriesGroupId.trusted('series');
    library.mediaSources.upsert(
      const MediaSourceRecord(id: src, kind: MediaSourceKind.local, label: '测试', location: 'D:/测试'),
    );
    library.seriesGroups.upsert(const SeriesGroupRecord(id: group, title: '长篇'));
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
      expect(bundle.seriesMembers.map((w) => w.logoNegativeMask), List.generate(10, (n) => n + 1));
      expect(bundle.episodes, hasLength(126));
      expect(bundle.episodes.take(total).map((ep) => ep.id), List.generate(total, (j) => 's1-e${j + 1}'));
      expect(bundle.latestPlayback?.id, 'r1-120');
      expect(bundle.playbackByEpisodeId, hasLength(126));
      expect(bundle.playbackByEpisodeId['s2-e0']?.id, 'r2-0');
      expect(bundle.playbackByEpisodeId.containsKey('s3-e0'), isFalse);
      expect(bundle.variantsByEpisodeId['s10-e0']!.map((v) => v.id), ['s10-e0-v1', 's10-e0-v2']);
      expect(bundle.variantsByEpisodeId['s10-e0']!.last.externalSubtitles, ['s10-e0-v2.ass', 's10-e0-v2.srt']);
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
