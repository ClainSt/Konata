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

BangumiService _create(MockClientHandler handle, {DateTime Function()? now}) {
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
  return BangumiService(httpClient: client, nowProvider: now);
}

void main() {
  for (final endpoint in ['详情', '搜索', '分集', '关联', '曲目']) {
    for (final initial in ['后台空结果', '手动空结果', '手动旧值', '后台旧值']) {
      test('同一窗口$endpoint在$initial后，显式刷新应读取最新内容且合并并发', () async {
        var round = 1;
        final seen = <String>[];
        final service = _create((req) async {
          seen.add(req.url.path);
          if (initial.endsWith('空结果') && round == 1) {
            return http.Response('', 404);
          }
          final subject = {'id': 23, 'type': 2, 'name': 'v$round'};
          if (req.url.path.contains('/search/')) {
            return _ok({
              'data': [subject],
              'total': 1,
            });
          }
          if (req.url.path.endsWith('/episodes')) {
            return _ok({
              'data': [
                {'id': 202, 'sort': 1, 'type': 0, 'name': 'v$round'},
              ],
              'total': 1,
            });
          }
          if (req.url.path.endsWith('/23/subjects')) {
            return _ok([
              {'id': 78, 'relation': '原声集', 'name': 'v$round'},
            ]);
          }
          return _ok(subject);
        });
        Future<String?> load(RequestPriority priority) async {
          switch (endpoint) {
            case '详情':
              return (await service.getSubjectDetail(
                23,
                priority: priority,
              ))?.name;
            case '搜索':
              return (await service.searchSubjects(
                '动画',
                priority: priority,
              )).firstOrNull?.name;
            case '分集':
              return (await service.getSubjectEpisodes(
                23,
                priority: priority,
              )).firstOrNull?.name;
            case '关联':
              return (await service.getRelatedSubjects(
                23,
                priority: priority,
              )).firstOrNull?.name;
            default:
              return (await service.getRelatedMusicTracks(
                23,
                priority: priority,
              )).firstOrNull?.title;
          }
        }

        expect(
          await load(
            initial.startsWith('后台')
                ? RequestPriority.background
                : RequestPriority.interactive,
          ),
          initial.endsWith('空结果') ? isNull : equals('v1'),
        );
        round = 2;
        seen.clear();
        expect(
          await Future.wait([
            for (var i = 0; i < 6; i++) load(RequestPriority.interactive),
          ]),
          everyElement('v2'),
        );
        expect(seen, hasLength(endpoint == '曲目' ? 2 : 1));
        expect(await load(RequestPriority.background), 'v2');
        expect(seen, hasLength(endpoint == '曲目' ? 2 : 1));
      });
    }
  }
  test('完整分集和最新取样互不冒充，取样不会截断整部的记录', () async {
    var round = 1;
    final seen = <int>[];
    final service = _create((req) async {
      final take = int.parse(req.url.queryParameters['limit']!);
      seen.add(take);
      return _ok({
        'total': 4,
        'data': [
          for (var i = 1; i <= 4 && i <= take; i++)
            {'id': 550 + i, 'ep': i, 'type': 0, 'sort': i, 'name': 'v$round'},
        ],
      });
    });
    expect(await service.getSubjectEpisodes(23), hasLength(4));
    round = 2;
    final part = await service.getSubjectEpisodes(
      23,
      limit: 1,
      priority: RequestPriority.interactive,
    );
    expect(part.single.name, 'v2');
    final all = await service.getSubjectEpisodes(23);
    expect(all, hasLength(4));
    expect(all.first.name, 'v2');
    expect(seen, [100, 1, 100]);
  });
  test('后台短时复用未找到的结果，到期后补齐并能重新获取更新', () async {
    var now = DateTime.utc(2026, 1, 1);
    var calls = 0;
    final service = _create(
      (req) async => ++calls == 1
          ? http.Response('', 404)
          : _ok({'id': 23, 'type': 2, 'name': '补齐$calls'}),
      now: () => now,
    );
    expect(await service.getSubjectDetail(23), isNull);
    now = now.add(const Duration(seconds: 59));
    expect(await service.getSubjectDetail(23), isNull);
    expect(calls, 1);
    now = now.add(const Duration(seconds: 1));
    expect((await service.getSubjectDetail(23))?.name, '补齐2');
    now = now.add(const Duration(minutes: 29));
    expect((await service.getSubjectDetail(23))?.name, '补齐2');
    now = now.add(const Duration(minutes: 1));
    expect((await service.getSubjectDetail(23))?.name, '补齐3');
    expect(calls, 3);
  });
  test('全量缓存过期后仅取样，仍能重新获取完整清单', () async {
    var now = DateTime.utc(2026, 1, 1);
    final calls = <int>[];
    final service = _create((req) async {
      final limit = int.parse(req.url.queryParameters['limit']!);
      calls.add(limit);
      return _ok({
        'total': 3,
        'data': [
          for (var i = 1; i <= limit && i <= 3; i++)
            {'id': i, 'type': 0, 'sort': i},
        ],
      });
    }, now: () => now);
    expect(await service.getSubjectEpisodes(23), hasLength(3));
    now = now.add(const Duration(hours: 1));
    expect(await service.getSubjectEpisodes(23, limit: 1), hasLength(1));
    expect(await service.getSubjectEpisodes(23), hasLength(3));
    expect(calls, [100, 1, 100]);
  });
}
