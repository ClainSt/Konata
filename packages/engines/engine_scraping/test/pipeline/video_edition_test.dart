import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/controlled_scan_gateway.dart';
import '../support/test_helpers.dart';

void main() {
  const dir = '动画 (2026) {tmdb-1234}';
  const source = MediaSource(id: 's', label: '测试', kind: MediaSourceKind.webdav, location: 'https://fixture.invalid');
  const normal = '[ReinForce] Show 04 (BDRip 1920x1080 x264 FLAC).mkv';
  const copy = '[ReinForce] Show 04 (BDRip 1920x1080 x264 FLAC) (1).mkv';
  const short = '[AI-Raws] Show 小噺 #04 (BD HEVC 1920x1080 FLAC).mkv';
  RemoteEntry file(String name, {int size = 200}) =>
      RemoteEntry(name: name, relativePath: '$dir/$name', isDirectory: false, size: size);

  test('同名同大小副本不重复计数，独立压制组、不同大小和独立编号仍保留', () async {
    final gateway = ControlledScanGateway();
    final second = normal.replaceFirst('ReinForce', 'AI-Raws');
    gateway.reply.complete([
      file(copy),
      file(normal),
      file(second),
      file('Anime (1).mkv'),
      file('Anime.mkv', size: 400),
    ]);
    final result = await const DirectoryScanner().scan(gateway, scanRoots: const [dir]);
    expect(result.files.map((f) => f.fileName), unorderedEquals([normal, second, 'Anime (1).mkv', 'Anime.mkv']));
    expect(result.ignoredCopies.single.fileName, copy);
    expect(result.folderVideoCounts[dir], 4);
    expect(BdripParser.parseFileName(short).category, EpisodeCategory.extra);
    expect(BdripParser.parseFileName(copy).episode, 4);
    expect(BdripParser.parseFileName('Show 04 (1) (2).mkv').episode, 4);
    expect(BdripParser.parseFileName('Show (3) (2).mkv').episode, 3);
    for (final suffix in [' (2)', ' （3）', ' - 副本', ' - Copy', ' - Copy (2)']) {
      expect(VideoCopies.originalPath(normal.replaceFirst('.mkv', '$suffix.mkv')), normal);
    }
    expect(
      VideoCopies.find([file(copy, size: 0), file(normal, size: 0)], path: (e) => e.relativePath, size: (e) => e.size),
      isEmpty,
    );
    expect(VideoCopies.find([file(copy)], path: (e) => e.relativePath, size: (e) => e.size), isEmpty);
    final nested = copy.replaceFirst('.mkv', ' (2).mkv');
    expect(VideoCopies.find([nested, normal], path: (n) => n, size: (_) => 200), {nested});
    expect(VideoCopies.find([nested, normal, copy], path: (n) => n, size: (n) => n == copy ? 201 : 200), isEmpty);
    for (final names in [
      [normal, copy, nested],
      [nested, copy, normal],
    ]) {
      final pairs = VideoCopies.pairs(names, path: (name) => name, size: (_) => 200);
      expect(pairs, {copy: normal, nested: normal});
    }
    expect(BdripParser.parseFileName('Show (1).mkv').episode, 1);
    for (final name in ['04', 'Show - 04', 'Show 04 [ABCDEF12]', 'Show 04 (BD 10bit)', 'Show - 04v2']) {
      expect(BdripParser.parseFileName('$name (1).mkv').episode, 4, reason: name);
    }
    final range = BdripParser.parseFileName('Show - 04-05 (1).mkv');
    expect((range.episode, range.episodeEnd), (4, 5));
    expect(BdripParser.parseFileName('Show S01E04 (2).mkv').episode, 4);
    MediaVariant variant(String id, String sourceId, String name) => MediaVariant(
      id: id,
      workId: 'w',
      sourceId: sourceId,
      relativePath: '$dir/$name',
      fileName: name,
      fileSize: 200,
    );
    expect(
      MediaVariant.distinctVersions([
        variant('x', 's', normal),
        variant('y', 's', copy),
        variant('z', 'other', copy),
      ]).map((v) => v.id),
      ['x', 'z'],
    );
  });
  test('换版完成后旧版重新出现，新的主键不覆盖原有进度绑定', () async {
    final db = openTestScrapeDatabase();
    addTearDown(db.bundle.close);
    final repo = db.repository;
    await repo.upsertMediaSource(source);
    await repo.upsertWork(
      const Work(id: 'w', title: '动画', tmdbId: 1234, matchedSeason: 1, scrapeStatus: ScrapeStatus.matched),
    );
    await repo.upsertEpisode(const Episode(id: 'e', workId: 'w', seasonNumber: 1, episodeNumber: 4));
    const previous = '[LoliHouse] Show S01E04 [WebRip 1080p HEVC-10bit].mkv';
    final originalId = ScrapeWorkPersister.deterministicId('s::$dir/$previous');
    await repo.upsertMediaVariant(
      MediaVariant(
        id: originalId,
        workId: 'w',
        episodeId: 'e',
        sourceId: 's',
        relativePath: '$dir/$normal',
        fileName: normal,
        fileSize: 200,
      ),
    );
    final gateway = ControlledScanGateway();
    gateway.reply.complete([file(normal), file(previous, size: 100), file(copy)]);
    final result = await offlineScanPipeline(repo, gateway).syncSingleWorkDirectory('w', allowRemoval: false);
    expect(result.changed, isTrue);
    final saved = await repo.getVariantsByWork('w');
    expect(saved.map((v) => v.fileName), unorderedEquals([normal, previous]));
    expect(saved.singleWhere((v) => v.id == originalId).fileName, normal);
    expect(saved.map((v) => v.episodeId), everyElement('e'));
  });

  test('旧库十二集的同名副本清理后，核对原件不熔断，不漏掉另一个版本', () async {
    final g = ControlledScanGateway();
    final listing = [
      for (var n = 1; n <= 12; n++)
        RemoteEntry(relativePath: '动画/$n.mkv', name: '$n.mkv', isDirectory: false, size: 100),
    ];
    g.reply.complete(listing);
    g.again = (_) async => listing;
    final known = {
      for (var n = 1; n <= 12; n++) ...{'动画/$n.mkv': 100, '动画/$n (1).mkv': 100},
      '动画/2 (2).mkv': 200,
      '动画/12 (3).mkv': 0,
    };
    final db = openTestScrapeDatabase();
    addTearDown(db.bundle.close);
    final repo = db.repository;
    await repo.upsertMediaSource(source);
    await repo.upsertWork(const Work(id: 'w', title: '测试动画'));
    for (final entry in known.entries) {
      await repo.upsertMediaVariant(
        MediaVariant(
          id: entry.key,
          workId: 'w',
          sourceId: source.id,
          relativePath: entry.key,
          fileName: entry.key.split('/').last,
          fileSize: entry.value,
        ),
      );
    }
    final indexed = (await repo.videoFilesForHealth(source.id)).files;
    expect(indexed, hasLength(14));
    final r = await SourceHealthBaseline.verifyVideos(
      g,
      MediaSourceKind.local,
      indexed,
      isCancelled: () => false,
      onProgress: (_, _) {},
    );
    expect(r!.total, 14);
    expect(r.issues, {'动画/2 (2).mkv': SourceVideoIssue.notListed, '动画/12 (3).mkv': SourceVideoIssue.notListed});
    expect(known, hasLength(26));
    expect(await repo.getVariantsByWork('w'), hasLength(26));
    final v = (await repo.findVariantById('动画/1 (1).mkv'))!;
    await repo.upsertMediaVariant(v.copyWith(mappingLocked: true));
    await repo.upsertWork(const Work(id: 'other', title: '其他动画'));
    final separate = (await repo.findVariantById('动画/2 (1).mkv'))!;
    await repo.upsertMediaVariant(separate.copyWith(workId: 'other'));
    await repo.addIgnoredFolder(source.id, '动画/3.mkv');
    final checked = (await repo.videoFilesForHealth(source.id)).files;
    expect(checked, hasLength(16));
    expect(checked.keys, containsAll([v.relativePath, separate.relativePath, '动画/3 (1).mkv']));
    expect(checked.keys, isNot(contains('动画/3.mkv')));
  });

  for (final mode in [
    '副本仍在',
    '仅清理副本',
    '重扫已清理',
    '清理副本并换第五集',
    '只剩副本',
    '重扫只剩副本',
    '多份清理后只剩副本',
    '重扫多份清理后只剩副本',
    '多份并存只剩副本',
    '重扫多份并存只剩副本',
  ]) {
    test('旧库已收录同一集的副本仍能追更新集，保留原绑定 $mode', () async {
      final db = openTestScrapeDatabase();
      addTearDown(db.bundle.close);
      final repo = db.repository;
      await repo.upsertMediaSource(source);
      await repo.upsertWork(
        const Work(id: 'w', title: '动画', tmdbId: 1234, matchedSeason: 1, scrapeStatus: ScrapeStatus.matched),
      );
      await repo.upsertEpisode(const Episode(id: 'e', workId: 'w', seasonNumber: 1, episodeNumber: 4));
      final sibling = copy.replaceFirst(' (1).mkv', ' (2).mkv');
      final multiple = mode.contains('多份');
      for (final name in [normal, copy, if (multiple) sibling]) {
        await repo.upsertMediaVariant(
          MediaVariant(
            id: name == sibling
                ? 'sibling'
                : name == copy
                ? 'copy'
                : 'original',
            workId: 'w',
            episodeId: 'e',
            sourceId: source.id,
            relativePath: '$dir/$name',
            fileName: name,
            fileSize: 200,
          ),
        );
      }
      final next = normal.replaceFirst('04', '05');
      if (mode == '清理副本并换第五集') {
        final oldName = next.replaceFirst('ReinForce', 'AI-Raws');
        await repo.upsertEpisode(const Episode(id: 'e5', workId: 'w', seasonNumber: 1, episodeNumber: 5));
        await repo.upsertMediaVariant(
          MediaVariant(
            id: 'v5',
            workId: 'w',
            episodeId: 'e5',
            sourceId: source.id,
            relativePath: '$dir/$oldName',
            fileName: oldName,
            fileSize: 150,
          ),
        );
      }
      final gateway = ControlledScanGateway();
      final copyOnly = mode.endsWith('只剩副本');
      final listing = [
        if (mode == '副本仍在' || copyOnly) file(copy),
        if (!copyOnly) file(normal),
        if (mode.contains('多份并存')) file(sibling),
        file(next),
      ];
      gateway.reply.complete(listing);
      gateway.again = (_) async => listing;
      if (copyOnly) {
        final (:files, :copies) = await repo.videoFilesForHealth(source.id);
        expect(copies['$dir/$copy'], (original: '$dir/$normal', size: 200));
        final checked = await SourceHealthBaseline.verifyVideos(
          gateway,
          MediaSourceKind.local,
          files,
          copies: copies,
          isCancelled: () => false,
          onProgress: (_, _) {},
        );
        expect(checked?.issues, isEmpty);
        expect(checked?.verifiedCopies, 1);
      }
      if (mode.startsWith('重扫')) {
        final pipeline = ScrapePipeline(
          repository: repo,
          gatewayBuilder: (_) async => gateway,
          computeWorker: const ScrapeComputeWorker(useIsolate: false),
          tmdbService: TmdbService(
            httpClient: TmdbHttpClient(
              config: const TmdbNetworkConfig(credential: 'fixture'),
              scheduler: PriorityHttpScheduler(),
              httpClient: MockClient(
                (request) async => jsonResponse({
                  'id': 1234,
                  'name': '动画',
                  'episodes': [
                    for (final n in [4, 5]) {'episode_number': n, 'season_number': 1, 'name': '第$n集'},
                  ],
                }),
              ),
            ),
          ),
        );
        final progress = await pipeline.scanAndScrapeSource(source, scanRootsOverride: [dir]);
        expect(progress.phase, ScrapePhase.completed);
        expect(pipeline.missingFiles, isEmpty);
      } else {
        final result = await offlineScanPipeline(repo, gateway).syncSingleWorkDirectory('w', allowRemoval: false);
        expect(result.changed, isTrue);
        expect(result.skippedDueToError, isFalse);
      }
      final saved = await repo.getVariantsByWork('w');
      expect(saved.singleWhere((v) => v.id == 'copy').episodeId, 'e');
      expect(saved.singleWhere((v) => v.id == 'original').episodeId, 'e');
      expect(saved, hasLength(multiple ? 4 : 3));
      if (mode == '清理副本并换第五集') {
        final fifth = saved.singleWhere((v) => v.id == 'v5');
        expect(fifth.fileName, next);
        expect(fifth.episodeId, 'e5');
      }
      expect(MediaVariant.distinctVersions(saved).map((v) => v.fileName), unorderedEquals([normal, next]));
    });
  }
  for (final mode in [
    '换版',
    '换版加特典',
    '换版加新集',
    '换版加新集回滚',
    '其他作品新集',
    '其他作品特典',
    '新集重复编号',
    '旧版重现',
    '多版本',
    '更改集数',
    '人工锁定',
    '复查时文件变化',
    '换季',
    '合集',
    '文件作品冲突',
    '复查时锁定',
    '复查时其他作品抢占',
  ]) {
    test('后台刷新保护原分集主键和断点 $mode', () async {
      final db = openTestScrapeDatabase();
      addTearDown(db.bundle.close);
      final repo = db.repository;
      await repo.upsertMediaSource(source);
      await repo.upsertWork(
        const Work(id: 'w', title: '动画', tmdbId: 1234, matchedSeason: 1, scrapeStatus: ScrapeStatus.matched),
      );
      await repo.upsertEpisode(const Episode(id: 'e', workId: 'w', seasonNumber: 1, episodeNumber: 4));
      const oldName = '[LoliHouse] Show S01E04 [WebRip 1080p HEVC-10bit].mkv';
      final old = MediaVariant(
        id: 'v',
        workId: 'w',
        sourceId: 's',
        episodeId: 'e',
        relativePath: '$dir/$oldName',
        fileName: oldName,
        fileSize: 100,
        mappingLocked: mode == '人工锁定',
        remoteFileId: 'old',
        externalSubtitles: const ['old.ass'],
      );
      await repo.upsertMediaVariant(old);
      await repo.recordPlayback(
        PlaybackRecord(
          id: 'record',
          workId: 'w',
          episodeId: 'e',
          variantId: 'v',
          episodeNumber: 4,
          seasonNumber: 1,
          episodeTitle: '原集名',
          sourceType: MediaSourceKind.webdav,
          playedAt: DateTime.utc(2026),
          positionSeconds: 248,
          durationSeconds: 1200,
        ),
      );
      final gateway = ControlledScanGateway();
      final entries = [
        file(switch (mode) {
          '更改集数' => normal.replaceFirst('04', '03'),
          '换季' => normal.replaceFirst('04', 'S02E04'),
          '文件作品冲突' => normal.replaceFirst('Show', 'Show {tmdb-9999}'),
          '合集' => normal.replaceFirst('04', 'S01E04-E05'),
          _ => normal,
        }),
        if (mode.startsWith('换版')) file(copy),
        if (mode == '换版加特典') file(short),
        if (mode == '其他作品特典') file(short.replaceFirst('Show', 'Show {tmdb-9999}')),
        if (mode.startsWith('换版加新集') || mode == '新集重复编号') file(normal.replaceFirst('04', '05')),
        if (mode == '新集重复编号') file(normal.replaceFirst('04', '05').replaceFirst('ReinForce', 'AI-Raws')),
        if (mode == '其他作品新集') file(normal.replaceFirst('Show 04', 'Other 05')),
        if (mode == '多版本') file(normal.replaceFirst('ReinForce', 'AI-Raws')),
      ];
      gateway.reply.complete(entries);
      var changedDuringScan = false;
      gateway.again = (_) async {
        if (!changedDuringScan) {
          changedDuringScan = true;
          if (mode == '复查时锁定') await repo.upsertMediaVariant(old.copyWith(mappingLocked: true));
          if (mode == '复查时其他作品抢占') {
            await repo.upsertWork(const Work(id: 'other', title: '其他作品'));
            await repo.upsertMediaVariant(
              MediaVariant(
                id: 'occupied',
                workId: 'other',
                sourceId: source.id,
                relativePath: '$dir/$normal',
                fileName: normal,
                fileSize: 200,
              ),
            );
          }
        }
        return mode == '复查时文件变化'
            ? [file(normal, size: 500)]
            : [...entries, if (mode == '旧版重现') file(oldName, size: 100)];
      };
      if (mode == '换版加新集回滚') {
        db.bundle.library.engine.execute(
          "CREATE TRIGGER fail_new BEFORE INSERT ON media_variants WHEN NEW.file_name LIKE '%05%' "
          "BEGIN SELECT RAISE(ABORT, '模拟入库失败'); END;",
        );
      }
      final pipeline = offlineScanPipeline(repo, gateway);
      final result = await pipeline.syncSingleWorkDirectory('w', allowRemoval: false);
      final saved = await repo.getVariantsByWork('w');
      final stored = saved.singleWhere((v) => v.id == 'v');
      final appended = mode == '换版加特典' || mode == '换版加新集';
      expect(result.changed, mode == '换版' || appended);
      expect(saved, hasLength(appended ? 2 : 1));
      if (appended) {
        expect(result.skippedDueToError, isFalse);
        final newFile = saved.singleWhere((v) => v.id != 'v');
        expect(newFile.fileName, mode == '换版加特典' ? short : normal.replaceFirst('04', '05'));
        expect(newFile.episodeId, isNot('e'));
        final ep = (await repo.getEpisodesByWork('w')).singleWhere((e) => e.id == newFile.episodeId);
        expect(ep.category, mode == '换版加特典' ? EpisodeCategory.extra : EpisodeCategory.main);
        if (mode == '换版加新集') expect(ep.episodeNumber, 5);
      }
      if (mode == '换版加新集回滚') {
        expect(result.skippedDueToError, isTrue);
        expect(await repo.getEpisodesByWork('w'), hasLength(1));
      }
      if (mode == '换版' || appended) {
        expect(stored.id, 'v');
        expect(stored.fileName, normal);
        expect(stored.releaseGroup, 'ReinForce');
        expect(stored.externalSubtitles, isEmpty);
        expect(stored.remoteFileId, isNull);
      } else {
        final expected = mode == '复查时锁定' ? old.copyWith(mappingLocked: true) : old;
        expect(expected.hasSameScanIdentity(stored), isTrue);
      }
      expect(stored.episodeId, 'e');
      final history = (await repo.getPlaybacksByWork('w')).single;
      expect(history.variantId, stored.id);
      expect(history.episodeId, stored.episodeId);
      expect(history.positionSeconds, 248);
    });
  }
}
