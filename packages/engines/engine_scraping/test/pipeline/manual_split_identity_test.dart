import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/controlled_scan_gateway.dart';
import '../support/test_helpers.dart';

void main() {
  const root = '星之旅 (2025) {tmdb-123456}';
  const source = MediaSource(
    id: 'source',
    kind: MediaSourceKind.webdav,
    label: '动画',
    location: 'https://example.invalid/dav',
  );
  const manual = Work(
    id: 'locked',
    title: '星之旅 · 合辑版',
    isManualLocked: true,
    metadataLocked: true,
    scrapeStatus: ScrapeStatus.matched,
  );
  const tv = Work(
    id: 'tv',
    title: '星之旅',
    tmdbId: 123456,
    tmdbMediaType: TmdbMediaType.tv,
    scrapeStatus: ScrapeStatus.matched,
  );

  test('分组合辑改名后复用原手动作品和分集，不因缺少在线编号重建作品', () async {
    final db = openTestScrapeDatabase();
    addTearDown(db.bundle.close);
    final repo = db.repository;
    await repo.upsertMediaSource(source);
    final listing = <String, List<RemoteEntry>>{
      root: [const RemoteEntry(name: 'Movie Edition', relativePath: '$root/Movie Edition', isDirectory: true)],
      '$root/Movie Edition': [],
    };
    final links = <String, String>{};
    for (final work in [tv, manual]) {
      await repo.upsertWork(work);
      final cut = work == manual;
      final dir = cut ? '$root/Movie Edition' : root;
      for (int i = 1; i <= (cut ? 4 : 12); i++) {
        final n = i.toString().padLeft(2, '0');
        final name = cut
            ? '[A-Raws] Star Trip Movie Edition - $n (BD 1920x1080 x265).mkv'
            : '[A-Raws] Star Trip - $n (BD 1920x1080).mkv';
        final path = '$dir/$name';
        final episode = Episode(
          id: '${work.id}-$n',
          workId: work.id,
          seasonNumber: 1,
          episodeNumber: cut ? 3 * i - 2 : i,
          episodeNumberEnd: cut ? 3 * i : null,
        );
        await repo.upsertEpisode(episode);
        await repo.upsertMediaVariant(
          MediaVariant(
            id: 'file-${episode.id}',
            workId: work.id,
            sourceId: source.id,
            episodeId: episode.id,
            fileName: name,
            relativePath: path,
            fileSize: 980000000,
            mappingLocked: cut,
          ),
        );
        listing[dir]!.add(RemoteEntry(name: name, relativePath: path, isDirectory: false, size: 980000000));
        links[path] = episode.id;
      }
    }
    for (int round = 0; round < 2; round++) {
      final gateway = ControlledScanGateway()..entered.complete('');
      gateway.again = (path) async => listing[path]!;
      final pipeline = offlineScanPipeline(repo, gateway);
      final stats = await pipeline.scanAndScrapeSource(source, scanRootsOverride: const [root]);
      expect(stats.phase, ScrapePhase.completed);
      expect(stats.performance?.failures, 0);
      expect(stats.matchedWorks, 2);
      expect(stats.reviewWorks + stats.unmatchedWorks, 0);
      expect((await repo.getAllWorks()).map((w) => w.id), unorderedEquals([tv.id, manual.id]));
      final variants = await repo.getVariantsBySource(source.id);
      expect({for (final v in variants) v.relativePath: v.episodeId}, links);
      expect(variants.where((v) => v.workId == manual.id && v.mappingLocked), hasLength(4));
      final episodes = await repo.getEpisodesByWork(manual.id);
      expect(
        episodes.map((e) => (e.episodeNumber, e.episodeNumberEnd)),
        unorderedEquals([(1, 3), (4, 6), (7, 9), (10, 12)]),
      );
    }
  });

  test('重扫时目标标识冲突也不能将已锁定的分集跨作品转移', () async {
    final db = openTestScrapeDatabase();
    addTearDown(db.bundle.close);
    final repo = db.repository;
    await repo.upsertMediaSource(source);
    await repo.upsertWork(manual);
    await repo.upsertWork(tv);
    await repo.upsertEpisode(
      const Episode(id: 'locked-ep', workId: 'locked', seasonNumber: 1, episodeNumber: 1, episodeNumberEnd: 3),
    );
    const file = MediaVariant(
      id: 'file',
      sourceId: 'source',
      workId: 'locked',
      episodeId: 'locked-ep',
      relativePath: '$root/01.mkv',
      fileName: '01.mkv',
      fileSize: 100,
      mappingLocked: true,
    );
    await repo.upsertMediaVariant(file);
    final persisted = (await repo.getVariantsBySource(source.id)).single;
    final index = ScanVariantIndex([persisted]);
    const folder = GroupedWorkFolder(folderRelativePath: root, folderName: root, cleanTitle: '星之旅', variants: [file]);
    await expectLater(
      ScrapeWorkPersister(
        repo,
      ).syncEpisodesAndVariants(work: tv, folder: folder, tmdbEpisodes: const [], scanIndex: index),
      throwsA(isA<ScrapeWorkConflict>()),
    );
    expect(persisted.hasSameScanIdentity(await repo.findVariantById(file.id)), true);
    expect(await repo.getEpisodesByWork(tv.id), isEmpty);
  });

  test('手动作品只接回同源且归属明确的视频，不占用兄弟分组或未拆分父目录', () async {
    final db = openTestScrapeDatabase();
    addTearDown(db.bundle.close);
    final persister = ScrapeWorkPersister(db.repository);
    const path = '$root/01.mkv';
    const file = MediaVariant(
      id: 'file',
      workId: 'new',
      sourceId: 'source',
      relativePath: path,
      fileName: '01.mkv',
      fileSize: 100,
    );
    Future<Work?> resolve(Work owner, {bool excluded = false, bool conflict = false, bool assetOnly = false}) {
      final group = GroupedWorkFolder(
        folderRelativePath: '$root::movie',
        folderName: '合辑',
        cleanTitle: '星之旅',
        physicalRootFolder: root,
        isSplitCluster: true,
        variants: [
          if (assetOnly) file.copyWith(assetKind: AssetKind.cdAlbum) else file,
          if (conflict) file.copyWith(relativePath: '$root/02.mkv'),
        ],
      );
      return persister.findExistingWorkForFolder(
        source.id,
        group,
        workIdByRelPath: {path: owner.id, '$root/02.mkv': tv.id},
        worksById: {owner.id: owner, tv.id: tv},
        excludedSplitWorkIds: {if (excluded) owner.id},
      );
    }

    expect((await resolve(manual))?.id, manual.id);
    expect(await resolve(manual, excluded: true), isNull);
    expect(await resolve(manual, conflict: true), isNull);
    expect(await resolve(manual, assetOnly: true), isNull);
    expect(await resolve(manual.copyWith(isManualLocked: false)), isNull);
    expect(
      await resolve(
        Work(
          id: ScrapeWorkPersister.deterministicId('source::$root'),
          title: manual.title,
          isManualLocked: true,
          scrapeStatus: ScrapeStatus.matched,
        ),
      ),
      isNull,
    );
  });
}
