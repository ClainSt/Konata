import 'dart:convert';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _folder = GroupedWorkFolder(
  folderRelativePath: '星光之旅',
  folderName: '星光之旅',
  cleanTitle: '星光之旅',
  mainEpisodeNumbers: [1, 2, 3],
  variants: [],
);

ScrapeCandidateFetcher _fetcher(List<Uri> calls, {int retries = 0}) {
  final client = KonataHttpClient(
    config: const KonataNetworkConfig(
      credential: 'fixture',
      bangumiBackupApiBase: '',
      tmdbBackupApiBase: '',
    ),
    scheduler: PriorityHttpScheduler(maxRetries: retries),
    httpClient: MockClient((req) async {
      calls.add(req.url);
      return http.Response('', 429, headers: {'retry-after': '1'});
    }),
  );
  addTearDown(client.close);
  return ScrapeCandidateFetcher(
    TmdbService(httpClient: client),
    bangumiService: BangumiService(httpClient: client),
  );
}

void main() {
  test('已由调度器退避并耗尽次数的搜索不重开一轮重试', () async {
    final calls = <Uri>[];
    final fetcher = _fetcher(calls, retries: 1);
    expect(await fetcher.fetchBangumiCandidates(_folder), isEmpty);
    expect(calls, hasLength(2));
  });

  test('关键词首轮被限流时不再探测更多别名', () async {
    final calls = <Uri>[];
    final results = await _fetcher(calls).fetchBangumiCandidates(
      _folder,
      extraQueries: ['第一别名', '第二别名', '第三别名', '第四别名'],
    );
    expect(results, isEmpty);
    expect(calls, hasLength(3));
  });

  test('一个来源已限流时仍可使用另一来源，反查不再消耗受限来源', () async {
    var bgmCalls = 0;
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(credential: 'fixture'),
      scheduler: PriorityHttpScheduler(maxRetries: 0),
      httpClient: MockClient((req) async {
        if (req.url.host == 'api.bgm.tv') {
          bgmCalls++;
          return http.Response('', 429);
        }
        const tv = {
          'id': 73,
          'name': '星光之旅',
          'original_name': 'Star Journey',
          'genre_ids': [16],
          'first_air_date': '2021-04-01',
          'vote_count': 120,
          'seasons': [
            {'season_number': 1, 'episode_count': 3},
          ],
        };
        final body = req.url.path.contains('/search/')
            ? {
                'results': [if (req.url.path.endsWith('/tv')) tv],
              }
            : tv;
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      }),
    );
    addTearDown(client.close);
    final resolution = await ScrapeMatchResolver(
      fetcher: ScrapeCandidateFetcher(
        TmdbService(httpClient: client, enableSessionCache: true),
        bangumiService: BangumiService(httpClient: client),
      ),
    ).resolve(_folder);
    expect(resolution.decision.best?.detail.tmdbId, 73);
    expect(resolution.networkError, isNull);
    expect(resolution.bangumiNetworkError, isA<RateLimitedHttpException>());
    expect(bgmCalls, 1);
  });

  for (final season in [false, true]) {
    test('限流只隔离当前作品，不再重复请求同站的图集或季度，季度=$season', () async {
      final calls = <Uri>[];
      final fetcher = _fetcher(calls);
      final errors = <Object>[];
      if (season) {
        final result = await fetcher.fetchSeasonBundle(73, TmdbMediaType.tv, {
          1,
        }, onNetworkError: errors.add);
        expect(result.episodes, isEmpty);
      } else {
        final results = await fetcher.fetchDetailsByIds(
          [(type: TmdbMediaType.tv, id: 73)],
          includeImages: true,
          onNetworkError: errors.add,
        );
        expect(results, isEmpty);
      }
      expect(calls, hasLength(1));
      expect(errors.single, isA<RateLimitedHttpException>());
    });
  }
}
