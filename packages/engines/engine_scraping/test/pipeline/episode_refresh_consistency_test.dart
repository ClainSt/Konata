import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

const _work = Work(
  id: 'w',
  title: '作品',
  tmdbId: 20,
  tmdbMediaType: TmdbMediaType.tv,
  matchedSeason: 1,
  bangumiId: 100,
  scrapeStatus: ScrapeStatus.matched,
);
const _episode = TmdbEpisodeDetail(
  seasonNumber: 1,
  episodeNumber: 1,
  title: '星空下的约定',
  overview: '第一集的故事',
  stillPath: '/frame.jpg',
);

Future<LibraryRepository> _setup() async {
  final repo = openTestScrapeDatabase().repository;
  await repo.upsertMediaSource(
    const MediaSource(
      id: 's',
      label: '模拟',
      kind: MediaSourceKind.local,
      location: 'D:/模拟',
    ),
  );
  await repo.upsertWork(_work);
  return repo;
}

GroupedWorkFolder _folder({
  int size = 111,
  String cloud = 'remote',
  String suffix = '01',
}) {
  final file = '作品 - $suffix.mkv';
  return DirectoryGrouper.groupFiles(
    sourceId: 's',
    files: [
      ScannedFileInput(
        relativePath: '作品/$file',
        fileName: file,
        fileSize: size,
        remoteFileId: cloud,
        assetKind: AssetKind.video,
      ),
    ],
  ).single;
}

Future<void> _rescan(
  LibraryRepository repo, {
  int size = 111,
  String cloud = 'remote',
  String suffix = '01',
  List<TmdbEpisodeDetail> episodes = const [],
  List<BangumiEpisodeEntry> bangumi = const [],
}) => ScrapeWorkPersister(repo).syncEpisodesAndVariants(
  work: _work,
  folder: _folder(size: size, cloud: cloud, suffix: suffix),
  tmdbEpisodes: episodes,
  bangumiEpisodes: bangumi,
);

Future<List<String>> _syncTimes(
  LibraryRepository repo,
  Work work,
  int rounds, {
  String suffix = '01',
}) async {
  final paths = <String>[];
  for (var i = 0; i < rounds; i++) {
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
        if (path.endsWith('/tv/20')) {
          return jsonResponse({
            'id': 20,
            'name': '作品',
            'seasons': [
              {'season_number': 1, 'episode_count': 3, 'name': '第一季'},
            ],
          });
        }
        if (path.endsWith('/season/1')) {
          return jsonResponse({
            'season_number': 1,
            'episodes': [
              for (var n = 1; n <= 3; n++)
                {
                  'id': 400 + n,
                  'season_number': 1,
                  'episode_number': n,
                  'name': '正式第$n话',
                },
            ],
          });
        }
        if (path.endsWith('/episodes')) {
          return jsonResponse({
            'total': 3,
            'data': [
              for (var n = 1; n <= 3; n++)
                {
                  'id': 300 + n,
                  'ep': n,
                  'sort': n,
                  'type': 0,
                  'name_cn': '正式第$n话',
                },
            ],
          });
        }
        return jsonResponse({'data': <Object>[]});
      }),
    );
    try {
      final tmdb = TmdbService(httpClient: client);
      final worker = WorkDirectorySyncService(
        repository: repo,
        tmdbService: tmdb,
        candidateFetcher: ScrapeCandidateFetcher(
          tmdb,
          bangumiService: BangumiService(httpClient: client),
        ),
        persister: ScrapeWorkPersister(repo),
        gatewayBuilder: (_) async => throw StateError('本测试只读取模拟文件清单'),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );
      await worker.syncMatchedWorkEpisodesOnly(
        work: work,
        folder: _folder(suffix: suffix),
      );
    } finally {
      client.close();
    }
  }
  return paths;
}

