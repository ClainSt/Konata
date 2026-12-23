import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart' show StorageScrapeRepository;
import 'package:feature_library/feature_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  test('升级旧库只清理错误组名筛选，保留真实组名和年份', () {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final bus = InMemoryDomainEventBus();
    addTearDown(bus.dispose);
    final store = ScopedPrefsStore(db.userState);
    for (final group in ['Vol.6', 'WebRip 1080p HEVC-10bit AAC ASS×2', 'VCB-Studio']) {
      store.write(LibraryFilterPrefs.slice, LibraryPrefsState(yearFilter: 2025, releaseGroupFilter: group));
      final controller = LibraryController(databases: db, scopedPrefs: store, eventBus: bus, autoStart: false);
      final restored = store.read(LibraryFilterPrefs.slice);
      expect(restored.yearFilter, 2025);
      expect(restored.releaseGroupFilter, group == 'VCB-Studio' ? group : null);
      controller.dispose();
    }
  });

  test('仅缓存变化时保留分集与版本，搜索和复核队列同步徽标状态', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final bus = InMemoryDomainEventBus();
    addTearDown(bus.dispose);
    const a = WorkId.trusted('visible');
    const b = WorkId.trusted('review');
    const c = WorkId.trusted('other');
    for (final id in [a, b, c]) {
      db.library.works.upsert(
        WorkRecord(id: id, title: id.value, scrapeStatus: id == b ? ScrapeStatus.needsReview : ScrapeStatus.matched),
      );
    }
    final controller = LibraryController(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      eventBus: bus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.reload();
    controller.setSearchQuery('visible');
    final visible = controller.allVisibleItems;
    final results = controller.displayedItems;
    final review = controller.reviewWorks;
    final other = visible.singleWhere((item) => item.work.id == c.value);
    var notifications = 0;
    controller.addListener(() => notifications++);
    void record(WorkId id, ArtworkSlot slot, int until, int mask) {
      db.cache.artworkNegativeCache.upsert(
        ArtworkNegativeCacheRecord(
          workId: id,
          slot: slot,
          negativeUntilMs: until,
          probedSourceMask: mask,
          updatedAtMs: 1,
        ),
      );
    }

    record(a, ArtworkSlot.poster, 1000, 1);
    await controller.reload();
    expect(controller.allVisibleItems, same(visible));
    expect(controller.displayedItems, same(results));
    expect(controller.reviewWorks, same(review));
    expect(notifications, 1);

    record(a, ArtworkSlot.logo, 1111, 3);
    record(b, ArtworkSlot.logo, 2222, 1);
    await controller.reload();
    final updated = controller.displayedItems.single;
    expect(updated.work.logoNegativeUntil?.millisecondsSinceEpoch, 1111);
    expect(updated.work.logoNegativeMask, 3);
    expect(updated.variants, same(results.single.variants));
    expect(controller.allVisibleItems, contains(same(other)));
    expect(controller.reviewWorks.single.logoNegativeMask, 1);
    expect(controller.reviewWorks.single.logoNegativeUntil?.millisecondsSinceEpoch, 2222);
    expect(controller.reviewWorks.clear, throwsUnsupportedError);
    expect(controller.allVisibleItems.clear, throwsUnsupportedError);

    record(a, ArtworkSlot.logo, 0, 2);
    await controller.reload();
    expect(controller.displayedItems.single.work.logoNegativeUntil, isNull);
    expect(controller.displayedItems.single.work.logoNegativeMask, 2);
    await db.resetCacheDatabase(reopenImmediately: true);
    await controller.reload();
    expect(controller.displayedItems.single.work.logoNegativeMask, 0);
    expect(controller.reviewWorks.single.logoNegativeUntil, isNull);
    expect(controller.reviewWorks.single.logoNegativeMask, 0);
    expect(notifications, 4);

    record(a, ArtworkSlot.logo, 1000, 1);
    final refresh = controller.reload();
    await Future<void>.microtask(
      () => db.library.engine.execute(
        'UPDATE ${WorksSchema.table} SET ${WorksSchema.colTitle} = ? WHERE ${WorksSchema.colId} = ?',
        ['renamed', a.value],
      ),
    );
    await refresh;
    expect(controller.displayedItems, isEmpty);
    controller.setSearchQuery('renamed');
    expect(controller.displayedItems.single.work.logoNegativeMask, 1);
    expect(controller.readFailure, isNull);
  });

  test('另一连接提交后海报墙失效，未提交和回滚不污染当前快照', () async {
    final parent = Directory('.dart_tool/konata_wall_tests').absolute..createSync(recursive: true);
    final dir = parent.createTempSync('reader_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final root = PortableStorageRootService(overrideRootPath: dir.path);
    final db = await KonataDatabaseBundle.openFromStorageRoot(root);
    addTearDown(db.close);
    const id = WorkId.trusted('other-connection');
    db.library.works.upsert(const WorkRecord(id: id, title: '已提交', scrapeStatus: ScrapeStatus.matched));
    final other = LibraryDatabase.openFile(await root.resolveDatabaseFilePath(StoragePathNames.libraryDbFile));
    addTearDown(other.close);
    final bus = InMemoryDomainEventBus();
    addTearDown(bus.dispose);
    final controller = LibraryController(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      eventBus: bus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    await controller.reload();
    final initial = controller.displayedItems;
    expect(initial.single.work.title, '已提交');
    void update() => other.engine.execute(
      'UPDATE ${WorksSchema.table} SET ${WorksSchema.colTitle} = ? WHERE ${WorksSchema.colId} = ?',
      ['新标题', id.value],
    );
    other.engine.execute('BEGIN IMMEDIATE');
    try {
      update();
      await controller.reload();
      expect(controller.displayedItems, same(initial));
      expect(controller.readFailure, isNull);
    } finally {
      other.engine.execute('ROLLBACK');
    }
    await controller.reload();
    expect(controller.displayedItems.single.work.title, '已提交');
    update();
    await controller.reload();
    expect(controller.displayedItems.single.work.title, '新标题');
    expect(controller.readFailure, isNull);
  });

  test('文件库后台读取保持素材顺序、字幕与锁定身份，事务内仍读本连接', () async {
    final dir = await Directory.systemTemp.createTemp('konata_wall_');
    addTearDown(() => dir.delete(recursive: true));
    final db = await KonataDatabaseBundle.openFromStorageRoot(PortableStorageRootService(overrideRootPath: dir.path));
    addTearDown(db.close);
    final library = db.library;
    final repo = StorageScrapeRepository(db);
    const work = WorkId.trusted('work');
    const source = SourceId.trusted('local');
    library.mediaSources.upsert(
      const MediaSourceRecord(id: source, kind: MediaSourceKind.local, label: '本地', location: 'D:/Fixture'),
    );
    library.works.upsert(const WorkRecord(id: work, title: '作品', scrapeStatus: ScrapeStatus.matched));
    for (final name in ['z.mkv', 'a.png']) {
      library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId.trusted(name),
          workId: work,
          sourceId: source,
          relativePath: name,
          fileName: name,
          fileSize: 42,
          assetKind: name == 'z.mkv' ? AssetKind.video : AssetKind.scanGallery,
          externalSubtitles: name == 'z.mkv' ? const ['z.ass'] : const [],
          workLocked: true,
        ),
      );
    }
    final files = (await repo.getLibraryVariantsByWork())[work.value]!;
    final expected = await repo.getAllVariants();
    expect(files.map((v) => v.id), ['z.mkv', 'a.png']);
    for (final (i, file) in files.indexed) {
      expect(file.hasSameScanIdentity(expected[i]), isTrue);
    }
    library.engine.execute('BEGIN');
    try {
      library.engine.execute('UPDATE media_variants SET deleted_at_ms = 5');
      expect(await repo.getLibraryVariantsByWork(), isEmpty);
    } finally {
      library.engine.execute('ROLLBACK');
    }
    expect((await repo.getLibraryVariantsByWork())[work.value], hasLength(2));
  });

  test('文件库首屏加载时能处理其他事件，跨读取提交后只发布一致的作品和正片数', () async {
    final dir = await Directory.systemTemp.createTemp('konata_wall_snapshot_');
    addTearDown(() => dir.delete(recursive: true));
    final db = await KonataDatabaseBundle.openFromStorageRoot(PortableStorageRootService(overrideRootPath: dir.path));
    addTearDown(db.close);
    final bus = InMemoryDomainEventBus();
    addTearDown(bus.dispose);
    final controller = LibraryController(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      eventBus: bus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    const work = WorkId.trusted('work');
    db.library.works.upsert(const WorkRecord(id: work, title: '原名', scrapeStatus: ScrapeStatus.matched));
    final published = <(String, int)>[];
    controller.addListener(() {
      for (final item in controller.allVisibleItems) {
        published.add((item.work.title, item.episodeCount));
      }
    });
    final loading = controller.reload();
    await Future<void>.delayed(Duration.zero);
    expect(published, isEmpty);
    db.library.works.upsert(const WorkRecord(id: work, title: '新名', scrapeStatus: ScrapeStatus.matched));
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep'),
        workId: work,
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
      ),
    );
    await loading;
    expect(controller.readFailure, isNull);
    expect(published, [('新名', 1)]);
  });

  test('海报墙正片集合与完整分集读取一致，保留零季、未知分类及跨集单条口径', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final repo = StorageScrapeRepository(db);
    final library = db.library;
    const a = WorkId.trusted('work-a');
    const b = WorkId.trusted('work-b');
    const c = WorkId.trusted('work-c');
    library.engine.runTransaction((tx) {
      for (final work in [a, b, c]) {
        library.works.upsertInTx(tx, WorkRecord(id: work, title: work.value, scrapeStatus: ScrapeStatus.matched));
      }
      for (final (work, id, season, number, category) in [
        (a, 'special', 0, 1, EpisodeCategory.main),
        (a, 'multi', 1, 2, EpisodeCategory.main),
        (a, 'ncop', 1, 4, EpisodeCategory.extra),
        (a, 'deleted', 1, 5, EpisodeCategory.main),
        (b, 'unknown', 1, 1, EpisodeCategory.extra),
        (c, 'only-extra', 1, 1, EpisodeCategory.extra),
      ]) {
        library.episodes.upsertInTx(
          tx,
          EpisodeRecord(
            id: EpisodeId.trusted(id),
            workId: work,
            seasonNumber: season,
            episodeNumber: number,
            episodeNumberEnd: id == 'multi' ? 3 : null,
            category: category,
          ),
        );
      }
      tx.execute(
        'UPDATE ${EpisodesSchema.table} SET ${EpisodesSchema.colCategory} = ? WHERE ${EpisodesSchema.colId} = ?',
        ['future-category', 'unknown'],
        const {EpisodesSchema.table},
      );
    });
    library.episodes.softDelete(const EpisodeId.trusted('deleted'), deletedAtMs: 50);
    final full = <String, Set<String>>{};
    for (final e in await repo.getAllEpisodes()) {
      if (e.category == EpisodeCategory.main) {
        (full[e.workId] ??= <String>{}).add(e.id);
      }
    }
    expect(full, {
      'work-a': {'special', 'multi'},
      'work-b': {'unknown'},
    });
    expect(await repo.getMainEpisodeIdsByWork(), full);
    library.episodes.softDelete(const EpisodeId.trusted('unknown'), deletedAtMs: 60);
    expect(await repo.getMainEpisodeIdsByWork(), {
      'work-a': {'special', 'multi'},
    });
  });

  test('海报墙只复用稳定快照，未通知写入、缓存库更新和事务回滚均会重新读取', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final bus = InMemoryDomainEventBus();
    addTearDown(bus.dispose);
    const id = WorkId.trusted('work-a');
    db.library.works.upsert(const WorkRecord(id: id, title: '原名', scrapeStatus: ScrapeStatus.matched));
    final controller = LibraryController(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      eventBus: bus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    var notifications = 0;
    controller.addListener(() => notifications++);
    final engine = db.library.engine;
    void rename(String title) => engine.execute(
      'UPDATE ${WorksSchema.table} SET ${WorksSchema.colTitle} = ? WHERE ${WorksSchema.colId} = ?',
      [title, id.value],
    );

    await controller.reload();
    final first = controller.allVisibleItems;
    await controller.reload();
    expect(controller.allVisibleItems, same(first));
    expect(notifications, 2);
    expect(first.clear, throwsUnsupportedError);

    final inFlight = controller.reload();
    await Future<void>.microtask(() => rename('重命名'));
    await inFlight;
    expect(controller.allVisibleItems.single.work.title, '重命名');
    db.cache.artworkNegativeCache.upsert(
      const ArtworkNegativeCacheRecord(
        workId: id,
        slot: ArtworkSlot.logo,
        negativeUntilMs: 123456789,
        probedSourceMask: 3,
        updatedAtMs: 1,
      ),
    );
    await controller.reload();
    expect(controller.allVisibleItems.single.work.logoNegativeMask, 3);
    await db.resetCacheDatabase(reopenImmediately: true);
    await controller.reload();
    expect(controller.readFailure, isNull);
    expect(controller.allVisibleItems.single.work.logoNegativeMask, 0);
    engine.execute('BEGIN');
    try {
      rename('未提交');
      await controller.reload();
      expect(controller.allVisibleItems.single.work.title, '未提交');
    } finally {
      engine.execute('ROLLBACK');
    }
    await controller.reload();
    expect(controller.allVisibleItems.single.work.title, '重命名');
    expect(controller.readFailure, isNull);
  });

  test('海报墙批量刷新保持入库顺序、文件名分组和正片版本数', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final bus = InMemoryDomainEventBus();
    addTearDown(bus.dispose);
    final library = db.library;
    const works = 300;
    const episodes = 12;
    const source = SourceId.trusted('source');
    library.engine.runTransaction((tx) {
      library.mediaSources.upsertInTx(
        tx,
        const MediaSourceRecord(id: source, kind: MediaSourceKind.local, label: '本地', location: 'D:/Fixture'),
      );
      for (var i = 0; i < works; i++) {
        final work = WorkId.trusted('work-$i');
        library.works.upsertInTx(tx, WorkRecord(id: work, title: '测试作品 $i', scrapeStatus: ScrapeStatus.matched));
        for (var n = 1; n <= episodes; n++) {
          final episode = EpisodeId.trusted('episode-$i-$n');
          library.episodes.upsertInTx(
            tx,
            EpisodeRecord(
              id: episode,
              workId: work,
              seasonNumber: 1,
              episodeNumber: n,
              title: '第 $n 话',
              overview: '第 $n 话简介' * 24,
            ),
          );
          final files = [
            if (n % 3 == 0) 'Series.$i.S01E$n.mkv' else '[VCB-Studio] Series $i [$n][Ma10p_1080p][x265_flac].mkv',
            if (i.isEven && n == 1) '[SweetSub&UHA-WINGS] Series $i [$n][HEVC 10bit][2160p].mkv',
          ];
          for (final (index, name) in files.indexed) {
            library.mediaVariants.upsertInTx(
              tx,
              MediaVariantRecord(
                id: VariantId.trusted('video-$i-$n-$index'),
                workId: work,
                episodeId: episode,
                sourceId: source,
                relativePath: '作品 $i/$name',
                fileName: name,
                fileSize: 1024,
                releaseGroup: index == 0 ? '甲组' : '乙组',
              ),
            );
          }
        }
      }
    });
    final controller = LibraryController(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      eventBus: bus,
      autoStart: false,
    );
    addTearDown(controller.dispose);
    final times = <int>[];
    final unchanged = <int>[];
    for (var round = 0; round <= 5; round++) {
      final title = '刷新作品 $round';
      library.engine.execute(
        'UPDATE ${WorksSchema.table} SET ${WorksSchema.colTitle} = ? WHERE ${WorksSchema.colId} = ?',
        [title, 'work-0'],
      );
      final watch = Stopwatch()..start();
      await controller.reload();
      watch.stop();
      if (round > 0) times.add(watch.elapsedMicroseconds);
      final current = controller.displayedItems;
      expect(current.first.work.title, title);
      watch
        ..reset()
        ..start();
      await controller.reload();
      watch.stop();
      if (round > 0) unchanged.add(watch.elapsedMicroseconds);
      expect(controller.displayedItems, same(current));
      expect(controller.readFailure, isNull);
      expect(controller.displayedItems, hasLength(works));
      for (final (i, item) in controller.displayedItems.indexed) {
        expect(item.work.id, 'work-$i');
        expect(item.episodeCount, episodes);
        expect(item.variantCount, episodes + (i.isEven ? 1 : 0));
        expect(item.releaseGroups, [
          'VCB-Studio',
          if (i.isEven) ...['UHA-WINGS', 'SweetSub'],
        ]);
        expect(item.maxEpisodeVariantCount, i.isEven ? 2 : 1);
      }
    }
    stdout.writeln('海报墙刷新（微秒）$times');
    stdout.writeln('海报墙数据未变刷新（微秒）$unchanged');
    final first = controller.displayedItems.first;
    db.cache.artworkNegativeCache.upsert(
      const ArtworkNegativeCacheRecord(
        workId: WorkId.trusted('work-0'),
        slot: ArtworkSlot.logo,
        negativeUntilMs: 123456789,
        probedSourceMask: 3,
        updatedAtMs: 1,
      ),
    );
    await controller.reload();
    final refreshed = controller.displayedItems.first;
    expect(refreshed.work.logoNegativeMask, 3);
    expect(refreshed.variants, same(first.variants));
    expect(refreshed.releaseGroups, same(first.releaseGroups));
    expect(refreshed.sourceIds, same(first.sourceIds));
    expect(refreshed.episodeCount, episodes);
    expect(refreshed.maxEpisodeVariantCount, 2);
    expect(refreshed.variantCount, episodes + 1);
    expect(refreshed.firstVariantRelativePath, first.firstVariantRelativePath);
    expect(refreshed.primarySourceLabel, first.primarySourceLabel);
    expect(refreshed.primarySourceKind, first.primarySourceKind);
  });
}
