import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/controlled_scan_gateway.dart';
import '../support/test_helpers.dart';

void main() {
  for (final scope in ['全量', '局部', '全量拒绝写入', '局部拒绝写入']) {
    test('重新扫描同一作品后位置跟随同文件集号 $scope', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const source = MediaSource(
        id: 's',
        kind: MediaSourceKind.webdav,
        label: '模拟',
        location: 'https://fixture.invalid/dav',
      );
      await repo.upsertMediaSource(source);
      await repo.upsertWork(
        const Work(
          id: 'w',
          title: 'Show',
          isManualLocked: true,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      await repo.upsertEpisode(
        const Episode(
          id: 'was7',
          workId: 'w',
          seasonNumber: 1,
          episodeNumber: 7,
        ),
      );
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'file1',
          episodeId: 'was7',
          workId: 'w',
          sourceId: 's',
          relativePath: 'Show/Show - 01.mkv',
          fileName: 'Show - 01.mkv',
          fileSize: 100,
        ),
      );
      await repo.recordPlayback(
        PlaybackRecord(
          id: 'p7',
          workId: 'w',
          episodeTitle: '原第七集',
          episodeId: 'was7',
          variantId: 'file1',
          seasonNumber: 1,
          episodeNumber: 7,
          sourceType: source.kind,
          playedAt: DateTime.utc(2026),
          positionSeconds: 343,
          durationSeconds: 1100,
        ),
      );
      final fail = scope.contains('拒绝');
      if (fail) {
        db.bundle.userState.engine.execute(
          "CREATE TRIGGER stop_history BEFORE INSERT ON playback_records BEGIN SELECT RAISE(ABORT,'模拟迁移中断'); END;",
        );
      }
      final gateway = ControlledScanGateway();
      List<RemoteEntry> list(String dir) => [
        if (dir.isEmpty)
          const RemoteEntry(
            name: 'Show',
            relativePath: 'Show',
            isDirectory: true,
          )
        else
          for (final i in [1, 2])
            RemoteEntry(
              name: 'Show - 0$i.mkv',
              relativePath: 'Show/Show - 0$i.mkv',
              isDirectory: false,
              size: 100,
            ),
      ];
      gateway.again = (dir) async => list(dir);
      final pending = offlineScanPipeline(repo, gateway).scanAndScrapeSource(
        source,
        scanRootsOverride: scope.startsWith('全量') ? [] : ['Show'],
      );
      gateway.reply.complete(list(await gateway.entered.future));
      if (fail) {
        await expectLater(
          pending,
          throwsA(predicate<Object>((e) => e.toString().contains('模拟迁移中断'))),
        );
        expect((await repo.getEpisodesByWork('w')).single.id, 'was7');
      } else {
        await pending;
        expect(
          (await repo.getEpisodesByWork('w')).map((e) => e.episodeNumber),
          unorderedEquals([1, 2]),
        );
      }
      final history = (await repo.getPlaybacksByWork('w')).single;
      final files = await repo.getVariantsByWork('w');
      expect(files, hasLength(fail ? 1 : 2));
      expect(history.positionSeconds, 343);
      expect(
        history.episodeId,
        files.singleWhere((file) => file.id == 'file1').episodeId,
      );
      expect(history.episodeNumber, fail ? 7 : 1);
    });
  }

  for (final mode in [
    '漏报一集',
    '核对时异常',
    '核对时取消',
    '确认少一集',
    '扫描中换绑',
    '扫描中编辑分集',
    '清空前加锁',
    '新增标识冲突',
    '断点跟随',
    '断点写入失败',
    '合集同步',
  ]) {
    test('单作品刷新复核真实变更 $mode', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      await repo.upsertMediaSource(
        const MediaSource(
          id: 's',
          kind: MediaSourceKind.webdav,
          label: '测试',
          location: 'https://fixture.invalid/dav',
        ),
      );
      const work = Work(id: 'w', title: 'Show');
      await repo.upsertWork(work);
      final partial = ['漏报一集', '核对时异常', '核对时取消', '确认少一集'].contains(mode);
      final playback = mode.startsWith('断点');
      String file(int n) => 'Show - 0$n.mkv';
      String path(int n) => 'Show/${file(n)}';
      RemoteEntry live(int n) => RemoteEntry(
        name: file(n),
        relativePath: path(n),
        isDirectory: false,
        size: 1024,
      );
      for (final n in [1, if (partial || mode == '合集同步') 2]) {
        await repo.upsertEpisode(
          Episode(
            id: 'e$n',
            workId: 'w',
            seasonNumber: 1,
            episodeNumber: playback ? 7 : n,
            title: '旧标题$n',
          ),
        );
        await repo.upsertMediaVariant(
          MediaVariant(
            id: 'v$n',
            episodeId: 'e$n',
            workId: 'w',
            sourceId: 's',
            relativePath: path(n),
            fileName: file(n),
            fileSize: 1024,
          ),
        );
      }
      final collision = ScrapeWorkPersister.deterministicId('s::${path(3)}');
      if (mode == '新增标识冲突') {
        await repo.upsertWork(const Work(id: 'other', title: '其他作品'));
        await repo.upsertMediaVariant(
          MediaVariant(
            id: collision,
            workId: 'other',
            sourceId: 's',
            relativePath: 'Other/Other.mkv',
            fileName: 'Other.mkv',
            fileSize: 888,
          ),
        );
      }
      if (playback) {
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'progress',
            workId: 'w',
            episodeId: 'e1',
            variantId: 'v1',
            episodeNumber: 7,
            seasonNumber: 1,
            episodeTitle: '旧标题1',
            sourceType: MediaSourceKind.webdav,
            playedAt: DateTime.utc(2026),
            positionSeconds: 248,
            durationSeconds: 1200,
          ),
        );
        if (mode == '断点写入失败') {
          db.bundle.userState.engine.execute(
            "CREATE TRIGGER stop_sync_history BEFORE INSERT ON playback_records BEGIN SELECT RAISE(ABORT,'不允许更新进度'); END;",
          );
        }
      }
      var cancelled = false;
      var checked = 0;
      final gateway = ControlledScanGateway();
      gateway.again = (dir) async {
        if (dir.isEmpty) {
          return [
            const RemoteEntry(
              name: 'Show',
              relativePath: 'Show',
              isDirectory: true,
            ),
          ];
        }
        checked++;
        if (mode == '核对时异常') throw StateError('远端临时异常');
        if (mode == '核对时取消') cancelled = true;
        if (mode == '清空前加锁') return [];
        return [live(1), if (mode == '漏报一集') live(2), if (!partial) live(3)];
      };
      final pending = offlineScanPipeline(
        repo,
        gateway,
      ).syncSingleWorkDirectory('w', isCancelled: () => cancelled);
      expect(
        await gateway.entered.future.timeout(const Duration(seconds: 5)),
        'Show',
      );
      if (mode == '扫描中换绑') {
        await repo.upsertWork(
          work.copyWith(bangumiId: 19, metadataLocked: true),
        );
      }
      if (mode == '扫描中编辑分集') {
        await repo.upsertEpisode(
          const Episode(
            id: 'e1',
            workId: 'w',
            seasonNumber: 2,
            episodeNumber: 5,
            title: '新手动标题',
          ),
        );
      }
      if (mode == '清空前加锁') {
        await repo.upsertWork(work.copyWith(isManualLocked: true));
      }
      gateway.reply.complete([
        if (mode != '清空前加锁') live(1),
        if (!partial && mode != '清空前加锁') live(3),
      ]);
      final result = await pending;
      final success = mode == '确认少一集' || mode == '断点跟随' || mode == '合集同步';
      expect(result.changed, success);
      expect(result.workRemoved, isFalse);
      if (!success) expect(result.skippedDueToError, isTrue);
      expect(await repo.findWorkById('w'), isNotNull);
      final files = await repo.getVariantsByWork('w');
      expect(
        files.map((v) => v.fileName),
        unorderedEquals([
          file(1),
          if (partial && !success) file(2),
          if (success && !partial) file(3),
        ]),
      );
      if (partial) expect(checked, 1);
      if (mode == '扫描中编辑分集') {
        expect((await repo.getEpisodesByWork('w')).single.title, '新手动标题');
      }
      if (mode == '新增标识冲突') {
        expect((await repo.findVariantById(collision))?.workId, 'other');
      }
      if (playback) {
        final record = (await repo.getPlaybacksByWork('w')).single;
        expect(record.positionSeconds, 248);
        expect(
          record.episodeId,
          files.singleWhere((v) => v.id == 'v1').episodeId,
        );
        expect(record.episodeNumber, success ? 1 : 7);
      }
    });
  }
  for (final mode in ['单作品', '局部', '全量', '跨季', '合并集']) {
    test('导入分集在$mode扫描后按季和集号关联原断点', () async {
      final repo = openTestScrapeDatabase().repository;
      const source = MediaSource(
        id: 'source',
        kind: MediaSourceKind.webdav,
        label: '隔离源',
        location: 'https://fixture.invalid/dav',
      );
      await repo.upsertMediaSource(source);
      await repo.upsertWork(
        const Work(
          id: 'w',
          title: 'Show',
          isManualLocked: true,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      await repo.upsertEpisode(
        Episode(
          id: 'imported-episode',
          workId: 'w',
          seasonNumber: mode == '跨季' ? 2 : 1,
          episodeNumber: 1,
          episodeNumberEnd: mode == '合并集' ? 2 : null,
        ),
      );
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'imported-video',
          workId: 'w',
          episodeId: 'imported-episode',
          sourceId: 'source',
          relativePath: 'Show/Show - 01.mkv',
          fileName: 'Show - 01.mkv',
          fileSize: 4096,
        ),
      );
      await repo.recordPlayback(
        PlaybackRecord(
          id: 'p1',
          workId: 'w',
          episodeId: 'imported-episode',
          variantId: 'imported-video',
          seasonNumber: mode == '跨季' ? 2 : 1,
          episodeTitle: '第一集',
          sourceType: source.kind,
          playedAt: DateTime.utc(2026),
          positionSeconds: 76,
          durationSeconds: 120,
        ),
      );
      final gateway = ControlledScanGateway();
      final files = [
        for (final name in ['Show - 01.mkv', 'Show - 02.mkv', 'Show - 01.mp4'])
          RemoteEntry(
            name: name,
            relativePath: 'Show/$name',
            isDirectory: false,
            size: 4096,
          ),
      ];
      gateway.again = (_) async => files;
      final pipeline = offlineScanPipeline(repo, gateway);
      final pending = mode == '单作品' || mode == '跨季' || mode == '合并集'
          ? pipeline.syncSingleWorkDirectory('w')
          : pipeline.scanAndScrapeSource(
              source,
              scanRootsOverride: mode == '全量' ? [] : ['Show'],
            );
      gateway.reply.complete(
        mode == '全量'
            ? [
                const RemoteEntry(
                  name: 'Show',
                  relativePath: 'Show',
                  isDirectory: true,
                ),
              ]
            : files,
      );
      await pending;
      final history = (await repo.getPlaybacksByWork('w')).single;
      final episodes = await repo.getEpisodesByWork('w');
      final variants = await repo.getVariantsByWork('w');
      expect(episodes, hasLength(2));
      expect(variants, hasLength(3));
      expect(history.positionSeconds, 76);
      final first = episodes.singleWhere((e) => e.episodeNumber == 1);
      expect(first.seasonNumber, 1);
      expect(first.episodeNumberEnd, isNull);
      expect(
        variants.singleWhere((v) => v.id == history.variantId).episodeId,
        first.id,
      );
      expect(
        variants.singleWhere((v) => v.fileName.endsWith('.mp4')).episodeId,
        first.id,
      );
      expect(
        first.id,
        mode == '跨季' || mode == '合并集'
            ? isNot(history.episodeId)
            : history.episodeId,
      );
    });
  }

  test('重扫时文件名仅大小写不同的两个锁定版本独立保留归属和远端标识', () async {
    final repo = openTestScrapeDatabase().repository;
    const source = MediaSource(
      id: 'cloud',
      kind: MediaSourceKind.cloudDrive,
      label: '隔离云盘',
      location: 'guangyapan://fixture/',
    );
    await repo.upsertMediaSource(source);
    const names = ['Show - 01.mkv', 'show - 01.mkv'];
    for (final name in names) {
      await repo.upsertWork(Work(id: 'w-$name', title: name));
      await repo.upsertMediaVariant(
        MediaVariant(
          id: 'v-$name',
          workId: 'w-$name',
          sourceId: source.id,
          relativePath: 'Show/$name',
          fileName: name,
          fileSize: 1024,
          workLocked: true,
          remoteFileId: '旧-$name',
        ),
      );
    }
    final gateway = ControlledScanGateway();
    gateway.reply.complete([
      for (final name in names)
        RemoteEntry(
          name: name,
          relativePath: 'Show/$name',
          isDirectory: false,
          size: 2048,
          remoteFileId: '新-$name',
        ),
    ]);
    await offlineScanPipeline(
      repo,
      gateway,
    ).scanAndScrapeSource(source, scanRootsOverride: ['Show']);
    final stored = await repo.getVariantsBySource(source.id);
    expect(stored, hasLength(2));
    for (final name in names) {
      final variant = stored.singleWhere((v) => v.id == 'v-$name');
      expect(variant.workId, 'w-$name');
      expect(variant.workLocked, isTrue);
      expect(variant.remoteFileId, '新-$name');
      expect(variant.fileSize, 2048);
    }
  });

  for (final scenario in [
    '短暂空目录',
    '确认清空',
    '等待期间移动',
    '取消复查',
    '新增入库失败',
    '替换成功',
  ]) {
    test('单作品增量同步处理$scenario', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const source = MediaSource(
        id: 'source',
        kind: MediaSourceKind.webdav,
        label: '隔离源',
        location: 'https://fixture.invalid/dav',
      );
      await repo.upsertMediaSource(source);
      await repo.upsertWork(const Work(id: 'w', title: '示例'));
      const original = MediaVariant(
        id: 'v1',
        workId: 'w',
        sourceId: 'source',
        relativePath: 'Show/01.mkv',
        fileName: '01.mkv',
        fileSize: 100,
      );
      await repo.upsertMediaVariant(original);
      await repo.recordPlayback(
        PlaybackRecord(
          id: 'p1',
          workId: 'w',
          episodeId: 'ep1',
          variantId: 'v1',
          seasonNumber: 1,
          episodeTitle: '第一集',
          sourceType: source.kind,
          playedAt: DateTime.utc(2026),
          positionSeconds: 76,
          durationSeconds: 120,
        ),
      );
      if (scenario == '新增入库失败') {
        db.bundle.library.engine.execute(
          "CREATE TRIGGER fail_new BEFORE INSERT ON media_variants "
          "BEGIN SELECT RAISE(ABORT, '模拟入库失败'); END;",
        );
      }
      final gateway = ControlledScanGateway();
      var cancelled = false;
      var scans = 0;
      gateway.again = (path) async {
        if (path.isEmpty) {
          if (scenario == '取消复查') cancelled = true;
          return [
            const RemoteEntry(
              name: 'Show',
              relativePath: 'Show',
              isDirectory: true,
            ),
          ];
        }
        scans++;
        return [
          if (scenario == '短暂空目录')
            const RemoteEntry(
              name: '01.mkv',
              relativePath: 'Show/01.mkv',
              isDirectory: false,
              size: 100,
            ),
        ];
      };
      final pipeline = offlineScanPipeline(repo, gateway);
      final pending = pipeline.syncSingleWorkDirectory(
        'w',
        isCancelled: () => cancelled,
      );
      expect(
        await gateway.entered.future.timeout(const Duration(seconds: 5)),
        'Show',
      );
      if (scenario == '等待期间移动') {
        await repo.upsertMediaVariant(
          original.copyWith(relativePath: 'Kept/01.mkv', workLocked: true),
        );
      }
      gateway.reply.complete([
        if (scenario == '新增入库失败' || scenario == '替换成功')
          const RemoteEntry(
            name: '02.mkv',
            relativePath: 'Show/02.mkv',
            isDirectory: false,
            size: 1024,
          ),
      ]);
      final result = await pending;
      final deleted = scenario == '确认清空';
      expect(result.workRemoved, deleted);
      final replaced = scenario == '替换成功';
      expect(result.changed, deleted || replaced);
      expect(result.addedFileCount, replaced ? 1 : 0);
      expect(result.removedFileCount, deleted || replaced ? 1 : 0);
      if (scenario == '新增入库失败') expect(result.skippedDueToError, isTrue);
      expect(await repo.findWorkById('w'), deleted ? isNull : isNotNull);
      final variants = await repo.getVariantsByWork('w');
      if (replaced) {
        expect(variants.single.relativePath, 'Show/02.mkv');
        expect(variants.single.episodeId, isNotNull);
      } else if (!deleted) {
        expect(variants.single.id, original.id);
        expect(variants.single.workLocked, scenario == '等待期间移动');
      }
      expect((await repo.getPlaybacksByWork('w')).single.positionSeconds, 76);
      if (scenario == '短暂空目录' || deleted) expect(scans, 1);
    });
  }
}
