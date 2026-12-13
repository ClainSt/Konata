import 'package:engine_playback/engine_playback.dart';
import 'package:test/test.dart';

void main() {
  group('和声按距离和原始下标选取时间槽', () {
    test('两侧等距时归后一句，连续片段保留时序和逐字标记', () {
      final doc = LrcParser.parseText('''
[00:02.000]前
[00:02.250]后
[00:02.330]bg:丙
[00:02.125]bg:<00:02.125>甲<00:02.150-00:02.220>乙
[00:04.500]尾
''');
      expect(doc.lines.map((l) => l.primaryText), ['前', '后', '尾']);
      expect(doc.lines.first.harmonyWords, isEmpty);
      final words = doc.lines[1].harmonyWords;
      expect(words.map((s) => s.text), ['甲', '乙', '丙']);
      expect(words.every((s) => s.isHarmony), isTrue);
      expect(words.first.endSeconds, 2.15);
      expect(words[1].endSeconds, 2.22);
      expect(() => words.clear(), throwsUnsupportedError);
      expect(doc.lines[1].endSeconds, 4.5);
    });

    test('更晚追加的独立和声在等距时优先，下一句仍可回到主唱', () {
      final doc = LrcParser.parseText('''
[offset:500]
[00:00.750]主
[00:00.500]bg:独立
[00:00.625]bg:相同距离
[00:00.630]bg:靠近主唱
[00:02.000]bg:尾声
[00:02.140]bg:附和
''');
      expect(doc.lines.map((l) => l.primaryText), ['独立', '主', '尾声']);
      expect(doc.lines.map((l) => l.startSeconds), [0, 0.25, 1.5]);
      expect(doc.lines.map((l) => l.endSeconds), [0.25, 1.5, null]);
      expect(doc.lines.map((l) => l.harmonyWords.map((s) => s.text)), [
        ['独立', '相同距离'],
        ['靠近主唱'],
        ['尾声', '附和'],
      ]);
    });

    test('没有主唱时以独立行的起点计算容差，不按上一条附和累加', () {
      final doc = LrcParser.parseText('''
[00:00.000]bg:开始
[00:00.150]bg:边界
[00:00.151]bg:超出
[00:00.170]bg:继续
''');
      expect(doc.lines.map((l) => l.primaryText), ['开始', '超出']);
      expect(doc.lines.first.harmonyWords.map((s) => s.text), ['开始', '边界']);
      expect(doc.lines.last.harmonyWords.map((s) => s.text), ['超出', '继续']);
    });

    test('分块双语同一时间保留两条主唱，和声挂到最后一个同时间主唱', () {
      final doc = LrcParser.parseText('''
[00:01.000]第一声
[00:01.000]第二声
[00:11.000]尾句
[00:01.000]译一
[00:01.000]译二
[00:11.000]译三
[00:00.950]bg:和声
''');
      final first = doc.lines.where((l) => l.startSeconds == 1).toList();
      expect(first, hasLength(2));
      expect(first.first.harmonyWords, isEmpty);
      expect(first.last.harmonyWords.single.text, '和声');
      expect(first.expand((l) => l.secondaryLines), ['译一', '译二']);
    });
  });

  test('逐字起止保留前导词、相邻空标签、显式结束、逆序及末尾时长', () {
    final words = LyricVersionMatcher.parseInlineWordSpans(
      '前<00:00.20>甲<00:01.25><00:01.5-00:02.25>乙<00:02.0>丙<00:01.75>尾',
      lineStart: 0.25,
      offsetSeconds: 0.5,
      isHarmony: true,
    );
    expect(words.map((s) => (s.text, s.startSeconds, s.endSeconds)), [
      ('前', 0.25, 0.25),
      ('甲', 0.0, 0.75),
      ('乙', 1.0, 1.75),
      ('丙', 1.5, 1.5),
      ('尾', 1.25, 1.75),
    ]);
    expect(words.every((s) => s.isHarmony), isTrue);
  });

  test('普通歌词保留三秒时长，纯时间标签不生成空词', () {
    List<TimedLyricSpan> parse(String text) =>
        LyricVersionMatcher.parseInlineWordSpans(
          text,
          lineStart: 3,
          isHarmony: false,
          offsetSeconds: -0.25,
        );
    expect(parse('<00:01><00:02.50>'), isEmpty);
    final plain = parse('原句').single;
    expect((plain.text, plain.startSeconds, plain.endSeconds), ('原句', 3, 6));
    final tagged = parse('<00:01-00:00.90>主唱').single;
    expect(
      (tagged.startSeconds, tagged.endSeconds, tagged.isHarmony),
      (1.25, 1.25, false),
    );
  });
}
