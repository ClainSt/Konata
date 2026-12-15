import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_scraping/src/pipeline/ignored_source_paths.dart';
import 'package:engine_scraping/src/pipeline/scoped_ghost_work_pruner.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  late Directory root;
  late MediaSource source;
  late StorageScrapeRepository repo;
  late ScrapePipeline pipeline;
  late List<String> requests;
  late List<String> visited;
  Future<void> Function()? beforeFetch;
  Future<void> Function()? beforeList;

  Future<void> touch(String path) async {
    final file = File('${root.path}/$path');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync([7]);
  }

  Future<void> add(String id, String path) async {
    await touch(path);
    await repo.upsertWork(Work(id: id, title: id));
    await repo.upsertEpisode(
      Episode(id: 'ep-$id', workId: id, seasonNumber: 1, episodeNumber: 1),
    );
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'v-$id',
        workId: id,
        episodeId: 'ep-$id',
        sourceId: 's',
        relativePath: path,
        fileName: path.split('/').last,
        fileSize: 1,
      ),
    );
  }

  setUp(() async {
    final db = openTestScrapeDatabase();
    repo = db.repository;
    root = await Directory.systemTemp.createTemp('konata_ignored_paths_');
    requests = [];
    visited = [];
    beforeFetch = null;
    beforeList = null;
    source = MediaSource(
      id: 's',
      kind: MediaSourceKind.local,
      label: '测试盘',
      location: root.path,
    );
    await repo.upsertMediaSource(source);
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(
        credential: 'fixture',
        tmdbBackupApiBase: '',
        bangumiBackupApiBase: '',
      ),
      scheduler: PriorityHttpScheduler(maxRetries: 0),
      httpClient: MockClient((request) async {
        requests.add(request.url.path);
        await beforeFetch?.call();
        if (request.url.path.endsWith('/movie/73')) {
          return jsonResponse({
            'id': 73,
            'title': '作品',
            'poster_path': '/73.jpg',
          });
        }
        return http.Response('', 404);
      }),
    );
    addTearDown(client.close);
    pipeline = ScrapePipeline(
      repository: repo,
      tmdbService: TmdbService(httpClient: client),
      gatewayBuilder: (src) async => _Probe(src.location, visited, beforeList),
      computeWorker: const ScrapeComputeWorker(useIsolate: false),
    );
  });
  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  for (final partial in [false, true]) {
    test('被忽略路径不参与刮削或失联清理，局部扫描 $partial', () async {
      await add('protected', '合辑/一部作品/正片.mkv');
      await repo.addIgnoredFolder('s', '合辑');
      final result = await pipeline.scanAndScrapeSource(
        source,
        scanRootsOverride: partial ? ['合辑'] : null,
      );
      expect(result.phase, ScrapePhase.completed);
      expect(requests, isEmpty);
      expect(await repo.findWorkById('protected'), isNotNull);
      expect(
        (await repo.getVariantsByWork('protected')).single.id,
        'v-protected',
      );
      expect(
        (await repo.getEpisodesByWork('protected')).single.id,
        'ep-protected',
      );
    });
  }

  test('忽略混合目录里的一部作品不会让相邻作品失去扫描更新', () async {
    await add('gone', '合辑/A.mkv');
    await add('other', '合辑/另一个目录/B.mkv');
    repo.deleteWorkRelations('gone', ignoreFolderOnRescan: true);
    expect(await repo.getIgnoredFolders('s'), ['合辑/A.mkv']);
    expect(await repo.findWorkById('other'), isNotNull);
  });

  test('忽略源根目录中的单个文件能阻止重扫时重新导入', () async {
    await add('gone', '孤立电影.mkv');
    repo.deleteWorkRelations('gone', ignoreFolderOnRescan: true);
    await pipeline.scanAndScrapeSource(source);
    expect(requests, isEmpty);
    expect(await repo.getAllWorks(), isEmpty);
    expect(await repo.getIgnoredFolders('s'), ['孤立电影.mkv']);
  });

  test('分组前剔除特典子目录，保留正片和同前缀目录', () async {
    const folder = '电影 {tmdbmovie-73}';
    await touch('$folder/作品.mkv');
    await touch('$folder/SP/番外.mkv');
    await touch('$folder/SP2/其他.mkv');
    await repo.addIgnoredFolder('s', r'电影 {tmdbmovie-73}\SP\');
    await pipeline.scanAndScrapeSource(source);
    final paths = (await repo.getVariantsBySource(
      's',
    )).map((e) => e.relativePath);
    expect(paths, contains('$folder/作品.mkv'));
    expect(paths, contains('$folder/SP2/其他.mkv'));
    expect(paths, isNot(contains('$folder/SP/番外.mkv')));
  });

  test('被忽略子树在枚举前跳过，相近前缀仍列举', () async {
    await touch('A/Ignore/深层/01.mkv');
    await touch('A/Ignore2/02.mkv');
    await repo.addIgnoredFolder('s', 'A/Ignore');
    await pipeline.scanAndScrapeSource(source);
    expect(visited, isNot(contains('A/Ignore')));
    expect(visited, contains('A/Ignore2'));
    expect(visited, isNot(contains('A/Ignore/深层')));
  });

  test('被忽略作品的单作刷新不枚举、添加或清除文件', () async {
    await add('w', 'A/01.mkv');
    await repo.addIgnoredFolder('s', 'A');
    await touch('A/02.mkv');
    final result = await pipeline.syncSingleWorkDirectory('w');
    expect(result.changed, isFalse);
    expect(await repo.getVariantsByWork('w'), hasLength(1));
    expect(visited, isEmpty);
  });

  test('单作刷新保留未忽略的新集，不捡回同目录已忽略文件', () async {
    await add('w', 'A/01.mkv');
    await touch('A/02.mkv');
    await touch('A/03.mkv');
    await repo.addIgnoredFolder('s', 'A/02.mkv');
    final result = await pipeline.syncSingleWorkDirectory('w');
    expect(result.changed, isTrue);
    expect(
      (await repo.getVariantsByWork('w')).map((e) => e.relativePath),
      unorderedEquals(['A/01.mkv', 'A/03.mkv']),
    );
  });

  test('详情返回前新加入忽略的作品不写回', () async {
    const folder = '电影 {tmdbmovie-73}';
    await touch('$folder/作品.mkv');
    beforeFetch = () async {
      beforeFetch = null;
      await repo.addIgnoredFolder('s', folder);
    };
    await pipeline.scanAndScrapeSource(source);
    expect(requests, isNotEmpty);
    expect(await repo.getAllWorks(), isEmpty);
    expect(await repo.getVariantsBySource('s'), isEmpty);
  });

  test('单部刷新列举时新忽略的文件不被写回', () async {
    await add('w', 'A/01.mkv');
    await touch('A/02.mkv');
    beforeList = () => repo.addIgnoredFolder('s', 'A/02.mkv');
    await pipeline.syncSingleWorkDirectory('w');
    expect((await repo.getVariantsByWork('w')).single.relativePath, 'A/01.mkv');
  });

  test('忽略目录不被收尾同源归并吸收，也不能吸收活动条目', () async {
    await add('old', '封存/01.mkv');
    await add('new', '当前/01.mkv');
    for (final id in ['old', 'new']) {
      await repo.upsertWork(
        Work(
          id: id,
          title: id,
          tmdbId: 73,
          tmdbMediaType: TmdbMediaType.movie,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
    }
    await repo.addIgnoredFolder('s', '封存');
    final result = await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
      repository: repo,
      sourceId: 's',
      focusWorkIds: {'new'},
    );
    expect(result.absorbedIds, isEmpty);
    expect(await repo.findWorkById('old'), isNotNull);
    expect(await repo.findWorkById('new'), isNotNull);
  });

  test('忽略采用分段及来源大小写规则，不覆盖命名接近的其他目录', () async {
    await add('old', '合辑/01.mkv');
    await add('peer', '合辑二/02.mkv');
    repo.deleteWorkRelations('old', ignoreFolderOnRescan: true);
    expect(await repo.getIgnoredFolders('s'), ['合辑']);
  });

  test('局部扫描收尾不访问已忽略的旧目录及其上级', () async {
    await add('old', '分类/老作品/01.mkv');
    await add('new', '新作品/01.mkv');
    for (final id in ['old', 'new']) {
      await repo.upsertWork(
        Work(
          id: id,
          title: id,
          tmdbId: 73,
          tmdbMediaType: TmdbMediaType.movie,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
    }
    await repo.addIgnoredFolder('s', '分类/老作品');
    await pruneMovedOutOfScopeGhostWorks(
      repository: repo,
      gateway: _Probe(root.path, visited, null),
      source: source,
      newlyActiveWorkIds: {'new'},
      scopedRoots: ['新作品'],
    );
    expect(visited, isEmpty);
    expect(await repo.findWorkById('old'), isNotNull);
  });

  test('同数目的路径被替换仍以最新规则为准', () async {
    await repo.addIgnoredFolder('s', '第一部');
    final previous = IgnoredSourcePaths(
      source,
      await repo.getIgnoredFolders('s'),
    );
    await repo.runInTransaction(() async {
      await repo.removeIgnoredFolder('s', '第一部');
      await repo.addIgnoredFolder('s', '第二部');
    });
    final next = previous.recheck(source, await repo.getIgnoredFolders('s'));
    expect(next.contains('第二部/01.mkv'), isTrue);
    expect(next.contains('第一部/01.mkv'), isFalse);
  });

  test('本机盘与共享盘兼容大小写，远程与授权目录区分大小写', () {
    for (final (kind, location, fold) in [
      (MediaSourceKind.local, r'D:\媒体', true),
      (MediaSourceKind.local, 'content://provider/root', false),
      (MediaSourceKind.local, '/storage/emulated/0', false),
      (MediaSourceKind.smb, 'smb://fixture.invalid/share', true),
      (MediaSourceKind.webdav, 'https://fixture.invalid/dav', false),
    ]) {
      final rule = IgnoredSourcePaths(
        MediaSource(id: 's', kind: kind, location: location, label: '示例'),
        ['//ABC/Show/'],
      );
      expect(rule.contains(r'ABC\Show\1.mkv'), isTrue);
      expect(rule.contains('abc/Show/1.mkv'), fold);
      expect(rule.contains('ABC/Show2/1.mkv'), isFalse);
    }
  });
  test('共享目录忽略原文件后，邻作仍能更新，取消忽略可重新发现', () async {
    await add('gone', 'A/01.mkv');
    await add('keep', 'A/02.mkv');
    repo.deleteWorkRelations('gone', ignoreFolderOnRescan: true);
    await pipeline.scanAndScrapeSource(source);
    expect((await repo.getVariantsBySource('s')).map((e) => e.relativePath), [
      'A/02.mkv',
    ]);
    await repo.removeIgnoredFolder('s', 'A/01.mkv');
    await pipeline.scanAndScrapeSource(source);
    expect(
      (await repo.getVariantsBySource('s')).map((e) => e.relativePath),
      unorderedEquals(['A/02.mkv', 'A/01.mkv']),
    );
  });
}

final class _Probe implements MediaSourceGateway {
  _Probe(String root, this.visited, this.onList)
    : _local = TestLocalSourceGateway(rootPath: root);
  final List<String> visited;
  final Future<void> Function()? onList;
  final TestLocalSourceGateway _local;
  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    await onList?.call();
    visited.add(relativePath);
    return _local.listDirectory(relativePath);
  }

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) => _local.readTextFile(relativePath, maxBytes: maxBytes);
  @override
  Future<String?> testConnection() => _local.testConnection();
  @override
  Future<void> close() => _local.close();
}
