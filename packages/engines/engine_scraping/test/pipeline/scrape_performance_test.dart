import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_scraping/src/pipeline/scrape_performance.dart'
    show ScrapeMeter;
import 'package:engine_sources/engine_sources.dart'
    show KonataHttpClient, RequestAttempts;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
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
    expect(
      result.phases.values.reduce((a, b) => a + b),
      result.elapsed.inMicroseconds,
    );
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
    final results = await Future.wait([
      service.getSubjectEpisodes(1),
      service.getSubjectEpisodes(1, limit: 5),
    ]);
    expect(results.first, hasLength(8));
    expect(results.last, hasLength(5));
    expect(calls, 1);
    await service.getSubjectEpisodes(1, type: null);
    expect(calls, 2);
  });

  test('目录未变化时共享快照，新增目录不会污染旧进度', () {
    final tracker = ScrapeProgressTracker(
      sourceId: 'src',
      sourceLabel: '来源',
      selectedRoots: [],
    );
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
  });

  test('详情、分集、图集和独立艺术图分开计时，重复查询只计入缓存', () async {
    Future<({ScrapePerformance stats, int ms})> run(bool reuse) async {
      final meter = ScrapeMeter();
      final client = KonataHttpClient(
        config: const TmdbNetworkConfig(
          credential: 'fixture',
          fanartApiKeyOverride: 'my_custom_key_123456',
        ),
        httpClient: MockClient((req) async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          final path = req.url.path;
          final data = path.contains('/season/')
              ? {'season_number': 1, 'name': '季度', 'episodes': <Object?>[]}
              : path.contains('/episodes')
              ? {'total': 0, 'data': <Object?>[]}
              : {
                  'id': 12,
                  'name': '测试',
                  'images': <String, Object?>{},
                  'seasons': <Object?>[],
                };
          return http.Response.bytes(
            utf8.encode(jsonEncode(data)),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.close);
      final tmdb = TmdbService(httpClient: client, enableSessionCache: true);
      final bgm = BangumiService(httpClient: client);
      final art = FanartService(
        httpClient: client,
        artworkCache: reuse ? FanartArtworkCache() : null,
      );
      final fetcher = ScrapeCandidateFetcher(tmdb);
      final sw = Stopwatch()..start();
      await meter.run(
        () => meter.work('测试', () async {
          final details = await fetcher.fetchDetailsByIds([
            (id: 12, type: TmdbMediaType.tv),
          ], includeImages: reuse);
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
          Future<FanartArtworkResult> images() =>
              art.fetchArtworkBundle(mediaType: TmdbMediaType.tv, tvdbId: 12);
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
    for (final key in [
      'tmdb · 详情含图集',
      'tmdb · 分集',
      'bangumi · 分集',
      'fanart · 艺术图',
    ]) {
      expect(after.stats.requests[key]?.count, 1, reason: key);
    }
    expect(after.stats.pending, isEmpty);
    expect(after.stats.hits, 1);
    expect(after.stats.slowest.single.title, '测试');
    stdout.writeln(
      '固定请求延迟 30 毫秒，组合流程 ${before.ms} → ${after.ms} 毫秒，优化后 ${after.stats.requests}',
    );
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
