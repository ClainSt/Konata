import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_scraping/src/pipeline/scoped_ghost_work_pruner.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/controlled_scan_gateway.dart';
import '../support/test_helpers.dart';

void main() {
  for (final mode in [
    '父目录临时漏列',
    '子目录无权限',
    '子目录临时为空',
    '确实迁移',
    '父级也丢失',
    '同名不同年份',
    '长文件名大小不同',
    '手选海报',
    '复查中新作忽略',
    '复查中旧作变更',
    '复查中新作品变更',
    '合并不同季',
    '候选在范围外',
    '文件路径越界',
    '源更新',
    '取消后不再请求',
  ]) {
    test('局部扫描不会清除仍有用途的旧索引 $mode', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const source = MediaSource(
        id: 's',
        kind: MediaSourceKind.webdav,
        label: '隔离',
        location: 'https://fixture.invalid/dav',
      );
      await repo.upsertMediaSource(source);
      const oldDir = '旧版/作品';
      final long = mode == '长文件名大小不同';
      final name = long ? '[WEB-DL] Episode 01.mkv' : '01.mkv';
      for (final id in ['old', 'new']) {
        final old = id == 'old';
        final path = old ? (mode == '文件路径越界' ? '../旧版/作品' : oldDir) : '新版/作品';
        await repo.upsertWork(
          Work(
            id: id,
            title: long ? id : '同一标题',
            year: old && mode == '同名不同年份' ? 2017 : 2026,
            matchedSeason: old && mode == '合并不同季' ? 2 : 1,
            posterLocked: old && mode == '手选海报',
            posterPath: old && mode == '手选海报' ? 'poster.jpg' : null,
          ),
        );
        await repo.upsertMediaVariant(
          MediaVariant(
            id: 'v$id',
            workId: id,
            sourceId: 's',
            relativePath: '$path/$name',
            fileName: name,
            fileSize: old && long ? 234 : 345,
          ),
        );
      }
      final gateway = ControlledScanGateway();
      final calls = <String>[];
      var cancelled = false;
      Future<List<RemoteEntry>> list(String dir) async {
        calls.add(dir);
        if (dir == '旧版') {
          if (mode == '复查中新作忽略') await repo.addIgnoredFolder('s', '新版');
          if (mode == '复查中旧作变更' || mode == '复查中新作品变更') {
            final id = mode == '复查中旧作变更' ? 'old' : 'new';
            final w = (await repo.findWorkById(id))!;
            await repo.upsertWork(w.copyWith(overview: '待保存的资料'));
          }
          if (mode == '源更新') {
            await repo.upsertMediaSource(
              source.copyWith(location: 'https://fixture.invalid/changed'),
            );
          }
          if (mode == '取消后不再请求') cancelled = true;
          if (mode == '父级也丢失') {
            throw const SourceAccessException(
              SourceAccessProblemKind.path,
              '目录不存在',
            );
          }
          return [];
        }
        if (dir.isEmpty) return [];
        if (mode == '父目录临时漏列') {
          return [
            RemoteEntry(
              name: name,
              relativePath: '$dir/$name',
              isDirectory: false,
              size: 345,
            ),
          ];
        }
        if (mode == '子目录无权限') {
          throw const SourceAccessException(
            SourceAccessProblemKind.permission,
            '读取受限',
          );
        }
        if (mode == '子目录临时为空') return [];
        throw const SourceAccessException(
          SourceAccessProblemKind.path,
          '目录不存在',
        );
      }

      gateway.entered.complete('');
      gateway.again = list;
      await pruneMovedOutOfScopeGhostWorks(
        repository: repo,
        gateway: gateway,
        source: source,
        newlyActiveWorkIds: {'new'},
        scopedRoots: [mode == '候选在范围外' ? '无关' : '新版'],
        isCancelled: () => cancelled,
      );
      final keep = !['确实迁移', '父级也丢失'].contains(mode);
      expect(await repo.findWorkById('old'), keep ? isNotNull : isNull);
      expect(await repo.getVariantsByWork('old'), hasLength(keep ? 1 : 0));
      expect(await repo.getVariantsByWork('new'), hasLength(1));
      if (mode == '取消后不再请求') expect(calls, ['旧版']);
      if ([
        '文件路径越界',
        '候选在范围外',
        '手选海报',
        '同名不同年份',
        '合并不同季',
        '长文件名大小不同',
      ].contains(mode)) {
        expect(calls, isEmpty);
      }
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
      final gateway = ControlledScanGateway()..reply.complete([]);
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
    '上级目录漏列但子目录仍可读',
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
      final gateway = ControlledScanGateway();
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
      final missingAncestor =
          scenario == '上级目录证实缺失' || scenario == '上级目录漏列但子目录仍可读';
      if (missingAncestor) {
        gateway.again = (path) async {
          if (path.isEmpty || scenario == '上级目录漏列但子目录仍可读') return [];
          throw const SourceAccessException(
            SourceAccessProblemKind.path,
            '旧目录已迁移',
          );
        };
      }
      if (scenario == '父目录访问失败' || missingAncestor) {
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
