import 'dart:convert';
import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_library/feature_library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('全角标点、补充平面字符及连续空白按原有规则折算', () {
    const cases = {
      '  ＡB　　Ｃ\t\u00a0D \n': 'ab c d',
      '！　＂＃１２３～': '! "#123~',
      '剧场版😺ｋ－ＯＮ！  主題歌': '剧场版😺k-on! 主題歌',
      '中　 \u2028文\u3000Ａ\uFEFFＢ\u200bＣ': '中 文 a b\u200bc',
      '\t　\u00a0': '',
      'ＡＺａｚ０９\uFF5F': 'azaz09\uFF5F',
      'a\u3000 b 　c\u000bd\u000ce\u2009f': 'a b c d e f',
      '劇場版 ＡβＣ（２０２４）': '劇場版 aβc(2024)',
    };
    for (final entry in cases.entries) {
      expect(LibrarySearchMatcher.normalizeForSearch(entry.key), entry.value);
    }
    for (var unit = 0xff01; unit <= 0xff5e; unit++) {
      final raw = String.fromCharCode(unit);
      final expected = String.fromCharCode(unit - 0xfee0).toLowerCase();
      expect(
        LibrarySearchMatcher.normalizeForSearch('汉$raw😺'),
        '汉$expected😺',
      );
    }
  });

  test('重复编号按快照顺序只读，原列表变动和后续搜索不影响已返回的结果', () {
    const first = Work(id: '1', title: '续篇 星', tmdbId: 42, bangumiId: 9);
    const second = Work(id: '2', title: '星', tmdbId: 42, bangumiId: 8);
    const third = Work(id: '3', title: '另一部', originalTitle: '星', bangumiId: 9);
    const fourth = Work(id: '4', title: '其他', tmdbId: 43);
    final items = [first, third, second, fourth];
    final tags = ['星　组', '动画'];
    final index = LibrarySearchIndex(
      items: items,
      workOf: (work) => work,
      releaseGroupsOf: (work) => work == fourth ? tags : const [],
    );
    items.clear();
    tags.clear();
    final tmdb = index.search('ＴＭＤＢ：４２');
    final bgm = index.search('bangumi-9');
    final ranked = index.search('星');
    final groups = index.search('压制组：星　动画');
    for (final rows in [tmdb, bgm, ranked, groups, index.search('')]) {
      expect(() => rows[0] = fourth, throwsUnsupportedError);
      expect(rows.clear, throwsUnsupportedError);
      expect(() => rows.add(first), throwsUnsupportedError);
    }
    expect(index.search('tmdb-43'), [fourth]);
    expect(index.search('bgm:8'), [second]);
    expect(index.search('tmdb:99999999999999999999999999'), isEmpty);
    expect(index.search('group:动画'), [fourth]);
    expect(index.search('星 续篇'), [first]);
    expect(index.search('tmdb:42'), [first, second]);
    expect(index.search('bgm:9'), [first, third]);
    expect(tmdb, [first, second]);
    expect(bgm, [first, third]);
    expect(ranked, [second, first, third, fourth]);
    expect(groups, [fourth]);
    expect(index.search(''), [first, third, second, fourth]);
  });

  test('连续增删搜索约束与重复外部 ID 保持全部命中和原始顺序', () {
    const items = [
      Work(id: 'a', title: '轻音少女', tmdbId: 1, bangumiId: 2),
      Work(id: 'b', title: '剧场版 轻音少女', tmdbId: 1, bangumiId: 2),
      Work(id: 'c', title: '轻音', tmdbId: 3),
      Work(id: 'd', title: '其他', originalTitle: '轻音少女'),
    ];
    final index = LibrarySearchIndex(
      items: items,
      workOf: (work) => work,
      releaseGroupsOf: (_) => const ['VCB-Studio'],
    );
    for (final query in [
      '轻',
      '轻音',
      '轻音少女',
      '轻音少女 剧场版',
      '轻音少女',
      'tmdb:1',
      'bgm:2',
      'tmdb:3',
      'group:VCB',
      'group:VCB Studio',
      'group:VCB',
      '',
      '轻音',
      '剧场版',
      '轻音少女',
    ]) {
      final reference = LibrarySearchMatcher.filterAndRank(
        items: items,
        workOf: (work) => work,
        releaseGroupsOf: (_) => const ['VCB-Studio'],
        rawQuery: query,
      );
      expect(index.search(query), reference, reason: query);
    }
  });

  test('5000 部作品连续搜索五轮基准及顺序保护', () {
    final items = List.generate(
      5000,
      (i) => (
        work: Work(
          id: 'work-$i',
          title: i % 3 == 0 ? '轻音少女 第 $i 话' : '剧场版 动画作品 $i',
          originalTitle: 'Ａｎｉｍｅ Series $i',
          year: 2000 + i % 25,
          tmdbId: 100000 + i,
          bangumiId: 200000 + i,
        ),
        groups: i.isEven ? ['VCB-Studio', '喵萌奶茶屋'] : ['KissSub'],
      ),
    );
    const queries = [
      '轻',
      '轻音',
      '轻音少女',
      '轻音少女 2022',
      'Ａｎｉｍｅ',
      'anime series 12',
      'group:VCB',
      '压制组:喵萌',
      'ＴＭＤＢ:100123',
      'bgm-200456',
      '不存在的作品',
      '',
    ];
    List<String> reference(String query) => LibrarySearchMatcher.filterAndRank(
      items: items,
      workOf: (item) => item.work,
      releaseGroupsOf: (item) => item.groups,
      rawQuery: query,
    ).map((item) => item.work.id).toList();
    final expected = [for (final query in queries) reference(query)];
    final cold = Stopwatch()..start();
    final index = LibrarySearchIndex(
      items: items,
      workOf: (item) => item.work,
      releaseGroupsOf: (item) => item.groups,
    );
    List<String> run(String query) =>
        index.search(query).map((item) => item.work.id).toList();
    final first = [for (final query in queries) run(query)];
    cold.stop();
    expect(first, expected);
    expect(expected[8], ['work-123']);
    expect(expected[9], ['work-456']);
    expect(expected[10], isEmpty);
    expect(expected[11], hasLength(5000));
    final times = <int>[];
    for (var i = 0; i < 5; i++) {
      final timer = Stopwatch()..start();
      final actual = [for (final query in queries) run(query)];
      timer.stop();
      times.add(timer.elapsedMicroseconds);
      expect(actual, expected);
    }
    // 保存每个查询的完整有序身份，供优化前后精确对照。
    stdout.writeln(
      'SEARCH_BENCHMARK ${jsonEncode({'works': items.length, 'queries': queries.length, 'counts': expected.map((rows) => rows.length).toList(), 'search_us': times, 'cold_us': cold.elapsedMicroseconds})}',
    );
    stdout.writeln('SEARCH_ORDER ${jsonEncode(expected)}');
  });
}
