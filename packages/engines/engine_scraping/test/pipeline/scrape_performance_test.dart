import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_scraping/src/pipeline/scrape_performance.dart' show ScrapeMeter;
import 'package:engine_sources/engine_sources.dart' show KonataHttpClient, RequestAttempts;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

class _CountingBuckets extends MapView<String, List<ScannedFileInput>> {
  _CountingBuckets(super.map);
  int enumerations = 0;

  @override
  Iterable<String> get keys {
    enumerations++;
    return super.keys;
  }
}

void main() {
  test('合集附属文件按路径层级归属，千部同级作品不逐部重扫目录表', () {
    ScannedFileInput entry(String dir, String name, AssetKind kind) =>
        ScannedFileInput(relativePath: '$dir/$name', fileName: name, fileSize: 1, assetKind: kind);
    final extra = entry('动画/星空', 'Scans/01.jpg', AssetKind.scanGallery);
    const child = '动画/星空/蓝光/Season 1';
    const similar = '动画/星空续作';
    final buckets = _CountingBuckets({
      '动画/星空': [extra],
      child: [entry(child, '01.mkv', AssetKind.video)],
      similar: [entry(similar, '02.mkv', AssetKind.video)],
      for (var i = 0; i < 1000; i++) '动画/作品$i': [entry('动画/作品$i', '01.mkv', AssetKind.video)],
    });
    final result = CollectionAssetRouter.foldParentCollectionExtras(buckets);
    expect(result.physicalRootByBucket, {child: '动画/星空'});
    expect(buckets[child], contains(extra));
    expect(buckets[similar], hasLength(1));
    expect(buckets.containsKey('动画/星空'), isFalse);
    expect(buckets.enumerations, lessThanOrEqualTo(3));
  });

  test('大库同轮搜索和关联不被详情挤出，跨轮与手动操作重新请求', () async {
    var searches = 0;
    var links = 0;
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(bangumiBackupApiBase: ''),
      httpClient: MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/search/subjects')) {
          searches++;
          return http.Response('{"data":[{"id":$searches}]}', 200);
        }
        if (path.endsWith('/subjects')) {
          links++;
          return http.Response('[{"id":$links,"relation":"sequel"}]', 200);
        }
        return http.Response('{"id":${req.url.pathSegments.last}}', 200);
      }),
    );
    addTearDown(client.close);
    final service = BangumiService(httpClient: client);
    for (var round = 1; round <= 2; round++) {
      final meter = ScrapeMeter();
      await meter.run(() async {
        expect((await service.searchSubjects('星空')).single.id, round);
        expect((await service.getRelatedSubjects(8)).single.id, round);
        for (var i = 1; i <= 260; i++) {
          await service.getSubjectDetail(i);
        }
        expect((await service.searchSubjects('星空')).single.id, round);
        expect((await service.getRelatedSubjects(8)).single.id, round);
      });
      expect(meter.snapshot().hits, 2);
    }
    expect((await service.searchSubjects('星空', priority: RequestPriority.interactive)).single.id, 3);
    expect((await service.getRelatedSubjects(8, priority: RequestPriority.interactive)).single.id, 3);
  });

  test('关联失败只合并在途请求，后续可以补查，成功的空列表也可复用', () async {
    var calls = 0;
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(bangumiBackupApiBase: ''),
      httpClient: MockClient((req) async {
        if (++calls == 1) throw TimeoutException('关联超时');
        return http.Response('[]', 200);
      }),
    );
    addTearDown(client.close);
    final service = BangumiService(httpClient: client);
    await ScrapeMeter().run(() async {
      await Future.wait([
        for (var i = 0; i < 3; i++) expectLater(service.getRelatedSubjects(8), throwsA(isA<TimeoutException>())),
      ]);
      expect(calls, 1);
      expect(await service.getRelatedSubjects(8), isEmpty);
      expect(await service.getRelatedSubjects(8), isEmpty);
      expect(calls, 2);
    });
  });

  test('扫描搜索缓存按条目数淘汰，常用词保留，关联列表不受影响', () async {
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(bangumiBackupApiBase: ''),
      httpClient: MockClient((req) async {
        if (req.url.path.endsWith('/search/subjects')) {
          return http.Response(
            jsonEncode({
              'data': [
                for (var i = 1; i <= 10; i++) {'id': i},
              ],
            }),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );
    addTearDown(client.close);
    final service = BangumiService(httpClient: client);
    final meter = ScrapeMeter();
    await meter.run(() async {
      await service.getRelatedSubjects(8);
      for (var i = 0; i < 240; i++) {
        await service.searchSubjects('星空$i');
      }
      expect(await service.searchSubjects('星空0'), hasLength(10));
      await service.searchSubjects('星空240');
      await service.searchSubjects('星空1');
      await service.searchSubjects('星空0');
      await service.getRelatedSubjects(8);
    });
    final stats = meter.snapshot();
    expect(stats.requests['bangumi · 搜索']?.count, 242);
    expect(stats.requests['bangumi · 关联']?.count, 1);
    expect(stats.hits, 3);
  });

  test('分段时间守恒，取消不污染已完成作品的均值和慢榜', () async {
    final m = ScrapeMeter();
    m.enter('目录扫描');
    final before = m.snapshot();
    m.enter('逐部刮削');
    await m.work('已取消', () async => 1, isCancelled: () => true);
    final result = m.snapshot();
    expect(result.workMicros, 0);
    expect(result.slowest, isEmpty);
    expect(before.phases.containsKey('逐部刮削'), isFalse);
    expect(result.phases.values.reduce((a, b) => a + b), result.elapsed.inMicroseconds);
  });

  test('分集小样本复用同类型完整请求，保留数量和类型范围', () async {
    var calls = 0;
    final client = KonataHttpClient(
      config: const TmdbNetworkConfig(credential: 'fixture'),
      httpClient: MockClient((request) async {
        calls++;
        return http.Response(
          jsonEncode({
            'data': [
              for (var i = 1; i <= 8; i++) {'id': i},
            ],
          }),
          200,
        );
      }),
    );
    final service = BangumiService(httpClient: client);
    final results = await Future.wait([service.getSubjectEpisodes(1), service.getSubjectEpisodes(1, limit: 5)]);
    expect(results.first, hasLength(8));
    expect(results.last, hasLength(5));
    expect(calls, 1);
    await service.getSubjectEpisodes(1, type: null);
    expect(calls, 2);
  });

  test('目录未变化时共享快照，新增目录不会污染旧进度', () {
    final tracker = ScrapeProgressTracker(sourceId: 'src', sourceLabel: '来源', selectedRoots: []);
    tracker.recordFolderVisited('a', 1, true);
    final first = tracker.advance(processedWorks: 1);
    final next = tracker.advance(processedWorks: 2);
    expect(identical(first.folderVideoCounts, next.folderVideoCounts), isTrue);
    expect(identical(first.completedFolders, next.completedFolders), isTrue);
    tracker.recordFolderVisited('b', 2, true);
    final last = tracker.advance(processedWorks: 3);
    expect(last.folderVideoCounts, {'a': 1, 'b': 2});
    expect(first.folderVideoCounts, {'a': 1});
    expect(first.completedFolders, {'a'});
    expect(next.visitedFolders, same(first.visitedFolders));
    expect(first.visitedFolders.clear, throwsUnsupportedError);
    expect(last.visitedFolders, ['a', 'b']);
    expect(first.visitedFolders, ['a']);
  });

  test('目录计数冻结后复用排序与子树统计，完成标记和同名路径更新分别处理', () {
    final tracker = ScrapeProgressTracker(sourceId: 'src', sourceLabel: '来源', selectedRoots: ['TV', 'TV/A']);
    final counts = {'TV/A/第二季': 3, 'TV/A': 2, r' TV\A\第一季\ ': 4, 'TV/AB': 5, 'TV': 1, '': 7};
    final first = tracker.advance(folderVideoCounts: counts);
    final sorted = first.visitedFolders;
    counts.clear();
    expect(sorted, first.folderVideoCounts.keys.toList()..sort());
    expect(first.folderVideoCounts.clear, throwsUnsupportedError);
    expect(first.totalVideos, 22);
    expect(first.videosUnderRoot('/'), 22);
    expect(first.videosUnderRoot(' TV/ '), 15);
    expect(first.videosUnderRoot(r'\TV\A\'), 9);
    expect(first.videosUnderRoot('TV/a'), 0);
    tracker.recordFolderVisited('TV/A', 2, true);
    final completed = tracker.advance(phase: ScrapePhase.scraping);
    expect(completed.completedFolders, contains('TV/A'));
    expect(completed.visitedFolders, same(sorted));
    expect(completed.copyWith(processedWorks: 1).visitedFolders, same(sorted));
    tracker.recordFolderVisited('TV/A', 8, true);
    final next = tracker.advance(processedWorks: 2);
    expect(next.totalVideos, 28);
    expect(next.videosUnderRoot('TV/A'), 15);
    expect(first.videosUnderRoot('TV/A'), 9);
  });

  test('外部可变目录表原地更改或等长替换时不能复用旧统计', () {
    final counts = {'TV/A': 1, 'TV/AB': 5};
    final state = ScrapeProgress(folderVideoCounts: UnmodifiableMapView(counts));
    expect(state.visitedFolders, ['TV/A', 'TV/AB']);
    expect(state.totalVideos, 6);
    expect(state.videosUnderRoot('TV/A'), 1);
    counts['TV/A'] = 7;
    expect(state.totalVideos, 12);
    expect(state.videosUnderRoot('TV/A'), 7);
    counts.remove('TV/A');
    counts['TV/B'] = 7;
    expect(state.visitedFolders, ['TV/AB', 'TV/B']);
    expect(state.videosUnderRoot('TV/A'), 0);
    expect(state.videosUnderRoot('TV/B'), 7);
  });

  test('703 个目录和 21 个扫描根在 84 次作品进度更新中保持逐次统计结果', () {
    final roots = [for (var i = 0; i < 21; i++) '番剧/系列$i'];
    final counts = {for (var i = 702; i >= 0; i--) '${roots[i % 21]}/作品$i/正片': i % 6};
    final tracker = ScrapeProgressTracker(sourceId: 'src', sourceLabel: '来源', selectedRoots: roots);
    final frozen = tracker.advance(phase: ScrapePhase.scraping, folderVideoCounts: counts);
    final live = frozen.copyWith(folderVideoCounts: counts);
    final expected = [for (final root in roots) live.videosUnderRoot(root)];
    expect([for (final root in roots) frozen.videosUnderRoot(root)], expected);
    expect(frozen.visitedFolders, live.visitedFolders);

    (int, int) measure(ScrapeProgress seed) {
      final watch = Stopwatch()..start();
      var sum = 0;
      for (var i = 1; i <= 84; i++) {
        final next = seed.copyWith(processedWorks: i);
        sum += next.visitedFolders[i].length + next.totalVideos;
        for (final root in next.selectedRoots) {
          sum += next.videosUnderRoot(root);
        }
      }
      return (sum, watch.elapsedMicroseconds);
    }

    final baseline = measure(live);
    // 使用未触发惰性统计的新快照，将第一次排序及建立子树计数的成本一并计入。
    final cached = measure(tracker.advance(folderVideoCounts: counts));
    expect(cached.$1, baseline.$1);
    stdout.writeln('84 次目录排序与计数（微秒）逐次计算 ${baseline.$2}，复用快照 ${cached.$2}');
  });

  test('详情、分集、图集和独立艺术图分开计时，重复查询只计入缓存', () async {
    Future<({ScrapePerformance stats, int ms})> run(bool reuse) async {
      final meter = ScrapeMeter();
      final client = KonataHttpClient(
        config: const TmdbNetworkConfig(credential: 'fixture', fanartApiKeyOverride: 'my_custom_key_123456'),
        httpClient: MockClient((req) async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          final path = req.url.path;
          final data = path.contains('/season/')
              ? {'season_number': 1, 'name': '季度', 'episodes': <Object?>[]}
              : path.contains('/episodes')
              ? {'total': 0, 'data': <Object?>[]}
              : {'id': 12, 'name': '测试', 'images': <String, Object?>{}, 'seasons': <Object?>[]};
          return http.Response.bytes(utf8.encode(jsonEncode(data)), 200, headers: {'content-type': 'application/json'});
        }),
      );
      addTearDown(client.close);
      final tmdb = TmdbService(httpClient: client, enableSessionCache: true);
      final bgm = BangumiService(httpClient: client);
      final art = FanartService(httpClient: client, artworkCache: reuse ? FanartArtworkCache() : null);
      final fetcher = ScrapeCandidateFetcher(tmdb);
      final sw = Stopwatch()..start();
      await meter.run(
        () => meter.work('测试', () async {
          final details = await fetcher.fetchDetailsByIds([(id: 12, type: TmdbMediaType.tv)], includeImages: reuse);
          final bound = await fetcher.fetchBindingMetadata(
            folder: const GroupedWorkFolder(
              folderRelativePath: '作品',
              folderName: '作品',
              cleanTitle: '作品',
              mainEpisodeNumbers: [1],
              variants: <MediaVariant>[],
            ),
            detail: details.single,
            seasons: {1},
            matchedSeason: 1,
          );
          expect(bound.detail.imagesLoaded, isTrue);
          Future<FanartArtworkResult> images() => art.fetchArtworkBundle(mediaType: TmdbMediaType.tv, tvdbId: 12);
          if (reuse) {
            await (images(), bgm.getSubjectEpisodes(12)).wait;
          } else {
            await images();
            await bgm.getSubjectEpisodes(12);
          }
          await images();
        }),
      );
      return (stats: meter.snapshot(), ms: sw.elapsedMilliseconds);
    }

    await run(false);
    await run(true);
    final before = await run(false);
    final after = await run(true);
    expect(before.stats.requests['tmdb · 详情']?.count, 1);
    expect(before.stats.requests['fanart · 艺术图']?.count, 2);
    expect(after.stats.requests.containsKey('tmdb · 详情'), isFalse);
    for (final key in ['tmdb · 详情含图集', 'tmdb · 分集', 'bangumi · 分集', 'fanart · 艺术图']) {
      expect(after.stats.requests[key]?.count, 1, reason: key);
    }
    expect(after.stats.pending, isEmpty);
    expect(after.stats.hits, 1);
    expect(after.stats.slowest.single.title, '测试');
    stdout.writeln('固定请求延迟 30 毫秒，组合流程 ${before.ms} → ${after.ms} 毫秒，优化后 ${after.stats.requests}');
  });

  test('并发任务隔离，在途快照、超时重试及最慢十部独立统计', () async {
    final m = ScrapeMeter();
    final other = ScrapeMeter();
    final attempts = RequestAttempts(m, 'tmdb', '分集');
    final gate = Completer<int>();
    final pending = attempts.measure(() => gate.future);
    final early = m.snapshot();
    gate.complete(1);
    await pending;
    await expectLater(
      attempts.measure<int>(() async => throw TimeoutException('超时')),
      throwsA(isA<TimeoutException>()),
    );
    await Future.wait([
      for (var i = 0; i < 12; i++)
        m.run(
          () => m.work('作品$i', () async {
            await Future<void>.value();
            expect(ScrapeMeter.current, same(m));
          }),
        ),
      other.run(
        () => other.work('另一部', () async {
          expect(ScrapeMeter.current, same(other));
        }),
      ),
    ]);
    expect(early.pending.values.single, 1);
    final end = m.snapshot();
    expect(end.pending, isEmpty);
    expect(end.timeoutCounts['tmdb · 分集'], 1);
    expect(end.retryCounts['tmdb · 分集'], 1);
    expect(end.timeouts, 1);
    expect(end.retries, 1);
    expect(end.slowest.length, 10);
    expect(other.snapshot().requests, isEmpty);
    expect(other.snapshot().slowest.single.title, '另一部');
    expect(ScrapeMeter.current, isNull);
  });
}
