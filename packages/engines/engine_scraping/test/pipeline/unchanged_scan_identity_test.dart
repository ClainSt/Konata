import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/controlled_scan_gateway.dart';
import '../support/test_helpers.dart';

void main() {
  for (final mode in [
    '一致',
    '未绑定',
    '此前绑错',
    '人工保护',
    '失效条目',
    '未分集',
    '找不到分集',
    '锁定的空位',
    '单部刷新未分集',
    '单部刷新找不到分集',
    '关联错误作品',
    '保护作品资料',
    '自动匹配错误响应',
    '文件变更保留锁定空位',
    '手动锁定分集未变',
    '已有电影数据库绑定',
    '单部刷新文件变更保留锁定空位',
  ]) {
    test('扫描时核对显式条目与分集归属 $mode', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const source = MediaSource(
        id: 's',
        kind: MediaSourceKind.local,
        label: '模拟',
        location: 'D:/模拟',
      );
      await repo.upsertMediaSource(source);
      final invalid = ['失效条目', '自动匹配错误响应'].contains(mode);
      final protect = ['人工保护', '保护作品资料', '已有电影数据库绑定'].contains(mode);
      final wrong = mode == '此前绑错' || protect || invalid;
      final emptyLock = mode == '锁定的空位' || mode.endsWith('保留锁定空位');
      final locked = emptyLock || mode == '手动锁定分集未变';
      final previous = mode == '未绑定'
          ? null
          : wrong
          ? 11
          : 23;
      final manual = mode == '人工保护';
      const title = '北风吹过山岗';
      const dir = '$title {bgm-23}';
      const file = '$title - 01.mkv';
      const path = '$dir/$file';
      const other = Work(id: 'other', title: '其他作品');
      await repo.upsertWork(
        Work(
          id: 'w',
          title: title,
          bangumiId: previous,
          posterPath: 'https://fixture.invalid/poster.jpg',
          scrapeStatus: ScrapeStatus.matched,
          isManualLocked: manual,
          metadataLocked: mode == '保护作品资料',
          tmdbId: mode == '已有电影数据库绑定' ? 77 : null,
          tmdbMediaType: mode == '已有电影数据库绑定' ? TmdbMediaType.tv : null,
        ),
      );
      final loose = mode.endsWith('未分集') || emptyLock;
      final broken = mode.endsWith('找不到分集');
      final foreign = mode == '关联错误作品';
      if (foreign) await repo.upsertWork(other);
      if (!loose) {
        await repo.upsertEpisode(
          Episode(
            id: 'ep1',
            workId: foreign ? 'other' : 'w',
            seasonNumber: 1,
            episodeNumber: 1,
            title: '银色的早晨',
          ),
        );
      }
      await repo.upsertMediaVariant(
        MediaVariant(
          id: 'v',
          workId: 'w',
          episodeId: loose ? null : 'ep1',
          sourceId: 's',
          relativePath: path,
          fileName: file,
          fileSize: 734003200,
          mappingLocked: locked,
        ),
      );
      if (broken) {
        db.bundle.library.engine.execute(
          "UPDATE episodes SET deleted_at_ms=1 WHERE id='ep1'",
        );
      }
      final gateway = ControlledScanGateway()..entered.complete('');
      gateway.again = (root) async => [
        if (root.isEmpty)
          const RemoteEntry(name: dir, relativePath: dir, isDirectory: true)
        else
          RemoteEntry(
            name: file,
            relativePath: path,
            isDirectory: false,
            size: mode.endsWith('保留锁定空位') ? 800000000 : 734003200,
          ),
      ];
      final calls = <String>[];
      final client = KonataHttpClient(
        config: const KonataNetworkConfig(
          credential: '',
          bangumiBackupApiBase: '',
          tmdbBackupApiBase: '',
        ),
        scheduler: PriorityHttpScheduler(maxRetries: 0),
        httpClient: MockClient((request) async {
          final path = request.url.path;
          calls.add(path);
          if (mode == '失效条目') return jsonResponse({});
          if (path.endsWith('/subjects/23')) {
            return jsonResponse({
              'id': mode == '自动匹配错误响应' ? 24 : 23,
              'type': 2,
              'name': title,
              'name_cn': title,
              'eps': 12,
              'date': '2026-01-01',
              'images': {'large': 'https://fixture.invalid/p.jpg'},
            });
          }
          if (path.endsWith('/episodes')) {
            return jsonResponse({
              'total': 1,
              'data': [
                {'id': 400, 'ep': 1, 'sort': 1, 'type': 0, 'name_cn': '银色的早晨'},
              ],
            });
          }
          return jsonResponse({'data': <Object>[], 'results': <Object>[]});
        }),
      );
      try {
        final pipeline = ScrapePipeline(
          repository: repo,
          tmdbService: TmdbService(httpClient: client),
          bangumiService: BangumiService(httpClient: client),
          gatewayBuilder: (_) async => gateway,
          computeWorker: const ScrapeComputeWorker(useIsolate: false),
        );
        if (mode.startsWith('单部刷新')) {
          await pipeline.syncSingleWorkDirectory('w');
        } else {
          final progress = await pipeline.scanAndScrapeSource(source);
          expect(progress.phase, ScrapePhase.completed);
        }
        final actual = (await repo.findWorkById('w'))!;
        if (['未绑定', '此前绑错'].contains(mode) || invalid) {
          expect(calls, contains(endsWith('/subjects/23')));
        } else if (protect || ['一致', '锁定的空位', '手动锁定分集未变'].contains(mode)) {
          expect(calls, isEmpty);
        }
        expect(actual.bangumiId, protect || invalid ? 11 : 23);
        if (mode == '已有电影数据库绑定') expect(actual.tmdbId, 77);
        final media = (await repo.getVariantsByWork('w')).single;
        expect(media.id, 'v');
        if (mode.endsWith('保留锁定空位')) expect(media.fileSize, 800000000);
        if (emptyLock) {
          expect(media.episodeId, isNull);
          expect(media.mappingLocked, isTrue);
        } else {
          if (locked) expect(media.mappingLocked, isTrue);
          final ep = (await repo.getEpisodesByWork('w')).single;
          expect(ep.episodeNumber, 1);
          expect(media.episodeId, ep.id);
        }
        if (foreign) {
          expect((await repo.getEpisodesByWork('other')).single.id, 'ep1');
        }
      } finally {
        client.close();
      }
    });
  }
}