void main() {
  for (final mode in ['本作', '他作', '本作合并集']) {
    test('重扫不覆盖$mode已占用的分集主键', () async {
      final repo = await _setup();
      final foreign = mode == '他作';
      final owner = foreign ? 'other' : 'w';
      if (foreign) {
        await repo.upsertWork(const Work(id: 'other', title: '独立作品'));
      }
      final id = ScrapeWorkPersister.deterministicId('w::main:1:1::');
      final range = mode == '本作合并集';
      await repo.upsertEpisode(
        Episode(
          id: id,
          workId: owner,
          seasonNumber: 1,
          episodeNumber: range ? 1 : 9,
          episodeNumberEnd: range ? 3 : null,
          title: '保留分集',
        ),
      );
      await repo.upsertMediaVariant(
        MediaVariant(
          id: 'original',
          workId: owner,
          sourceId: 's',
          episodeId: id,
          relativePath: '作品/原文件.mkv',
          fileName: '原文件.mkv',
          fileSize: 1000,
          mappingLocked: true,
        ),
      );
      if (foreign) {
        await expectLater(
          _rescan(repo, episodes: const [_episode]),
          throwsA(isA<ScrapeWorkConflict>()),
        );
        expect(await repo.getVariantsByWork('w'), isEmpty);
      } else {
        await _rescan(repo, episodes: const [_episode]);
        final added = (await repo.getVariantsByWork(
          'w',
        )).singleWhere((v) => v.id != 'original');
        expect(added.episodeId, isNot(id));
        await _rescan(repo, episodes: const [_episode]);
        expect(
          (await repo.findVariantById(added.id))!.episodeId,
          added.episodeId,
        );
      }
      final old = (await repo.getEpisodesByWork(
        owner,
      )).singleWhere((ep) => ep.id == id);
      expect(old.title, '保留分集');
      expect(old.episodeNumber, range ? 1 : 9);
      expect(old.episodeNumberEnd, range ? 3 : null);
    });
  }
  for (final mode in ['同源', '异源']) {
    test('重扫不覆盖$mode另一文件占用的标识', () async {
      final repo = await _setup();
      await repo.upsertWork(const Work(id: 'other', title: '独立作品'));
      await repo.upsertMediaSource(
        const MediaSource(
          id: 'alt',
          label: '另一个来源',
          kind: MediaSourceKind.local,
          location: 'D:/另一个模拟源',
        ),
      );
      final id = ScrapeWorkPersister.deterministicId('s::作品/作品 - 01.mkv');
      await repo.upsertMediaVariant(
        MediaVariant(
          id: id,
          workId: 'other',
          sourceId: mode == '同源' ? 's' : 'alt',
          relativePath: '另一个目录/已占用.mkv',
          fileName: '已占用.mkv',
          fileSize: 456,
        ),
      );
      await expectLater(
        _rescan(repo, episodes: const [_episode]),
        throwsA(isA<ScrapeWorkConflict>()),
      );
      expect(await repo.getVariantsByWork('w'), isEmpty);
      expect(await repo.getEpisodesByWork('w'), isEmpty);
      expect((await repo.findVariantById(id))!.fileName, '已占用.mkv');
    });
  }
  for (final change in ['另一作品', '同剧异季', '切到其他番组']) {
    test('重新绑定到$change时不复制旧剧集资料', () async {
      final repo = await _setup();
      await _rescan(repo, episodes: const [_episode]);
      final next = switch (change) {
        '另一作品' => _work.copyWith(tmdbId: 21),
        '同剧异季' => _work.copyWith(matchedSeason: 2),
        _ => const Work(id: 'w', title: '作品', bangumiId: 111),
      };
      await repo.upsertWork(next);
      await ScrapeWorkPersister(repo).syncEpisodesAndVariants(
        work: next,
        previousWork: _work,
        folder: _folder(),
        tmdbEpisodes: const [],
      );
      final row = (await repo.getEpisodesByWork('w')).single;
      expect(row.title, isNot(_episode.title));
      expect(row.stillPath, isNull);
      expect(row.overview, isNull);
    });
  }
  test('合并集只返回第一集资料时不缩短已有标题', () async {
    final repo = await _setup();
    await _rescan(
      repo,
      suffix: '01-02',
      episodes: const [
        _episode,
        TmdbEpisodeDetail(
          seasonNumber: 1,
          episodeNumber: 2,
          title: '不同的旅程',
          overview: '第二集的故事',
        ),
      ],
    );
    final first = (await repo.getEpisodesByWork('w')).single;
    final file = _folder(suffix: '01-02');
    expect(first.episodeNumberEnd, 2);
    expect(file.mainEpisodeNumbers, [1, 2]);
    expect(first.title, contains('不同的旅程'));
    expect(first.overview, contains('第二集的故事'));
    await _rescan(repo, suffix: '01-02', episodes: const [_episode]);
    final next = (await repo.getEpisodesByWork('w')).single;
    expect(next.title, first.title);
    expect(next.overview, first.overview);
  });
  test('完整的合并集同步不重复请求末集', () async {
    final repo = await _setup();
    await _rescan(
      repo,
      suffix: '01-02',
      episodes: const [
        _episode,
        TmdbEpisodeDetail(
          seasonNumber: 1,
          episodeNumber: 2,
          title: '不同的旅程',
          overview: '第二集的故事',
        ),
      ],
    );
    expect(await _syncTimes(repo, _work, 3, suffix: '01-02'), isEmpty);
    expect((await repo.getEpisodesByWork('w')).single.episodeNumberEnd, 2);
  });
  test('其他季同集号的标题不能让本季跳过同步', () async {
    final repo = await _setup();
    await _rescan(repo);
    await repo.upsertEpisode(
      const Episode(
        id: 'other',
        workId: 'w',
        seasonNumber: 2,
        episodeNumber: 1,
        title: '第二季开篇',
      ),
    );
    final calls = await _syncTimes(repo, _work, 1);
    expect(calls.any((p) => p.endsWith('/season/1')), isTrue);
    expect(
      (await repo.getEpisodesByWork(
        'w',
      )).singleWhere((e) => e.seasonNumber == 1).title,
      '正式第1话',
    );
  });
  test('内容含本季编号时不使用别的文件来源同路径的记录', () async {
    final repo = await _setup();
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'alt',
        label: '模拟2',
        kind: MediaSourceKind.local,
        location: 'D:/模拟2',
      ),
    );
    await repo.upsertEpisode(
      const Episode(
        id: 'ep',
        workId: 'w',
        seasonNumber: 1,
        episodeNumber: 1,
        title: '本季开篇',
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'alt-video',
        sourceId: 'alt',
        workId: 'w',
        episodeId: 'ep',
        fileName: '作品 - 01.mkv',
        relativePath: '作品/作品 - 01.mkv',
        fileSize: 167,
      ),
    );
    final calls = await _syncTimes(repo, _work, 1);
    expect(calls.any((p) => p.endsWith('/season/1')), isTrue);
    expect(await repo.getVariantsByWork('w'), hasLength(2));
  });
  test('已有分集可以从真实的新标题和剧照得到更新', () async {
    final repo = await _setup();
    await _rescan(repo, episodes: const [_episode]);
    await _rescan(
      repo,
      episodes: const [
        TmdbEpisodeDetail(
          seasonNumber: 1,
          episodeNumber: 1,
          title: '修订集名',
          overview: '修订介绍',
          stillPath: '/update.jpg',
        ),
      ],
    );
    final ep = (await repo.getEpisodesByWork('w')).single;
    expect(ep.title, '修订集名');
    expect(ep.overview, '修订介绍');
    expect(ep.stillPath, '/update.jpg');
  });
  for (final bgm in [true, false]) {
    test('资料完整的分集连续增量同步不重复拉取详情和分集 $bgm', () async {
      final repo = await _setup();
      final work = bgm
          ? const Work(
              id: 'w',
              title: '作品',
              bangumiId: 100,
              scrapeStatus: ScrapeStatus.matched,
            )
          : _work;
      await repo.upsertWork(work);
      await _rescan(repo, episodes: const [_episode]);
      final paths = await _syncTimes(repo, work, 7);
      expect(paths, isEmpty);
      expect((await repo.getEpisodesByWork('w')).single.title, _episode.title);
      final added = await _syncTimes(repo, work, 1, suffix: '02');
      expect(
        added.any((item) => item.endsWith(bgm ? '/episodes' : '/season/1')),
        isTrue,
      );
      expect(
        (await repo.getEpisodesByWork(
          'w',
        )).singleWhere((ep) => ep.episodeNumber == 2).title,
        '正式第2话',
      );
    });
  }
  test('新增一集若远端未补齐，已有集名不退回占位名称', () async {
    final repo = await _setup();
    await _rescan(repo, episodes: const [_episode]);
    final folder = DirectoryGrouper.groupFiles(
      sourceId: 's',
      files: [
        for (final n in ['01', '02'])
          ScannedFileInput(
            relativePath: '作品/作品 - $n.mkv',
            fileName: '作品 - $n.mkv',
            fileSize: 111,
            remoteFileId: 'remote',
            assetKind: AssetKind.video,
          ),
      ],
    ).single;
    await ScrapeWorkPersister(repo).syncEpisodesAndVariants(
      work: _work,
      folder: folder,
      tmdbEpisodes: const [],
    );
    final eps = await repo.getEpisodesByWork('w');
    expect(
      eps.singleWhere((ep) => ep.episodeNumber == 1).title,
      _episode.title,
    );
    expect(
      eps.singleWhere((ep) => ep.episodeNumber == 2).title,
      isNot(_episode.title),
    );
  });
  for (final mode in ['原文件', '替换大小', '替换标识']) {
    test('重新扫描不丢失同一文件的编码，其他文件不继承 $mode', () async {
      final repo = await _setup();
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'video',
          workId: 'w',
          sourceId: 's',
          fileName: '作品 - 01.mkv',
          relativePath: '作品/作品 - 01.mkv',
          fileSize: 111,
          remoteFileId: 'remote',
          videoCodec: 'HEVC',
          bitDepth: '10bit',
          audioCodec: 'FLAC',
          resolution: '3840x2160',
          releaseGroup: '字幕组',
        ),
      );
      await _rescan(
        repo,
        size: mode == '替换大小' ? 112 : 111,
        cloud: mode == '替换标识' ? 'other' : 'remote',
      );
      final item = (await repo.getVariantsByWork('w')).single;
      expect(item.videoCodec, mode == '原文件' ? 'HEVC' : isNull);
      expect(item.bitDepth, mode == '原文件' ? '10bit' : isNull);
      expect(item.audioCodec, mode == '原文件' ? 'FLAC' : isNull);
      expect(item.resolution, mode == '原文件' ? '3840x2160' : isNull);
      expect(item.releaseGroup, mode == '原文件' ? '字幕组' : isNull);
    });
  }
  for (final mode in ['轻量重扫', '空白返回', '仅换简介', '远端缺剧照', '部分分集', '占位标题']) {
    test('已匹配分集仅按实际获得的资料更新 $mode', () async {
      final repo = await _setup();
      await _rescan(repo, episodes: const [_episode]);
      final first = (await repo.getEpisodesByWork('w')).single;
      expect(first.title, _episode.title);
      await _rescan(
        repo,
        episodes: [
          if (mode != '轻量重扫')
            TmdbEpisodeDetail(
              seasonNumber: 1,
              episodeNumber: mode == '部分分集' ? 2 : 1,
              title: mode == '空白返回'
                  ? ' '
                  : mode == '占位标题'
                  ? 'Episode 1'
                  : _episode.title,
              stillPath: mode == '空白返回'
                  ? ' '
                  : mode == '远端缺剧照'
                  ? null
                  : _episode.stillPath,
              overview: mode == '空白返回'
                  ? ' '
                  : mode == '仅换简介'
                  ? '修订后的介绍'
                  : null,
            ),
        ],
      );
      final ep = (await repo.getEpisodesByWork('w')).single;
      expect(ep.id, first.id);
      expect(ep.title, first.title);
      expect(ep.overview, mode == '仅换简介' ? '修订后的介绍' : first.overview);
      expect(ep.stillPath, first.stillPath);
    });
  }
}
