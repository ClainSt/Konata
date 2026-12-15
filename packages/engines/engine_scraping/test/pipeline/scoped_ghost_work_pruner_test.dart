import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_scraping/src/pipeline/scoped_ghost_work_pruner.dart';
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

final class _ControlledGateway implements MediaSourceGateway {
  final entered = Completer<String>();
  final reply = Completer<List<RemoteEntry>>();
  Future<List<RemoteEntry>> Function(String path)? again;

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) {
    if (entered.isCompleted) {
      if (again != null) return again!(relativePath);
      throw const SourceAccessException(
        SourceAccessProblemKind.path,
        '上级目录不可达',
      );
    }
    entered.complete(relativePath);
    return reply.future;
  }

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async => throw StateError('清理阶段不得读取文件内容');

  @override
  Future<String?> testConnection() async => null;

  @override
  Future<void> close() async {}
}

ScrapePipeline _pipeline(
  StorageScrapeRepository repo,
  _ControlledGateway gateway,
) => ScrapePipeline(
  repository: repo,
  tmdbService: TmdbService(
    httpClient: TmdbHttpClient(
      config: const TmdbNetworkConfig(credential: 'fixture'),
      scheduler: PriorityHttpScheduler(),
      httpClient: MockClient((_) async => throw StateError('不应访问外部网络')),
    ),
  ),
  gatewayBuilder: (_) async => gateway,
  computeWorker: const ScrapeComputeWorker(useIsolate: false),
);

