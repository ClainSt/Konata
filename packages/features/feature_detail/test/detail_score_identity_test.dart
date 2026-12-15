import 'dart:convert';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final scenario in [
    '正确绑定',
    '其他条目排第一',
    '只有其他条目',
    '等待时换绑',
    '等待时清空绑定',
    '等待时换季',
    '等待时删除',
    '等待时补齐',
    '唯一离线映射',
    '映射指向两个特别篇',
    '映射指向其他季',
    '标题年份都匹配',
    '相同标题多个结果',
    '同名不同年',
    '年份相同但名称不符',
    '仅命中初代',
    'TV 与电影重名',
    '已有封面',
    '人工锁定的 TMDB 作品',
  ]) {
    test('静默补充评分和封面时$scenario', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      final withBgm = [
        '正确绑定',
        '其他条目排第一',
        '只有其他条目',
        '等待时换绑',
        '等待时清空绑定',
        '等待时换季',
        '等待时删除',
        '等待时补齐',
        '已有封面',
      ].contains(scenario);
      final second = scenario == '仅命中初代' || scenario == '映射指向其他季';
      final work = Work(
        id: 'item',
        title: '星空物语',
        bangumiId: withBgm ? 25 : null,
        tmdbId: 77,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: scenario == '映射指向两个特别篇'
            ? 0
            : second
            ? 2
            : 1,
        year: 2020,
        scrapeStatus: ScrapeStatus.matched,
        isManualLocked: scenario == '人工锁定的 TMDB 作品',
        bangumiPosterPath: scenario == '已有封面'
            ? 'https://image.invalid/old.jpg'
            : null,
      );
      await repo.upsertWork(work);
      final seen = <String>[];
      final events = <LibraryWorkChangedEvent>[];
      final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(
        events.add,
      );
      addTearDown(sub.cancel);
      Map<String, Object> record(int id) => {
        'id': id,
        'type': 2,
        'name': scenario == '年份相同但名称不符' ? '不同的名称' : '星空物语',
        'name_cn': scenario == '年份相同但名称不符' ? '完全不同' : '星空物语',
        'date': scenario == '同名不同年' ? '2024-01-01' : '2020-01-01',
        'platform': scenario == 'TV 与电影重名' ? '剧场版' : 'TV',
        'eps': 12,
        'rating': {'score': id == 25 ? 8.3 : 4.2},
        'images': {'large': 'https://image.invalid/$id.jpg'},
      };
      h.httpClient.setHandler((method, uri) async {
        seen.add(uri.path);
        if (uri.path.contains('/search/')) {
          final candidates = [
            if (['其他条目排第一', '只有其他条目', '相同标题多个结果'].contains(scenario))
              record(99),
            if (scenario != '只有其他条目') record(25),
          ];
          return KonataHttpResponse.text(
            jsonEncode({'data': candidates, 'total': candidates.length}),
            statusCode: 200,
          );
        }
        if (['其他条目排第一', '只有其他条目'].contains(scenario)) {
          return KonataHttpResponse.text('{}', statusCode: 404);
        }
        if (seen.length == 1) {
          switch (scenario) {
            case '等待时换绑':
              await repo.upsertWork(
                work.copyWith(
                  bangumiId: 88,
                  title: '用户指定',
                  isManualLocked: true,
                ),
              );
            case '等待时换季':
              await repo.upsertWork(
                work.copyWith(matchedSeason: 2, title: '第二季'),
              );
            case '等待时清空绑定':
              await repo.upsertWork(Work(id: work.id, title: '已解绑'));
            case '等待时删除':
              await repo.deleteWork(work.id);
            case '等待时补齐':
              await repo.upsertWork(
                work.copyWith(
                  bangumiScore: 7.6,
                  bangumiPosterPath: 'https://image.invalid/manual.jpg',
                ),
              );
          }
        }
        final id = int.parse(uri.pathSegments.last);
        return KonataHttpResponse.text(jsonEncode(record(id)), statusCode: 200);
      });
      final tmdb = TmdbService(httpClient: h.httpClient);
      final bgm = BangumiService(httpClient: h.httpClient);
      final service = DetailWorkActionsService(
        repository: repo,
        photosStorage: h.photosStorage,
        domainEventBus: h.domainEventBus,
        tmdbService: tmdb,
        bangumiService: bgm,
        scrapePipeline: ScrapePipeline(
          repository: repo,
          tmdbService: tmdb,
          bangumiService: bgm,
          gatewayBuilder: (source) async => throw StateError('无需访问媒体源'),
        ),
        mappingIndexProvider: () async {
          if (!scenario.contains('映射')) return null;
          final multi = scenario == '映射指向两个特别篇';
          return BangumiTmdbIndex.fromBytes(
            BangumiTmdbIndex.encode([
              for (final n in [25, if (multi) 99])
                BangumiTmdbRecord(
                  bangumiId: n,
                  type: TmdbMediaType.tv,
                  tmdbId: 77,
                  season: multi ? 0 : 1,
                ),
            ], snapshotDateYyyymmdd: 20261123),
          );
        },
      );
      await service.ensureWorkBangumiScore(work.id);
      await Future<void>.delayed(Duration.zero);
      final latest = await repo.findWorkById('item');
      if (scenario == '等待时删除') {
        expect(latest, isNull);
        expect(events, isEmpty);
        return;
      }
      if (scenario == '等待时补齐') {
        expect(latest!.bangumiScore, 7.6);
        expect(latest.bangumiPosterPath, 'https://image.invalid/manual.jpg');
        expect(events, isEmpty);
        return;
      }
      if (['正确绑定', '其他条目排第一', '唯一离线映射', '标题年份都匹配', '已有封面'].contains(scenario)) {
        expect(latest!.bangumiId, 25);
        expect(latest.bangumiScore, 8.3);
        expect(
          latest.bangumiPosterPath,
          work.bangumiPosterPath ?? 'https://image.invalid/25.jpg',
        );
        expect(events, hasLength(1));
        return;
      }
      expect(
        latest!.bangumiId,
        scenario == '等待时换绑'
            ? 88
            : scenario == '等待时清空绑定'
            ? null
            : work.bangumiId,
      );
      expect(latest.bangumiScore, isNull, reason: seen.toString());
      expect(latest.bangumiPosterPath, isNull);
      expect(events, isEmpty);
    });
  }
}
