import 'package:engine_playback/src/application/playback/ass_bottom_anchor.dart';
import 'package:test/test.dart';

const _header = '''[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: 正文,思源黑体,50,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,30,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
''';
const _event = 'Dialogue: 0,0:00:00.00,0:00:02.50,正文,,0,0,0,,';
const _pos = r'{\pos(960,1000)}';
const _sample = '$_header$_event$_pos底部';

void main() {
  test('仅替换底部定位及垂直边距，保留同层双语构图、换行、字体和正文逗号', () {
    const text = r'{\an2\pos(960,1000)\fn子集字体_1}对白,{\i1}中文{\i0}\Nかな';
    const unchanged = '$_event普通行';
    const fonts = '[Fonts]\r\nfontname: 子集字体_1.ttf\r\n!&%+^,.-+';
    final prefix = '\uFEFF${_header.replaceAll('\n', '\r\n')}';
    final content = '$prefix$_event$text\r$_event$_pos双语\n$unchanged\r\n$fonts';
    final converted = normalizeAssBottomAnchors(content);
    final changed = _event.replaceFirst(',0,0,0,,', ',0,0,80,,');
    expect(
      converted,
      '$prefix$changed${text.replaceFirst(r'\pos(960,1000)', r'\t()')}\r$changed'
      r'{\t()}双语'
      '\n$unchanged\r\n$fonts',
    );
    expect(normalizeAssBottomAnchors(converted), same(converted));
  });

  test('按列名读取样式和对白，保留其他字段顺序、空格和独立的水平边距', () {
    const content = r'''[Script Info]
PlayResY: 720
PlayResX: 1280
[V4+ Styles]
Format: Name, MarginL, MarginR, Alignment, MarginV
Style: 字幕,10,15,8,30
[Events]
Format: Start, End, Style, MarginV, MarginL, MarginR, Effect, Text
Dialogue: 0:00:00.00,0:00:02.50,字幕, 0001 ,15,0,,{\an2}{\pos( 640.0 , 576.00 )}底部,保留
''';
    expect(
      normalizeAssBottomAnchors(content),
      content.replaceFirst(' 0001 ', ' 144 ').replaceFirst(r'\pos( 640.0 , 576.00 )', r'\t()'),
    );
  });

  test('简单逐字歌词保留时长与颜色，不影响独立的特效行', () {
    const lyrics = r'{\pos(960,1030)\k20}夜{\K10}空{\1c&HFF00FF&\kf30}中{\ko40}的星';
    const effect = r'{\pos(960,1030)\k10\t(0,100,\fs60)}特效';
    const content = '$_header$_event$lyrics\n$_event$effect';
    expect(
      normalizeAssBottomAnchors(content),
      content.replaceFirst(',0,0,0,,', ',0,0,50,,').replaceFirst(r'\pos(960,1030)', r'\t()'),
    );
  });

  test('跳过时序变换、移动、裁切、绘图、滚动、冲突定位和无法等价换算的坐标', () {
    for (final text in [
      r'{\an8\pos(960,1000)}顶部',
      r'{\a2\pos(960,1000)}旧式对齐',
      r'{\pos(960,1000)\move(0,0,1,1)}移动',
      r'{\pos(960,1000)}旋转{\org(0,0)}',
      r'{\pos(960,1000)\clip(0,0,10,10)}裁切',
      r'{\iclip(0,0,10,10)\pos(960,1000)}反向裁切',
      r'{\pos(960,1000)\p1}m 0 0 l 10 10{\p0}',
      r'{\pos(960,1000)\fad(200,300)}淡入',
      r'{\pos(960,1000)\kt100}定位歌词',
      r'{\pos(960,1000)\t(\fs65)}动态字号',
      r'{\pos(960,1000)}甲{\pos(960,1010)}乙',
      r'{\pos(960,1000)\r其他}样式重置',
      r'{\pos(960,1000}残缺',
      r'文本 \pos(960,1000)',
      r'{\pos(960,550)}中间',
      r'{\pos(960,1080)}零边距',
      r'{\pos(960,1100)}画面外',
      r'{\pos(960,1000.5)}非整数',
      r'{\pos(710,1000)}偏左',
      r'{\pos(960,1000)\frz30}旋转',
      r'没有定位',
    ]) {
      final content = '$_header$_event$text';
      expect(normalizeAssBottomAnchors(content), same(content), reason: text);
    }
  });

  test('跳过缺失、无效或重复的样式与分辨率，保留注释和非空效果字段', () {
    for (final content in [
      _sample.replaceFirst('PlayResX:', ';PlayResX:'),
      _sample.replaceFirst('PlayResY: 1080', 'PlayResY: 非数值'),
      _sample.replaceFirst('PlayResY:', 'PlayResY: 720\nPlayResY:'),
      _sample.replaceFirst('[V4+ Styles]', '[V4 Styles]'),
      _sample.replaceFirst('Style: 正文', 'Style: 未知'),
      _sample.replaceFirst('Style: 正文', 'Style: 正文,\nStyle: 正文'),
      _sample.replaceFirst('2,10,10,30,1', '8,10,10,30,1'),
      _sample.replaceFirst('2,10,10,30,1', '2,20,10,30,1'),
      _sample.replaceFirst('思源黑体', '@思源黑体'),
      _sample.replaceFirst('MarginV, Effect', 'MarginV, MarginV'),
      _sample.replaceFirst('Dialogue:', 'Comment:'),
      _sample.replaceFirst(',0,0,0,,', ',0,0,0,Banner;30,'),
      _sample.replaceFirst(',0,0,0,,', ',1,0,0,,'),
    ]) {
      expect(normalizeAssBottomAnchors(content), same(content));
    }
  });
}
