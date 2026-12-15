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

Map<String, Object> _page(int offset, int limit, {int? total = 237}) => {
  'total': ?total,
  'offset': offset,
  'limit': limit,
  'data': [
    for (var i = offset + 1; i <= offset + limit && i <= (total ?? 237); i++)
      {
        'id': 9000 + i,
        'subject_id': 73,
        'ep': i,
        'sort': i,
        'type': 0,
        'name': '第$i集',
      },
  ],
};

void main() {
  for (final (name, actualPageSize, declared) in [
    ('普通页面', 100, true),
    ('服务端缩小页面', 65, true),
    ('无总条数', 100, false),
    ('无总条数且每页不足百集', 65, false),
  ]) {
    test('长篇分集按实际返回数翻页，$name不会截断后续正片及重复首屏请求', () async {
      final offsets = <int>[];
      final service = BangumiService(
        httpClient: _client((request) async {
          final query = request.url.queryParameters;
          expect(query['subject_id'], '73');
          expect(query['type'], '0');
          final offset = int.parse(query['offset'] ?? '0');
          final take = int.parse(query['limit']!);
          offsets.add(offset);
          return _ok(
            _page(
              offset,
              take.clamp(1, actualPageSize),
              total: declared ? 237 : null,
            ),
          );
        }),
      );
      final results = await Future.wait([
        service.getSubjectEpisodes(73),
        service.getSubjectEpisodes(73, limit: 5),
        service.getSubjectEpisodes(73),
      ]);
      expect(results.first.map((ep) => ep.id), [
        for (var i = 1; i <= 237; i++) 9000 + i,
      ]);
      expect(results[1].last.name, '第5集');
      results.first.clear();
      expect(results.last, hasLength(237));
      expect((await service.getSubjectEpisodes(73)).last.name, '第237集');
      expect(await service.getSubjectEpisodes(73, limit: 100), hasLength(100));
      expect(offsets, [for (var i = 0; i < 237; i += actualPageSize) i]);
    });
  }

  test('显式样本上限保持有效，调季检测和音乐取样均不拉取完整列表', () async {
    final requests = <(int, int, String?)>[];
    final service = BangumiService(
      httpClient: _client((request) async {
        final query = request.url.queryParameters;
        final offset = int.parse(query['offset'] ?? '0');
        final take = int.parse(query['limit']!);
        requests.add((offset, take, query['type']));
        return _ok(_page(offset, take));
      }),
    );
    expect(await service.getSubjectEpisodes(73, limit: 5), hasLength(5));
    expect(
      await service.getSubjectEpisodes(73, type: null, limit: 60),
      hasLength(60),
    );
    expect(await service.getSubjectEpisodes(73, limit: 101), hasLength(101));
    expect(await service.getSubjectEpisodes(73, limit: 0), isEmpty);
    expect(requests, [
      (0, 5, '0'),
      (0, 60, null),
      (0, 100, '0'),
      (100, 1, '0'),
    ]);
  });

  for (final glitch in ['缺失', '空页', '错位', '重复', '总数变化', '无效总数', '错误归属', '限流']) {
    test('长篇分集后续页$glitch不缓存残缺结果，恢复后可重新拉取', () async {
      final offsets = <int>[];
      var failed = false;
      final service = BangumiService(
        httpClient: _client((request) async {
          final query = request.url.queryParameters;
          final offset = int.parse(query['offset'] ?? '0');
          offsets.add(offset);
          if (!failed && offset == 100) {
            failed = true;
            return switch (glitch) {
              '缺失' => http.Response('', 404),
              '空页' => _ok(_page(100, 0)),
              '错位' => _ok({..._page(100, 100), 'offset': 20}),
              '重复' => _ok({..._page(0, 100), 'offset': 100}),
              '总数变化' => _ok(_page(100, 100, total: 238)),
              '无效总数' => _ok({..._page(100, 100), 'total': -1}),
              '错误归属' => _ok({
                ..._page(100, 100),
                'data': [
                  {'id': 191, 'subject_id': 81},
                ],
              }),
              _ => http.Response('', 429),
            };
          }
          return _ok(_page(offset, 100));
        }),
      );
      await expectLater(
        service.getSubjectEpisodes(73),
        throwsA(
          glitch == '限流' ? isA<RateLimitedHttpException>() : isA<StateError>(),
        ),
      );
      expect(offsets, [0, 100]);
      expect(await service.getSubjectEpisodes(73), hasLength(237));
      expect(await service.getSubjectEpisodes(73), hasLength(237));
      expect(offsets, [0, 100, 0, 100, 200]);
    });
  }
}
