import 'dart:convert';

import 'opencc_dictionaries.dart';

/// 只采用字幕作者声明、仅字体不同的简繁成对样式，避免猜测字体名或更改排版。
abstract final class AssChineseStylePairs {
  static final _suffix = RegExp(r'(?:^|[-_. ])ch[st]$', caseSensitive: false);

  static Map<String, String> read(String ass, {required bool toSimplified}) {
    final styles = <String, ({String name, String font, String layout})>{};
    final duplicates = <String>{};
    var inStyles = false;
    var nameIndex = 0;
    var fontIndex = 1;
    for (final raw in LineSplitter.split(ass)) {
      final line = raw.trim();
      if (line.startsWith('[') && line.endsWith(']')) {
        final section = line.toLowerCase();
        if (section == '[events]') break;
        inStyles = section == '[v4+ styles]' || section == '[v4 styles]' || section == '[v4++ styles]';
        continue;
      }
      if (!inStyles) continue;
      final colon = line.indexOf(':');
      if (colon < 0) continue;
      final type = line.substring(0, colon).trim().toLowerCase();
      final fields = line.substring(colon + 1).split(',').map((s) => s.trim()).toList();
      if (type == 'format') {
        final names = fields.map((s) => s.toLowerCase()).toList();
        nameIndex = names.indexOf('name');
        fontIndex = names.indexOf('fontname');
        continue;
      }
      if (type != 'style' ||
          nameIndex < 0 ||
          fontIndex < 0 ||
          nameIndex >= fields.length ||
          fontIndex >= fields.length) {
        continue;
      }
      final name = fields[nameIndex];
      if (!_suffix.hasMatch(name)) continue;
      final key = name.toLowerCase();
      if (styles.containsKey(key)) duplicates.add(key);
      final font = fields[fontIndex];
      fields[nameIndex] = fields[fontIndex] = '';
      styles[key] = (name: name, font: font, layout: fields.join(','));
    }

    final pairs = <String, String>{};
    for (final MapEntry(:key, value: source) in styles.entries) {
      if (!key.endsWith(toSimplified ? 'cht' : 'chs') || duplicates.contains(key)) continue;
      final other = key.substring(0, key.length - 1) + (toSimplified ? 's' : 't');
      final target = styles[other];
      if (target == null || duplicates.contains(other) || source.layout != target.layout) continue;
      if (source.font == target.font || source.font.isEmpty || target.font.isEmpty) continue;
      final simplified = toSimplified ? target.font : source.font;
      final traditional = toSimplified ? source.font : target.font;
      if (OpenCcDictionaries.convert(traditional, toSimplified: true) == simplified) {
        pairs[key] = target.name;
      }
    }
    return pairs;
  }
}
