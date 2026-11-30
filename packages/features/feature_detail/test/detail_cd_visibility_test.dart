import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final platform in [
    KonataPlatform.windows,
    KonataPlatform.androidPhone,
    KonataPlatform.androidTablet,
  ]) {
    test('CD展示过滤本作及共享CUE，保留索引与可播放音轨：$platform', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      await repo.upsertMediaSource(
        const MediaSource(
          id: 'fixture',
          kind: MediaSourceKind.local,
          label: '测试',
          location: 'D:/AuditOnly',
        ),
      );
      await repo.upsertSeriesGroup(
        SeriesGroup(
          id: 'series',
          title: '合成系列',
          createdAt: DateTime.utc(2025),
          updatedAt: DateTime.utc(2025),
        ),
      );
      for (final (id, season) in [('a', 1), ('b', 2)]) {
        await repo.upsertWork(
          Work(
            id: id,
            title: id,
            seriesId: 'series',
            seriesOrder: season,
            tmdbId: 90001,
            tmdbMediaType: TmdbMediaType.tv,
            matchedSeason: season,
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
      }
      for (final (owner, name) in [
        ('a', '01.cue'),
        ('a', '02.FLAC'),
        ('a', '03.mp3'),
        ('b', '04.CUE'),
        ('b', '05.wav'),
      ]) {
        await repo.upsertMediaVariant(
          MediaVariant(
            id: '$owner-$name',
            workId: owner,
            sourceId: 'fixture',
            relativePath: '$owner/CD/$name',
            fileName: name,
            fileSize: 1024,
            assetKind: AssetKind.cdAlbum,
            assetScope: SupplementaryAssetScope.seriesShared,
          ),
        );
      }
      final controller = h.createController(
        const WorkId.trusted('a'),
        platform: platform,
      );
      final bundle = (await controller.load())!;
      expect(bundle.cdVariants.map((v) => v.id), [
        'a-02.FLAC',
        'a-03.mp3',
        'b-05.wav',
      ]);
      expect(bundle.variants.map((v) => v.id), contains('a-01.cue'));
      expect(
        bundle.editableSupplementaryItems.map((v) => v.variant.id),
        containsAll(['a-01.cue', 'b-04.CUE']),
      );
      expect(
        (await repo.getVariantsByWork('a')).map((v) => v.id),
        contains('a-01.cue'),
      );
      expect(
        (await repo.getVariantsByWork('b')).map((v) => v.id),
        contains('b-04.CUE'),
      );
      await controller.playCdAlbum(
        variantId: const VariantId.trusted('b-05.wav'),
      );
      expect(h.navigator.audioPlayerCalls.single.workId.value, 'b');
    });
  }

  test('只有CUE时不产生可见CD卡片，仍保留文件索引', () async {
    final h = await DetailTestHarness.create();
    final repo = h.repository;
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'fixture',
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/AuditOnly',
      ),
    );
    await repo.upsertWork(const Work(id: 'a', title: '合成专辑'));
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'cue-only',
        workId: 'a',
        sourceId: 'fixture',
        relativePath: 'CD/album.CuE',
        fileName: 'album.CuE',
        fileSize: 1024,
        assetKind: AssetKind.cdAlbum,
      ),
    );
    final controller = h.createController(const WorkId.trusted('a'));
    final bundle = (await controller.load())!;
    expect(bundle.cdVariants, isEmpty);
    expect(bundle.variants.single.id, 'cue-only');
    expect((await repo.getVariantsByWork('a')).single.id, 'cue-only');
  });
}
