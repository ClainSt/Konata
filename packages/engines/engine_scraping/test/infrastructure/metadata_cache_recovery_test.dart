import 'dart:convert';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

http.Response _ok(Object body) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  200,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

KonataHttpClient _client(MockClientHandler handle) {
  final client = KonataHttpClient(
    config: const KonataNetworkConfig(
      credential: 'fixture',
      bangumiBackupApiBase: '',
      tmdbBackupApiBase: '',
    ),
    scheduler: PriorityHttpScheduler(maxRetries: 0),
    httpClient: MockClient(handle),
  );
  addTearDown(client.close);
  return client;
}

void main() {
  const detail = {'id': 73, 'name': '星光'};
  const episodes = {
    'data': [
      {'id': 73, 'sort': 1, 'type': 0, 'name': '星光'},
    ],
  };
  const season = {
    'season_number': 1,
    'episodes': [
      {'episode_number': 1, 'season_number': 1, 'name': '星光'},
    ],
  };
  const related = [
    {'id': 73, 'relation': '原声集', 'name': '星光'},
  ];

  // 先经历一次故障，再使用相同实例、相同键验证恢复和成功后的复用。
  for (final (index, (name, invalid, valid))
      in <(String, http.Response, Object)>[
        ('分集', http.Response('', 503), episodes),
        (
          '分集',
          _ok({
            'data': [
              {'id': '坏编号'},
            ],
          }),
          episodes,
        ),
        (
          '分集',
          _ok({
            'data': [
              {'id': 25, 'subject_id': 75},
            ],
          }),
          episodes,
        ),
        ('分集', _ok({'total': 2}), episodes),
        ('关联', http.Response('', 502), related),
        ('关联', _ok({'error': '繁忙'}), related),
        (
          '搜索',
          http.Response('<html>', 200),
          {
            'data': [detail],
          },
        ),
        (
          '搜索',
          _ok({
            'data': [
              {'id': 0},
            ],
          }),
          {
            'data': [detail],
          },
        ),
        ('详情', _ok({'id': 99, 'name': '错误作品'}), detail),
        ('详情', _ok({'error': '繁忙'}), detail),
        (
          '剧集搜索',
          _ok({'error': '繁忙'}),
          {
            'results': [detail],
          },
        ),
        ('剧集详情', http.Response('{', 200), detail),
        ('剧集详情', _ok({'id': 99, 'name': '错误作品'}), detail),
        ('季度', _ok({'season_number': 2, 'episodes': <Object?>[]}), season),
        ('季度', _ok({'season_number': 1}), season),
        (
          '季度',
          _ok({
            'episodes': [
              {'season_number': 2, 'episode_number': 1},
            ],
          }),
          season,
        ),
      ].indexed) {
    test('故障响应不污染后续缓存 $name 第 $index 例', () async {
      var calls = 0;
      final client = _client((_) async => ++calls == 1 ? invalid : _ok(valid));
      final bgm = BangumiService(httpClient: client);
      final tmdb = TmdbService(httpClient: client, enableSessionCache: true);
      Future<String?> read() async => switch (name) {
        '分集' => (await bgm.getSubjectEpisodes(73)).firstOrNull?.name,
        '关联' => (await bgm.getRelatedSubjects(1)).firstOrNull?.name,
        '搜索' => (await bgm.searchSubjects('星光')).firstOrNull?.name,
        '详情' => (await bgm.getSubjectDetail(73))?.name,
        '剧集搜索' => (await tmdb.searchAnime(
          '星光',
          mediaTypeFilter: TmdbMediaType.tv,
          priority: RequestPriority.background,
        )).firstOrNull?.title,
        '剧集详情' => (await tmdb.getWorkDetail(73, TmdbMediaType.tv))?.title,
        '季度' => (await tmdb.getSeasonDetail(
          73,
          1,
        ))?.episodes.firstOrNull?.title,
        _ => throw StateError('未知用例'),
      };
      Object? firstError;
      try {
        await read();
      } catch (error) {
        firstError = error;
      }
      expect(await read(), '星光');
      expect(await read(), '星光');
      expect(calls, 2);
      expect(firstError, isA<StateError>());
    });
  }

  test('关联原声分集失败不写空曲目缓存，恢复后只需重新拉曲目', () async {
    var relations = 0;
    var tracks = 0;
    final bgm = BangumiService(
      httpClient: _client((request) async {
        if (request.url.path.endsWith('/episodes')) {
          return ++tracks == 1 ? http.Response('', 503) : _ok(episodes);
        }
        relations++;
        return _ok(related);
      }),
    );
    await expectLater(bgm.getRelatedMusicTracks(1), throwsStateError);
    expect((await bgm.getRelatedMusicTracks(1)).single.title, '星光');
    expect((relations, tracks), (1, 2));
  });

  test('合法空列表和明确不存在的条目仍复用', () async {
    var calls = 0;
    final bgm = BangumiService(
      httpClient: _client((req) async {
        calls++;
        if (req.url.path.endsWith('/73')) return http.Response('', 404);
        return _ok({'data': <Object?>[], 'total': 0});
      }),
    );
    for (var i = 0; i < 2; i++) {
      expect(await bgm.searchSubjects('空白'), isEmpty);
      expect(await bgm.getSubjectEpisodes(73), isEmpty);
      expect(await bgm.getSubjectDetail(73), isNull);
    }
    expect(calls, 3);
  });
}