void main() {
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
      final gateway = _ControlledGateway();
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
      final pipeline = _pipeline(repo, gateway);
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
    final gateway = _ControlledGateway();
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
    await _pipeline(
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
      final gateway = _ControlledGateway();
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
      final pending = _pipeline(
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
    final gateway = _ControlledGateway();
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
    final pending = _pipeline(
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
      final gateway = _ControlledGateway();
      final pipeline = _pipeline(repo, gateway);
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
      final gateway = _ControlledGateway();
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
      final pipeline = _pipeline(repo, gateway);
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

  for (final season in [0, 1]) {
    test('局部扫描不能用相同母剧和季号覆盖不同 Bangumi 条目，季号 $season', () async {
      final repository = openTestScrapeDatabase().repository;
      const source = MediaSource(
        id: 'dav',
        kind: MediaSourceKind.webdav,
        label: '隔离源',
        location: 'https://fixture.invalid/dav',
      );
      await repository.upsertMediaSource(source);
      for (final id in ['old', 'new']) {
        await repository.upsertWork(
          Work(
            id: id,
            title: '独立作品 $id',
            tmdbId: 42,
            tmdbMediaType: TmdbMediaType.tv,
            matchedSeason: season,
            bangumiId: id == 'old' ? 100 : 200,
          ),
        );
        await repository.upsertMediaVariant(
          MediaVariant(
            id: 'file-$id',
            workId: id,
            sourceId: source.id,
            relativePath: '$id/$id.mkv',
            fileName: '$id.mkv',
            fileSize: 1024,
          ),
        );
      }
      final gateway = _ControlledGateway()..reply.complete([]);
      await pruneMovedOutOfScopeGhostWorks(
        repository: repository,
        gateway: gateway,
        source: source,
        newlyActiveWorkIds: {'new'},
        scopedRoots: ['new'],
      );
      expect(await repository.findWorkById('old'), isNotNull);
      expect(await repository.getVariantsByWork('old'), hasLength(1));
    });
  }

  for (final scenario in [
    '取消',
    '确实缺失',
    '权限错误',
    '目录存在',
    '父目录访问失败',
    '上级目录证实缺失',
    '锁定旧版本',
    '移动旧文件',
    '新增文件',
    '更换源地址',
    '旧作品改名',
    '新作品已移除',
  ]) {
    test('局部清理等待源端目录期间：$scenario', () async {
      final db = openTestScrapeDatabase();
      final repository = db.repository;
      const sourceId = 'fixture-source';
      await repository.upsertMediaSource(
        const MediaSource(
          id: sourceId,
          kind: MediaSourceKind.webdav,
          label: '隔离源',
          location: 'https://fixture.invalid/dav',
        ),
      );
      await repository.upsertWork(const Work(id: 'old', title: '同名作品'));
      await repository.upsertWork(const Work(id: 'new', title: '同名作品'));
      await repository.upsertMediaVariant(
        const MediaVariant(
          id: 'old-file',
          workId: 'old',
          sourceId: sourceId,
          relativePath: 'Old/Anime/episode01.mkv',
          fileName: 'episode01.mkv',
          fileSize: 1,
        ),
      );
      await repository.upsertMediaVariant(
        const MediaVariant(
          id: 'new-file',
          workId: 'new',
          sourceId: sourceId,
          relativePath: 'New/Anime/episode01.mkv',
          fileName: 'episode01.mkv',
          fileSize: 1,
        ),
      );
      await repository.recordPlayback(
        PlaybackRecord(
          id: 'p-old',
          workId: 'old',
          episodeId: 'ep1',
          variantId: 'old-file',
          seasonNumber: 1,
          episodeTitle: '第一集',
          sourceType: MediaSourceKind.webdav,
          playedAt: DateTime.utc(2026),
          positionSeconds: 81,
          durationSeconds: 120,
        ),
      );
      final gateway = _ControlledGateway();
      var cancelled = false;
      final pending = pruneMovedOutOfScopeGhostWorks(
        repository: repository,
        gateway: gateway,
        source: (await repository.findSourceById(sourceId))!,
        newlyActiveWorkIds: {'new'},
        scopedRoots: ['New'],
        isCancelled: () => cancelled,
      );
      expect(await gateway.entered.future, 'Old');
      if (scenario == '取消') cancelled = true;
      final oldFile = (await repository.getVariantsByWork('old')).single;
      if (scenario == '锁定旧版本') {
        await repository.upsertMediaVariant(oldFile.copyWith(workLocked: true));
      }
      if (scenario == '移动旧文件') {
        await repository.upsertMediaVariant(
          oldFile.copyWith(relativePath: 'Old/Other/episode01.mkv'),
        );
      }
      if (scenario == '新增文件') {
        await repository.upsertMediaVariant(
          const MediaVariant(
            id: 'newly-linked',
            workId: 'old',
            sourceId: sourceId,
            relativePath: 'Other/episode02.mkv',
            fileName: 'episode02.mkv',
            fileSize: 2,
          ),
        );
      }
      if (scenario == '更换源地址') {
        final source = (await repository.findSourceById(sourceId))!;
        await repository.upsertMediaSource(
          source.copyWith(location: 'https://fixture.invalid/changed'),
        );
      }
      if (scenario == '旧作品改名') {
        await repository.upsertWork(const Work(id: 'old', title: '另一部作品'));
      }
      if (scenario == '新作品已移除') await repository.deleteWork('new');
      if (scenario == '上级目录证实缺失') {
        gateway.again = (path) async => [];
      }
      if (scenario == '父目录访问失败' || scenario == '上级目录证实缺失') {
        gateway.reply.completeError(
          const SourceAccessException(SourceAccessProblemKind.path, '未能列出目录'),
        );
      } else if (scenario == '权限错误') {
        gateway.reply.completeError(
          const SourceAccessException(
            SourceAccessProblemKind.permission,
            '夹具权限不足',
          ),
        );
      } else {
        gateway.reply.complete([
          if (scenario == '目录存在')
            const RemoteEntry(
              name: 'Anime',
              relativePath: 'Old/Anime',
              isDirectory: true,
            ),
        ]);
      }
      await pending;
      final shouldRetain = scenario != '确实缺失' && scenario != '上级目录证实缺失';
      expect(
        await repository.findWorkById('old'),
        shouldRetain ? isNotNull : isNull,
      );
      expect(
        await repository.getVariantsByWork('old'),
        shouldRetain ? hasLength(scenario == '新增文件' ? 2 : 1) : isEmpty,
      );
      expect(
        (await repository.getPlaybacksByWork('old')).single.positionSeconds,
        81,
      );
      if (scenario == '新作品已移除') {
        expect(await repository.findWorkById('new'), isNull);
        return;
      }
      expect(await repository.findWorkById('new'), isNotNull);
      expect(await repository.getVariantsByWork('new'), hasLength(1));
    });
  }
}
