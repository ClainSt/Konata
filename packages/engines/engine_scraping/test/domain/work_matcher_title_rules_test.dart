import 'package:engine_scraping/src/matching/work_matcher.dart';
import 'package:engine_scraping/src/matching/work_matcher_title_rules.dart';
import 'package:test/test.dart';

void main() {
  test('公共标题入口保持跨语种篇章扩展顺序和去重', () {
    expect(WorkMatcher.expandRomajiArcQueries(' Danganronpa 3 - Mirai Hen '), [
      'Danganronpa 3 - 未来篇',
      '未来篇',
    ]);
    expect(WorkMatcher.romajiArcSuffixesFor('Zetsubou Hen'), [
      '绝望篇',
      '絶望編',
      '絕望篇',
    ]);
    expect(WorkMatcher.expandRomajiArcQueries('  '), isEmpty);
    expect(WorkMatcher.romajiArcSuffixesFor('supermiraihen'), isEmpty);
    expect(
      WorkMatcher.canonTitleKey('剧场版 合成作品 第五章'),
      WorkMatcher.canonTitleKey('合成作品 第5章'),
    );
  });

  test('规范化后的篇章桥接保持原值、规范值与候选顺序', () {
    expect(WorkMatcherTitleRules.expandNormArcs('miraihen'), [
      'miraihen',
      '未来篇',
    ]);
    expect(WorkMatcherTitleRules.expandNormArcs('未来編'), [
      '未来編',
      '未来篇',
      'miraihen',
    ]);
    expect(WorkMatcherTitleRules.expandNormArcs(''), ['']);
    expect(WorkMatcherTitleRules.canonCjk('彈丸論破 絶望編'), '弹丸論破 绝望篇');
    expect(WorkMatcherTitleRules.extractTrailingCanonArc('作品未来編'), '未来篇');
    expect(WorkMatcherTitleRules.extractTrailingCanonArc('无篇章'), isNull);
    expect(
      WorkMatcherTitleRules.allArcSuffixes,
      containsAll(['miraihen', '未来篇']),
    );
  });
}
