import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart'
    show DirectoryScanSnapshot, DirectoryScanSnapshotStore;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/controlled_scan_gateway.dart';
import '../support/test_helpers.dart';

final class _SnapshotCache implements DirectoryScanSnapshotStore {
  DirectoryScanSnapshot? last;
  final saved = <DirectoryScanSnapshot>[];
  @override
  Future<void> save(DirectoryScanSnapshot snapshot) async {
    last = DirectoryScanSnapshot.fromJson(snapshot.toJson());
    saved.add(last!);
  }

  @override
  Future<DirectoryScanSnapshot?> load(String key) async =>
      last?.sourceId == key ? last : null;
}

void main() {
  for (final mode in ['漏集', '复查出错', '半途取消', '稳定少集', '清单完整', '文件重排', '嵌套漏报']) {
    test('远端异常清单不会带入下一次同步 $mode', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const source = MediaSource(
        id: 'net',
        kind: MediaSourceKind.webdav,
        label: '模拟',
        location: 'https://fixture.invalid/dav',
      );
      await repo.upsertMediaSource(source);
      final group = mode == '嵌套漏报' ? 'Show/Scans/Book' : 'Show';
      final edition = mode == '文件重排';
      final cache = _SnapshotCache();
      final counts = <String, int>{};
      const dirs = ['Show', 'Keep'];
      for (final dir in dirs) {
        await repo.upsertWork(
          Work(
            id: dir,
            title: dir,
            isManualLocked: true,
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
        for (final i in [1, 2]) {
          final oldNumber = edition && dir == 'Show' ? i + 7 : i;
          final path = dir == 'Show' ? group : dir;
          final name = '$dir - 0$i.mkv';
          await repo.upsertEpisode(
            Episode(
              id: 'ep$dir$i',
              workId: dir,
              seasonNumber: 1,
              episodeNumber: oldNumber,
            ),
          );
          await repo.upsertMediaVariant(
            MediaVariant(
              id: '$dir$i',
              workId: dir,
              sourceId: source.id,
              episodeId: 'ep$dir$i',
              fileName: name,
              relativePath: '$path/$name',
              fileSize: 100,
              workLocked: !edition || dir != 'Show',
            ),
          );
        }
      }
      var cancelled = false;
      var round = 0;
      final gateway = ControlledScanGateway();
      RemoteEntry folder(String name, String path) => RemoteEntry(
        name: name,
        relativePath: path,
        isDirectory: true,
        etag: 'fixed',
      );
      List<RemoteEntry> list(String dir) {
        final count = counts.update(dir, (i) => i + 1, ifAbsent: () => 1);
        if (dir.isEmpty) return [for (final d in dirs) folder(d, d)];
        if (mode == '嵌套漏报') {
          if (dir == 'Show') return [folder('Scans', 'Show/Scans')];
          if (dir == 'Show/Scans') return [folder('Book', group)];
        }
        final work = dir == 'Keep' ? 'Keep' : 'Show';
        if (dir == group && round == 0 && count > 1) {
          if (mode == '复查出错') throw StateError('第二次列举失败');
          if (mode == '半途取消') cancelled = true;
        }
        final partial =
            dir == group &&
            (mode == '稳定少集' || (round == 0 && mode != '清单完整' && count == 1));
        return [
          for (final i in [1, if (!partial) 2, if (edition && dir == group) 3])
            RemoteEntry(
              name: '$work - 0$i.mkv',
              relativePath: '$dir/$work - 0$i.mkv',
              isDirectory: false,
              size: 100,
            ),
        ];
      }

      gateway.again = (dir) async => list(dir);
      final pipeline = offlineScanPipeline(repo, gateway, cache: cache);
      Future<ScrapeProgress> scan() =>
          pipeline.scanAndScrapeSource(source, isCancelled: () => cancelled);
      final pending = scan();
      gateway.reply.complete(list(await gateway.entered.future));
      final first = await pending;
      final reliable = mode == '清单完整' || mode == '稳定少集';
      if (!reliable && mode != '半途取消') {
        expect(first.errorMessage, contains('已跳过清理'));
      }
      if (edition) {
        expect(
          (await repo.getEpisodesByWork('Show')).map((e) => e.episodeNumber),
          unorderedEquals([8, 9]),
        );
        expect((await repo.getVariantsByWork('Show')).length, 2);
      }
      expect(
        cache.saved.where(
          (s) =>
              s.isComplete &&
              s.nodes[group]?.fileEntries.length == 1 &&
              !reliable,
        ),
        isEmpty,
      );
      cancelled = false;
      round++;
      final second = await scan();
      expect(second.errorMessage, isNull);
      round++;
      expect((await scan()).errorMessage, isNull);
      expect(counts['Keep'], 1);
      expect(counts[group], reliable ? (mode == '稳定少集' ? 2 : 1) : 3);
      expect(
        (await repo.getVariantsByWork('Show')).length,
        edition
            ? 3
            : mode == '稳定少集'
            ? 1
            : 2,
      );
    });
  }

  for (final scoped in [false, true]) {
    for (final mode in ['漏报一集', '仅剩附属文件', '核对失败', '核对取消', '稳定少一集', '完整清单']) {
      test('远程扫描只复查缺失文件所在目录并保护异常清单 $scoped $mode', () async {
        final repo = openTestScrapeDatabase().repository;
        const source = MediaSource(
          id: 'cloud',
          kind: MediaSourceKind.cloudDrive,
          label: '模拟',
          location: 'guangyapan://fixture/',
        );
        await repo.upsertMediaSource(source);
        final counts = <String, int>{};
        final dirs = ['Scene', 'Sibling', 'Sibling2', 'Sibling3'];
        for (final dir in dirs) {
          await repo.upsertWork(
            Work(
              id: dir,
              title: dir,
              isManualLocked: true,
              scrapeStatus: ScrapeStatus.matched,
            ),
          );
          for (var i = 1; i <= 2; i++) {
            await repo.upsertMediaVariant(
              MediaVariant(
                id: '$dir-$i',
                workId: dir,
                sourceId: source.id,
                fileName: '$i.mkv',
                relativePath: '$dir/$i.mkv',
                fileSize: 100,
                workLocked: true,
              ),
            );
          }
        }
        final gateway = ControlledScanGateway();
        var cancelled = false;
        List<RemoteEntry> list(String dir) {
          final count = counts.update(dir, (v) => v + 1, ifAbsent: () => 1);
          if (dir.isEmpty) {
            return [
              for (final path in dirs)
                RemoteEntry(name: path, relativePath: path, isDirectory: true),
            ];
          }
          if (dir == 'Scene' && count > 1) {
            if (mode == '核对失败') throw StateError('模拟中断');
            if (mode == '核对取消') cancelled = true;
          }
          final partial =
              dir == 'Scene' &&
              mode != '完整清单' &&
              (count == 1 || mode == '稳定少一集');
          if (partial && mode == '仅剩附属文件') {
            return [
              const RemoteEntry(
                name: 'Original Soundtrack.flac',
                relativePath: 'Scene/Original Soundtrack.flac',
                isDirectory: false,
                size: 100,
              ),
            ];
          }
          return [
            for (final i in [1, if (!partial) 2])
              RemoteEntry(
                name: '$i.mkv',
                relativePath: '$dir/$i.mkv',
                isDirectory: false,
                size: 100,
              ),
          ];
        }

        gateway.again = (dir) async => list(dir);
        final pending = offlineScanPipeline(repo, gateway).scanAndScrapeSource(
          source,
          scanRootsOverride: scoped ? dirs : [],
          isCancelled: () => cancelled,
        );
        gateway.reply.complete(list(await gateway.entered.future));
        final result = await pending;
        if (mode == '核对取消') expect(result.phase, ScrapePhase.cancelled);
        if (mode == '漏报一集' || mode == '核对失败') {
          expect(result.errorMessage, contains('已跳过清理'));
        }
        final videos = (await repo.getVariantsByWork(
          'Scene',
        )).where((v) => v.assetKind == AssetKind.video);
        expect(
          videos.map((v) => v.id),
          unorderedEquals(['Scene-1', if (mode != '稳定少一集') 'Scene-2']),
        );
        for (final dir in dirs.skip(1)) {
          expect(counts[dir], 1);
          expect(await repo.getVariantsByWork(dir), hasLength(2));
        }
        expect(counts['Scene'], mode == '完整清单' ? 1 : 2);
      });
    }
  }

  for (final full in [true, false]) {
    test('${full ? "全量扫描子目录" : "局部扫描根目录"}先为空后仅恢复部分文件，保留原有索引', () async {
      final repo = openTestScrapeDatabase().repository;
      const source = MediaSource(
        id: 'cloud',
        kind: MediaSourceKind.cloudDrive,
        label: '隔离云盘',
        location: 'guangyapan://fixture/',
      );
      await repo.upsertMediaSource(source);
      for (final dir in ['Left', 'Right']) {
        await repo.upsertWork(Work(id: dir, title: dir));
        for (final n in [1, 2]) {
          await repo.upsertMediaVariant(
            MediaVariant(
              id: '$dir-$n',
              workId: dir,
              sourceId: source.id,
              relativePath: '$dir/$n.mkv',
              fileName: '$n.mkv',
              fileSize: 1024,
              workLocked: true,
            ),
          );
        }
      }
      final gateway = ControlledScanGateway();
      var rightReads = 0;
      List<RemoteEntry> read(String dir) {
        if (dir.isEmpty) {
          return [
            for (final name in ['Left', 'Right'])
              RemoteEntry(name: name, relativePath: name, isDirectory: true),
          ];
        }
        if (dir == 'Right' && ++rightReads == 1) return [];
        return [
          for (final n in [1, if (dir == 'Left') 2])
            RemoteEntry(
              name: '$n.mkv',
              relativePath: '$dir/$n.mkv',
              isDirectory: false,
              size: 1024,
            ),
        ];
      }

      gateway.again = (dir) async => read(dir);
      final pending = offlineScanPipeline(
        repo,
        gateway,
      ).scanAndScrapeSource(source, scanRootsOverride: full ? [] : ['Right']);
      gateway.reply.complete(read(await gateway.entered.future));
      await pending;
      expect(
        (await repo.getVariantsBySource(source.id)).map((v) => v.id),
        unorderedEquals(['Left-1', 'Left-2', 'Right-1', 'Right-2']),
      );
      expect(rightReads, 2);
    });
  }

  test('多目录复查时另一个目录短暂为空，不回收首次已见文件', () async {
    final repo = openTestScrapeDatabase().repository;
    const source = MediaSource(
      id: 'cloud',
      kind: MediaSourceKind.cloudDrive,
      label: '隔离云盘',
      location: 'guangyapan://fixture/',
    );
    await repo.upsertMediaSource(source);
    for (final dir in ['Left', 'Right']) {
      await repo.upsertWork(Work(id: dir, title: dir));
      await repo.upsertMediaVariant(
        MediaVariant(
          id: 'v-$dir',
          workId: dir,
          sourceId: source.id,
          relativePath: '$dir/01.mkv',
          fileName: '01.mkv',
          fileSize: 1024,
          workLocked: true,
        ),
      );
    }
    final gateway = ControlledScanGateway();
    final counts = <String, int>{};
    List<RemoteEntry> read(String dir) {
      final count = counts.update(dir, (old) => old + 1, ifAbsent: () => 1);
      return [
        if (dir == 'Left' ? count == 1 : count == 2)
          RemoteEntry(
            name: '01.mkv',
            relativePath: '$dir/01.mkv',
            isDirectory: false,
            size: 1024,
          ),
      ];
    }

    gateway.again = (dir) async => read(dir);
    final pending = offlineScanPipeline(
      repo,
      gateway,
    ).scanAndScrapeSource(source, scanRootsOverride: ['Left', 'Right']);
    gateway.reply.complete(read(await gateway.entered.future));
    await pending;
    expect(counts['Right'], 2);
    expect(
      (await repo.getVariantsBySource(source.id)).map((v) => v.id),
      unorderedEquals(['v-Left', 'v-Right']),
    );
  });

  for (final scenario in [
    '导入主键',
    '全量换文件',
    '局部换文件',
    '手动归属换文件',
    '手动归属更新大小',
    '单作品换文件',
    '空目录复查恢复',
    '空目录复查仍空',
    '扫描中补录',
    '扫描中锁定',
    '扫描中更新锁定文件',
    '扫描中更改连接',
  ]) {
    test('扫描收尾保护$scenario', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const source = MediaSource(
        id: 'cloud',
        kind: MediaSourceKind.cloudDrive,
        label: '隔离云盘',
        location: 'guangyapan://fixture/',
      );
      await repo.upsertMediaSource(source);
      const work = Work(
        id: 'w',
        title: 'Show',
        isManualLocked: true,
        scrapeStatus: ScrapeStatus.matched,
      );
      await repo.upsertWork(work);
      const path = 'Show/Show - 01.mkv';
      const name = 'Show - 01.mkv';
      final id = scenario == '导入主键'
          ? 'imported'
          : ScrapeWorkPersister.deterministicId('cloud::$path');
      final variant = MediaVariant(
        id: id,
        workId: work.id,
        sourceId: source.id,
        relativePath: path,
        fileName: name,
        fileSize: 1024,
        remoteFileId: '1001',
        workLocked: scenario.startsWith('手动归属') || scenario == '扫描中更新锁定文件',
      );
      await repo.upsertMediaVariant(variant);
      final changed = scenario.endsWith('换文件');
      final video = RemoteEntry(
        name: name,
        relativePath: path,
        isDirectory: false,
        size: scenario == '手动归属更新大小' ? 2048 : 1024,
        remoteFileId: changed ? '1002' : '1001',
      );
      final gateway = ControlledScanGateway();
      final pipeline = offlineScanPipeline(repo, gateway);
      final full = scenario == '全量换文件';
      final single = scenario == '单作品换文件';
      final empty = scenario.startsWith('空目录') || scenario.startsWith('扫描中');
      gateway.again = (path) async => [
        if (full || scenario == '空目录复查恢复') video,
      ];
      final pending = single
          ? pipeline.syncSingleWorkDirectory('w')
          : pipeline.scanAndScrapeSource(
              source,
              scanRootsOverride: full ? [] : ['Show'],
            );
      expect(
        await gateway.entered.future.timeout(const Duration(seconds: 5)),
        full ? '' : 'Show',
      );
      if (scenario == '扫描中更改连接') {
        await repo.upsertMediaSource(
          source.copyWith(location: 'guangyapan://another/'),
        );
        final rejected = expectLater(pending, throwsStateError);
        gateway.reply.complete([video]);
        await rejected;
        expect((await repo.getVariantsByWork('w')).single.remoteFileId, '1001');
        return;
      }
      if (scenario == '扫描中锁定') {
        await repo.upsertMediaVariant(variant.copyWith(workLocked: true));
      }
      if (scenario == '扫描中更新锁定文件') {
        await repo.upsertMediaVariant(variant.copyWith(remoteFileId: '1002'));
        gateway.reply.complete([video]);
        await pending;
        expect((await repo.getVariantsByWork('w')).single.remoteFileId, '1002');
        return;
      }
      if (scenario == '扫描中补录') {
        await repo.upsertMediaVariant(
          const MediaVariant(
            id: 'added',
            workId: 'w',
            sourceId: 'cloud',
            relativePath: 'Show/02.mkv',
            fileName: '02.mkv',
            fileSize: 1024,
          ),
        );
      }
      gateway.reply.complete([
        if (full)
          const RemoteEntry(
            name: 'Show',
            relativePath: 'Show',
            isDirectory: true,
          )
        else if (!empty)
          video,
      ]);
      await pending;
      final stored = await repo.getVariantsByWork('w');
      if (scenario == '空目录复查仍空') {
        expect(stored, isEmpty);
        expect(await repo.findWorkById('w'), isNull);
      } else if (scenario == '扫描中补录') {
        expect(stored.single.id, 'added');
      } else {
        expect(stored.single.id, id);
        expect(
          stored.single.workLocked,
          scenario == '扫描中锁定' || scenario.startsWith('手动归属'),
        );
        expect(stored.single.remoteFileId, video.remoteFileId);
        expect(stored.single.fileSize, video.size);
      }
    });
  }
}
