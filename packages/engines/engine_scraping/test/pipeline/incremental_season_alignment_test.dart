import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart' show RemoteEntry;
import 'package:test/test.dart';

import '../support/controlled_scan_gateway.dart';
import '../support/test_helpers.dart';

const _work = Work(
  id: 'w',
  title: '示例',
  tmdbId: 20,
  tmdbMediaType: TmdbMediaType.tv,
  matchedSeason: 2,
  scrapeStatus: ScrapeStatus.matched,
);
Future<StorageScrapeRepository> _setup(Work work) async {
  final repo = openTestScrapeDatabase().repository;
  await repo.upsertMediaSource(
    const MediaSource(
      id: 's',
      label: '模拟',
      kind: MediaSourceKind.local,
      location: 'D:/模拟',
    ),
  );
  await repo.upsertWork(work);
  return repo;
}

Future<List<String>> _sync(
  StorageScrapeRepository repo,
  Work work,
  List<String> numbers, {
  int fileSize = 734003200,
  bool unavailable = false,
  bool noSummary = false,
  int firstCount = 12,
  String? cloud = 'old',
}) async {
  final paths = <String>[];
  final client = KonataHttpClient(
    config: const KonataNetworkConfig(
      credential: 'fixture',
      tmdbBackupApiBase: '',
      bangumiBackupApiBase: '',
    ),
    scheduler: PriorityHttpScheduler(maxRetries: 0),
    httpClient: MockClient((request) async {
      final path = request.url.path;
      paths.add(path);
      if (unavailable) return jsonResponse({});
      if (path.endsWith('/tv/20')) {
        return jsonResponse({
          'id': 20,
          'name': '示例',
          'seasons': [
            if (!noSummary) ...[
              if (firstCount >= 0)
                {
                  'season_number': 1,
                  'episode_count': firstCount,
                  'name': '第一季',
                },
              {'season_number': 2, 'episode_count': 12, 'name': '第二季'},
            ],
          ],
        });
      }
      if (path.contains('/season/')) {
        final season = int.parse(path.split('/').last);
        return jsonResponse({
          'season_number': season,
          'episodes': [
            for (var n = 1; n <= 12; n++)
              {
                'id': season * 100 + n,
                'season_number': season,
                'episode_number': n,
                'name': '正式标题-$season-$n',
                'overview': '简介-$season-$n',
                'still_path': '/still-$season-$n.jpg',
              },
          ],
        });
      }
      return jsonResponse({});
    }),
  );
  try {
    final tmdb = TmdbService(httpClient: client);
    const compute = ScrapeComputeWorker(useIsolate: false);
    final worker = WorkDirectorySyncService(
      repository: repo,
      tmdbService: tmdb,
      candidateFetcher: ScrapeCandidateFetcher(tmdb),
      persister: ScrapeWorkPersister(repo),
      gatewayBuilder: (_) async => throw StateError('仅测试模拟文件'),
      computeWorker: compute,
    );
    final folders = await compute.groupFiles(
      sourceId: 's',
      files: [
        for (final num in numbers)
          ScannedFileInput(
            relativePath: '示例 S${work.matchedSeason}/示例 - $num.mkv',
            fileName: '示例 - $num.mkv',
            fileSize: fileSize,
            remoteFileId: '$cloud-$num',
            assetKind: AssetKind.video,
          ),
      ],
    );
    await worker.syncMatchedWorkEpisodesOnly(
      work: work,
      folder: folders.single,
    );
  } finally {
    client.close();
  }
  return paths;
}

