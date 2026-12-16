import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_playback/src/domain/playback/ass_subset_glyph_guard.dart';
import 'package:test/test.dart';

import '../support/playback_test_fixtures.dart';

String _attachment(String file, Uint8List data) {
  final encoded = AssUueFontDecoder.encode(data);
  return 'fontname: $file\n$encoded';
}

// 在最小字体的目录中插入字重、斜体表，并同步迁移其余表的绝对偏移。
Uint8List _face(String family, String chars, {int weight = 400, bool italic = false}) {
  final raw = PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: family, includeCjk: false, extraHan: chars);
  final count = ByteData.sublistView(raw).getUint16(4);
  final os2 = raw.length + 16;
  final out = Uint8List(os2 + 80)
    ..setRange(0, 12, raw)
    ..setRange(12, 16, 'OS/2'.codeUnits)
    ..setRange(28, os2, raw, 12);
  final data = ByteData.sublistView(out)
    ..setUint16(4, count + 1)
    ..setUint32(20, os2)
    ..setUint32(24, 78)
    ..setUint16(os2 + 4, weight)
    ..setUint16(os2 + 62, italic ? 1 : 0);
  for (var i = 0; i < count; i++) {
    final pos = 28 + i * 16 + 8;
    data.setUint32(pos, data.getUint32(pos) + 16);
  }
  return out;
}

Uint8List _collection(Uint8List left, Uint8List right) {
  const first = 20;
  final second = first + left.length;
  final out = Uint8List(second + right.length)
    ..setRange(0, 4, 'ttcf'.codeUnits)
    ..setRange(first, second, left)
    ..setRange(second, second + right.length, right);
  final data = ByteData.sublistView(out)
    ..setUint32(4, 0x00010000)
    ..setUint32(8, 2)
    ..setUint32(12, first)
    ..setUint32(16, second);
  for (final offset in [first, second]) {
    final count = data.getUint16(offset + 4);
    for (var i = 0; i < count; i++) {
      final pos = offset + 12 + i * 16 + 8;
      data.setUint32(pos, data.getUint32(pos) + offset);
    }
  }
  return out;
}

String _font(String file, String family, {bool hasHan = true, String extraHan = ''}) {
  final data = PlaybackTestFixtures.generateMinimalDualGlyphTtf(
    familyName: family,
    includeCjk: hasHan,
    extraHan: extraHan,
  );
  return _attachment(file, data);
}

String _ass(String text, String fonts, {String alias = 'F0ED1A02'}) =>
    '''
[Script Info]
; Font Subset: F0ED1A02 - 方正
[V4+ Styles]
Format: Name, Fontname, Fontsize
Style: Default,$alias,50
Style: Secondary,Other,60
Style: Plain,外部字库,54
[Fonts]
$fonts
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Comment: 0,0,0,Default,,0,0,0,,注释
Dialogue: 0,0,1,Default,人名,0,0,0,效果,$text
''';

