import 'package:engine_playback/engine_playback.dart';
import 'package:test/test.dart';

const _header =
    '[V4+ Styles]\r\n'
    'Format: Name, Fontname, Fontsize, Alignment\n'
    'Style: ED-CHS,华康翩翩体W5P,38,8\r\n'
    'Style: ED-CHT,華康翩翩體W5P,38,8\r\n'
    'Style: EDJP,Japanese,50,2\n'
    '[Events]\nFormat: Layer, Start, End, Style, Text\r\n';
const _cue = 'Dialogue: 0,0:22:14.46,0:22:19.95,';
const _japanese = r'EDJP,{\fad(200,200)}孤独とペダル';
const _simplified = r'ED-CHS,{\fad(200,200)}为了脚下的孤独';
const _traditional = r'ED-CHT,{\fad(200,200)}為了腳下的孤獨';

String _apply(String s, [SubtitleOpenCcMode mode = SubtitleOpenCcMode.toTraditional]) =>
    SubtitleContentProcessor.process(content: s, mode: mode).content;

void main() {
  test('简繁成对字体按目标正文选用，原文、换行、日文、时间轴与指令不变', () {
    const src = '$_header$_cue$_japanese\r\n$_cue$_simplified\n';
    const tc = '$_header$_cue$_japanese\r\n$_cue$_traditional\n';
    expect(_apply(src, SubtitleOpenCcMode.none), src);
    expect(_apply(src), tc);
    expect(_apply(tc, SubtitleOpenCcMode.toSimplified), src);
    expect(_apply(tc), tc);
    expect(_apply(src, SubtitleOpenCcMode.toSimplified), src);
  });

  test('按声明的样式列定位，保留对白内逗号和行内覆写', () {
    final src = _header.replaceFirst('End, Style', 'End, Name, Style') + _cue + r'ED-CHS, ED-CHS ,{\an8}脚,{\b1}独{\b0}';
    expect(_apply(src), endsWith(r'ED-CHS, ED-CHT ,{\an8}腳,{\b1}獨{\b0}'));
  });

  test('不将其他字体、布局不同、缺失或重名的同后缀样式当作配对字体', () {
    for (final h in [
      _header.replaceFirst('華康翩翩體W5P', '另一款'),
      _header.replaceFirst('W5P,38,8', 'W5P,48,8'),
      _header.replaceFirst('ED-CHT', 'ED2-CHT'),
      _header.replaceFirst('[Events]', 'Style: ED-CHT,華康翩翩體W5P,38,8\n[Events]'),
      _header.replaceFirst('[Events]', '[Fonts]\n[Events]'),
    ]) {
      expect(_apply('$h$_cue$_simplified'), endsWith(r'ED-CHS,{\fad(200,200)}爲了腳下的孤獨'));
    }
  });

  test('注释、绘图、日文与附件中的伪样式保持不变', () {
    const src =
        '$_header'
        'Comment: 0,0,0,ED-CHS,脚\n'
        '$_cue'
        r'ED-CHS,{\p1}m 1 2 l 3 4{\p0}'
        '\r\n'
        '$_cue'
        r'ED-CHS,孤独とペダル'
        '\n';
    expect(_apply(src), src);
  });
}