void main() {
  for (final manual in [false, true]) {
    for (final scoped in [false, true]) {
      test('扫描缺失季表时不改写已有绝对集号，手动锁定 $manual，局部 $scoped', () async {
        final work = _work.copyWith(isManualLocked: manual);
        final repo = await _setup(work);
        await _sync(repo, work, ['13']);
        final prior = (await repo.getEpisodesByWork('w')).single;
        final media = (await repo.findSourceById('s'))!;
        final gateway = ControlledScanGateway()..entered.complete('');
        gateway.again = (dir) async => [
          if (dir.isEmpty)
            const RemoteEntry(
              name: '示例 S2',
              relativePath: '示例 S2',
              isDirectory: true,
            )
          else
            for (final i in [13, 14])
              RemoteEntry(
                name: '示例 - $i.mkv',
                relativePath: '示例 S2/示例 - $i.mkv',
                isDirectory: false,
                size: 734003200,
                remoteFileId: 'old-$i',
              ),
        ];
        final client = KonataHttpClient(
          config: const KonataNetworkConfig(
            credential: 'fixture',
            tmdbBackupApiBase: '',
          ),
          scheduler: PriorityHttpScheduler(maxRetries: 0),
          httpClient: MockClient((_) async => jsonResponse({})),
        );
        try {
          final pipeline = ScrapePipeline(
            repository: repo,
            tmdbService: TmdbService(httpClient: client),
            gatewayBuilder: (_) async => gateway,
            computeWorker: const ScrapeComputeWorker(useIsolate: false),
          );
          final result = await pipeline.scanAndScrapeSource(
            media,
            scanRootsOverride: scoped ? ['示例 S2'] : [],
          );
          expect(result.phase, ScrapePhase.completed);
          expect((await repo.getVariantsByWork('w')), hasLength(2));
          expect(
            (await repo.getEpisodesByWork(
              'w',
            )).any((ep) => ep.hasSameScrapeState(prior)),
            isTrue,
          );
          expect((await repo.findWorkById('w'))!.isManualLocked, manual);
        } finally {
          client.close();
        }
      });
    }
  }
  for (final mode in [
    '缺少第一季',
    '第一季集数为零',
    '重新确认总集数',
    '目录仍按第一季命名',
    '目录仍按第一季命名时断网',
  ]) {
    test('季表内容变化时保护已识别的绝对集号 $mode', () async {
      final auto = mode.startsWith('目录');
      final work = auto ? _work.copyWith(matchedSeason: 1) : _work;
      final repo = await _setup(work);
      await _sync(repo, work, ['13']);
      final old = (await repo.getEpisodesByWork('w')).single;
      expect(old.seasonNumber, 2);
      expect(old.episodeNumber, 1);
      final changed = mode == '重新确认总集数';
      final calls = await _sync(
        repo,
        work,
        ['13', if (!auto) '14'],
        unavailable: mode.contains('断网'),
        firstCount: changed
            ? 6
            : mode == '第一季集数为零'
            ? 0
            : mode == '缺少第一季'
            ? -1
            : 12,
      );
      final episodes = await repo.getEpisodesByWork('w');
      if (changed) {
        expect(episodes.map((e) => e.episodeNumber), unorderedEquals([7, 8]));
      } else {
        expect(episodes.any((ep) => ep.hasSameScrapeState(old)), isTrue);
      }
      if (auto) expect(calls, isEmpty);
    });
  }
  for (final mode in [
    '单集',
    '合并集',
    '两集',
    '暂时断网',
    '新集加入',
    '新集加入时缺季表',
    '新集加入时断网',
    '替换文件',
    '改远端标识',
    '缺少正式标题',
  ]) {
    test('绝对集号的增量同步 $mode', () async {
      final repo = await _setup(_work);
      final first = mode == '合并集'
          ? ['13-14']
          : mode == '两集'
          ? ['13', '14']
          : ['13'];
      final initial = await _sync(repo, _work, first);
      expect(initial, contains(endsWith('/season/2')));
      final episodes = await repo.getEpisodesByWork('w');
      final original = episodes.singleWhere((e) => e.episodeNumber == 1);
      expect(original.title, contains('正式标题-2-1'));
      expect(original.episodeNumberEnd, mode == '合并集' ? 2 : null);
      if (mode == '缺少正式标题') {
        await repo.upsertEpisode(original.copyWith(title: '第 1 话'));
      }
      final additional = mode.startsWith('新集加入');
      final calls = await _sync(
        repo,
        _work,
        [...first, if (additional) '14'],
        unavailable: mode.contains('断网'),
        noSummary: mode.endsWith('缺季表'),
        fileSize: mode == '替换文件' ? 734003201 : 734003200,
        cloud: mode == '改远端标识' ? 'new' : 'old',
      );
      final current = await repo.getEpisodesByWork('w');
      final prior = current.where((ep) => ep.id == original.id);
      expect(prior, hasLength(1));
      expect(prior.single.episodeNumber, 1);
      expect(prior.single.title, original.title);
      expect(prior.single.episodeNumberEnd, original.episodeNumberEnd);
      if (additional || ['替换文件', '改远端标识', '缺少正式标题'].contains(mode)) {
        expect(calls, contains(endsWith('/season/2')));
      } else {
        expect(calls, isEmpty);
      }
      if (mode == '新集加入') {
        expect(current.map((ep) => ep.episodeNumber), unorderedEquals([1, 2]));
      }
    });
  }
}