void main() {
  final main = _font('F0ED1A02_0_400_0.ttf', 'F0ED1A02');
  final other = _font('latin.ttf', 'Other', hasHan: false);
  const missing = AssSubsetGlyphGuard.missingCodePoints;

  test('纯文本、无附件段的别名和未嵌入的外部字体均不拦截', () {
    expect(missing('对白里提到 [Fonts] 并不代表有内嵌字体'), isEmpty);
    expect(missing(_ass('文字', '').replaceAll('[Fonts]', '')), isEmpty);
    expect(missing(_ass('文字', main, alias: '外部字库')), isEmpty);
  });

  test('子集别名按自身字形判断，忽略非汉字、注释和非正文列，缺字按码点去重', () {
    expect(missing(_ass(r'中Aかな◎１２，\N中', main)), isEmpty);
    expect(missing(_ass('中,文文𠀀', main)), '文𠀀'.runes.toSet());
  });

  test('附件名不同时读取字体内部族名，其他附件的同字不能补足当前样式', () {
    expect(missing(_ass('中', '$main\n$other', alias: 'Other')), '中'.runes.toSet());
    expect(missing(_ass('中', '$main\n$other')), isEmpty);
  });

  test('转换后按目标字形核对原字体，重新生成覆盖繁体的子集后放行', () {
    final original = _font('F0ED1A02_0_400_0.ttf', 'F0ED1A02', extraHan: '为泪');
    final ass = _ass('为泪', original);
    final converted = SubtitleContentProcessor.process(content: ass, mode: SubtitleOpenCcMode.toTraditional);
    expect(missing(ass), isEmpty);
    expect(missing(converted.content), '爲淚'.runes.toSet());
    final rebuilt = _font('F0ED1A02_0_400_0.ttf', 'F0ED1A02', extraHan: '爲淚');
    expect(missing(converted.content.replaceFirst(original, rebuilt)), isEmpty);
  });

  test('内联换字体、切换命名样式和恢复原样式只影响其后的正文', () {
    final fonts = '$main\n$other';
    expect(missing(_ass(r'中{\fnOther}中{\fn}中', fonts)), '中'.runes.toSet());
    expect(missing(_ass(r'中{\rSecondary}缺{\r}中{\rPlain}字{\fn}文', fonts)), '缺'.runes.toSet());
    expect(missing(_ass(r'{\rSecondary\fn外部字库}字{\fn}中{\r}中', fonts)), '中'.runes.toSet());
    expect(missing(_ass(r'{\rSecondary\fn外部字库\fn0}中', fonts)), '中'.runes.toSet());
    expect(missing(_ass(r'中{\fn外部字库}字{\fn@f0ed1a02}文', fonts)), '文'.runes.toSet());
  });

  test('绘图指令、特效参数和行内注释不参与检测，取消绘图后继续检测', () {
    const text = r'{说明\pos(20,30)\t(0,10,\clip(1,2,3,4)\fnOther)}中{\p1}图{\pbo2}形{\p0}文{\p2}画{\r}字';
    expect(missing(_ass(text, '$main\n$other')), '文字'.runes.toSet());
  });

  test('普通子集附件放在对白之后，按实际列名定位字体、样式和含逗号的正文', () {
    final font = _font('ABCDEF+样本_B0.otf', 'ABCDEF+样本');
    final ass =
        '''
[V4 Styles]
Format: Fontname, Name
Style: ABCDEF+样本,Default
[Events]
Format: Style, Text
Dialogue: Default,中,文
[fonts]
$font
''';
    expect(missing(ass.replaceAll('\n', '\r\n')), '文'.runes.toSet());
  });

  test('损坏附件不阻断其他字体解析，已声明子集丢失时按实际引用的汉字拦截', () {
    const invalid = 'fontname: broken.ttf\n非编码';
    expect(missing(_ass('中', '$invalid\n$main')), isEmpty);
    expect(missing(_ass('中国', invalid)), '中国'.runes.toSet());
    expect(missing(_ass('汉', 'fontname: F0ED1A02_0_400_0.ttf\n!!!!')), '汉'.runes.toSet());
    expect(missing(_ass('字', invalid, alias: 'ABCDEF+样本')), '字'.runes.toSet());
    expect(missing(_ass('文', invalid, alias: '外部字库')), isEmpty);
  });

  test('复用已解码的附件，仍检查缺失的已声明子集与损坏的附件', () {
    final ass = _ass('中', main);
    final decoded = AssUueFontDecoder.extractEmbeddedFonts(ass);
    expect(missing(ass, decodedFonts: decoded), isEmpty);
    expect(missing(_ass('中', 'fontname: F0ED1A02.ttf\n损坏'), decodedFonts: decoded), isEmpty);
    expect(missing(ass, decodedFonts: const []), '中'.runes.toSet());
    final bad = AssUueFontDecoder.extractEmbeddedFonts(_ass('中', 'fontname: F0ED1A02.ttf\n!!!!'));
    expect(missing(ass, decodedFonts: bad), '中'.runes.toSet());
  });

  test('内嵌附件前后混用换行符时仍识别独立区段', () {
    final ass = _ass('中,文', main).replaceFirst('\n[Fonts]\n', '\r[Fonts]\n');
    expect(missing(ass), '文'.runes.toSet());
  });

  test('同名字体按实际字重和斜体选择，粗细、正斜之间不能互相补字', () {
    final fonts = [
      _attachment('A_0_700_0.ttf', _face('Same', '常')),
      _attachment('B_0_400_0.ttf', _face('Same', '粗', weight: 700)),
      _attachment('C.ttf', _face('Same', '斜', italic: true)),
      _attachment('D.ttf', _face('Same', '双', weight: 700, italic: true)),
      _attachment('E.ttf', _face('Same', '细', weight: 200)),
    ].join('\n');
    String styled(String text) => _ass(text, fonts, alias: 'Same')
        .replaceFirst('Name, Fontname, Fontsize', 'Name, Fontname, Fontsize, Italic, Bold')
        .replaceFirst('Secondary,Other,60', 'Secondary,Same,60,-1,-1');
    expect(missing(styled(r'常{\b1\bord2\blur2}粗{\b200}细{\b0\i1}斜{\rSecondary}双{\r}常')), isEmpty);
    expect(missing(styled(r'粗{\b1}常{\i1}斜{\b0}双{\rSecondary}细')), '粗常斜双细'.runes.toSet());
    expect(missing(styled(r'{\rSecondary\b0}斜{\i0}常{\b}粗{\i}双{\r}常')), isEmpty);
  });

  test('没有字重表时使用附件后缀，普通子集及云端附件均尊重内联选择', () {
    final fonts = [
      _font('Sample_0.ttf', 'Sample', hasHan: false, extraHan: '常'),
      _font('Sample_B0.ttf', 'Sample', hasHan: false, extraHan: '粗'),
      _font('Sample_0_400_1.ttf', 'Sample', hasHan: false, extraHan: '斜'),
    ].join('\n');
    expect(missing(_ass(r'常{\b1}粗{\b0\i1}斜', fonts, alias: 'Sample')), isEmpty);
    expect(missing(_ass(r'粗{\b1}斜{\b0\i1}常', fonts, alias: 'Sample')), '粗斜常'.runes.toSet());
  });

  test('同名字面选择有歧义时只承认共同覆盖的字形', () {
    final a = _attachment('one.ttf', _face('Same', '共同甲'));
    final b = _attachment('two.ttf', _face('Same', '共同乙'));
    expect(missing(_ass('共同甲乙', '$a\n$b', alias: 'Same')), '甲乙'.runes.toSet());
    final unknown = _font('unknown.ttf', 'Same', hasHan: false, extraHan: '乙');
    expect(missing(_ass(r'{\b1}乙', '$a\n$unknown', alias: 'Same')), '乙'.runes.toSet());
  });

  test('字体集合逐个字面读取并使用绝对表偏移，第二字面不得借用首个字面的字', () {
    final collection = _collection(_face('Left', '中'), _face('Right', '文'));
    final fonts = _attachment('Left.ttc', collection);
    final ass = _ass(r'文{\fnLeft}中', fonts, alias: 'Right');
    expect(missing(ass), isEmpty);
    expect(missing(_ass(r'中{\fnLeft}文', fonts, alias: 'Right')), '中文'.runes.toSet());
    final family = _collection(_face('Same', '细'), _face('Same', '粗', weight: 700));
    expect(missing(_ass(r'细{\b1}粗', _attachment('Family.ttc', family), alias: 'Same')), isEmpty);
    expect(missing(_ass(r'粗{\b1}细', _attachment('Family.ttc', family), alias: 'Same')), '粗细'.runes.toSet());
  });

  test('集合计数、偏移与字面目录越界时安全拒绝，不影响无关字体', () {
    for (final (offset, value) in [(8, 0xffffffff), (12, 0xffffffff), (12, 0), (12, 16)]) {
      final collection = _collection(_face('F0ED1A02', '中'), _face('Right', '文'));
      ByteData.sublistView(collection).setUint32(offset, value);
      final fonts = _attachment('Broken.ttc', collection);
      expect(missing(_ass('中', fonts)), '中'.runes.toSet());
      if (offset == 12) expect(missing(_ass('文', fonts, alias: 'Right')), isEmpty);
    }
    for (final offset in [20, 24]) {
      final invalid = _face('F0ED1A02', '中');
      ByteData.sublistView(invalid).setUint32(offset, 0xffffffff);
      expect(missing(_ass('中', _attachment('broken.ttf', invalid))), '中'.runes.toSet());
    }
  });

  test('字符映射指向字形数量之外的编号时按缺字处理', () {
    final data = _face('Same', '中');
    final info = ByteData.sublistView(data);
    final maxp = AssUueFontDecoder.findTableRecord(Uint8List.sublistView(data, 12), info.getUint16(4), 'maxp')!;
    info.setUint16(maxp.offset + 4, 2);
    expect(missing(_ass('中', _attachment('same.ttf', data), alias: 'Same')), '中'.runes.toSet());
  });
}
