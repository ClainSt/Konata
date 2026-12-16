import 'dart:convert';
import 'dart:typed_data';

import 'ass_uue_font_decoder.dart';
import 'subtitle_content_processor.dart';

typedef _FontRequest = ({String alias, int weight, bool italic});
typedef _Face = ({int? weight, bool? italic, Uint8List? cmap, int? glyphCount});

/// 按对白实际选用的内嵌字体检查汉字覆盖，不借用其他样式的字形。
abstract final class AssSubsetGlyphGuard {
  /// 返回没有对应字形的汉字码点。外部字体由播放器选择，此处不猜测其覆盖范围。
  /// 调用方已解码附件时，直接复用完整列表，仍核对字幕中声明的缺失附件。
  static Set<int> missingCodePoints(String ass, {List<AssEmbeddedFontEntry>? decodedFonts}) {
    if (!SubtitleContentProcessor.hasEmbeddedFonts(ass)) return const <int>{};
    final fonts = _EmbeddedFonts();
    final styles = <String, _FontRequest>{};
    final events = <({String style, String text})>[];
    var section = '';
    var nameCol = 0;
    var fontCol = 1;
    var boldCol = 7;
    var italicCol = 8;
    var styleCol = 3;
    var textCol = 9;
    for (final raw in LineSplitter.split(ass)) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('[') && line.endsWith(']')) {
        final header = line.toLowerCase();
        // 编码数据也可能以方括号包住整行，附件内只认已知的段落标题。
        if (section != '[fonts]' || AssUueFontDecoder.sectionNames.contains(header)) {
          fonts.flush();
          section = header;
          continue;
        }
      }
      if (section == '[fonts]') {
        fonts.addLine(line, decode: decodedFonts == null);
        continue;
      }
      if (line.startsWith(';')) {
        final alias = _subsetMarker.firstMatch(line)?.group(1);
        if (alias != null) fonts.declare(alias);
        continue;
      }
      final colon = line.indexOf(':');
      if (colon < 0) continue;
      final key = line.substring(0, colon).trim().toLowerCase();
      final body = line.substring(colon + 1);
      if (section == '[v4+ styles]' || section == '[v4 styles]' || section == '[v4++ styles]') {
        final values = body.split(',');
        if (key == 'format') {
          final fields = values.map(_key).toList();
          nameCol = fields.indexOf('name');
          fontCol = fields.indexOf('fontname');
          boldCol = fields.indexOf('bold');
          italicCol = fields.indexOf('italic');
        } else if (key == 'style' &&
            nameCol >= 0 &&
            fontCol >= 0 &&
            nameCol < values.length &&
            fontCol < values.length) {
          bool enabled(int col) => col >= 0 && col < values.length && (int.tryParse(values[col].trim()) ?? 0) != 0;
          styles[_key(values[nameCol])] = (
            alias: _fontKey(values[fontCol]),
            weight: enabled(boldCol) ? 700 : 400,
            italic: enabled(italicCol),
          );
        }
      } else if (section == '[events]') {
        if (key == 'format') {
          final fields = body.split(',').map(_key).toList();
          styleCol = fields.indexOf('style');
          textCol = fields.indexOf('text');
        } else if (key == 'dialogue' && textCol >= 0) {
          final values = body.split(',');
          if (textCol >= values.length) continue;
          final style = styleCol >= 0 && styleCol < textCol ? _key(values[styleCol]) : 'default';
          events.add((style: style, text: values.skip(textCol).join(',')));
        }
      }
    }
    fonts.flush();
    if (decodedFonts != null) {
      for (final font in decodedFonts) {
        fonts.index(font.fontName, font.bytes);
      }
    }
    final needed = <_FontRequest, Set<int>>{};
    for (final event in events) {
      _collect(
        event.text,
        styles[event.style] ?? styles['default'] ?? (alias: '', weight: 400, italic: false),
        styles,
        needed,
      );
    }
    return fonts.missing(needed);
  }

  static final _subsetMarker = RegExp(r'^;\s*Font Subset:\s*(\S+)\s+-\s+', caseSensitive: false);
  static final _overrides = RegExp(r'\{([^}]*)\}');
  static final _tags = RegExp(
    r'\\(?:t\s*\((?:[^()]|\([^()]*\))*\)|fn([^\\]*)|r([^\\]*)|p\s*(\d+)|([bi])\s*(-?\d*)\s*(?=\\|$))',
  );

  static void _collect(
    String text,
    _FontRequest base,
    Map<String, _FontRequest> styles,
    Map<_FontRequest, Set<int>> needed,
  ) {
    var style = base;
    var alias = style.alias;
    var weight = style.weight;
    var italic = style.italic;
    var drawing = false;
    var start = 0;
    void collectUntil(int end) {
      if (drawing || alias.isEmpty || start == end) return;
      final points = needed.putIfAbsent((alias: alias, weight: weight, italic: italic), () => <int>{});
      points.addAll(text.substring(start, end).runes.where(_isHan));
    }

    for (final block in _overrides.allMatches(text)) {
      collectUntil(block.start);
      start = block.end;
      // 跳过动画参数及其中的裁剪等子指令，避免其内部指令改变后续正文样式。
      for (final tag in _tags.allMatches(block.group(1)!)) {
        if (tag[1] != null) {
          final name = _fontKey(tag[1]!);
          // 空字体指令恢复最近一次指定的样式，空样式指令才回到对白初始样式。
          alias = name.isEmpty || name == '0' ? style.alias : name;
        } else if (tag[2] != null) {
          style = styles[_key(tag[2]!)] ?? base;
          alias = style.alias;
          weight = style.weight;
          italic = style.italic;
          drawing = false;
        } else if (tag[3] != null) {
          drawing = tag[3]!.codeUnits.any((digit) => digit != 0x30);
        } else if (tag[4] == 'b') {
          weight = switch (int.tryParse(tag[5]!)) {
            0 => 400,
            1 => 700,
            final int w when w >= 100 && w <= 900 => w,
            _ => style.weight,
          };
        } else if (tag[4] == 'i') {
          italic = switch (tag[5]) {
            '0' => false,
            '1' => true,
            _ => style.italic,
          };
        }
      }
    }
    collectUntil(text.length);
  }

  static bool _isHan(int c) =>
      (c >= 0x3400 && c <= 0x4dbf) ||
      (c >= 0x4e00 && c <= 0x9fff) ||
      (c >= 0xf900 && c <= 0xfaff) ||
      (c >= 0x20000 && c <= 0x2a6df) ||
      (c >= 0x2a700 && c <= 0x2ee5f) ||
      (c >= 0x2f800 && c <= 0x2fa1f) ||
      (c >= 0x30000 && c <= 0x3347f);
}

String _key(String name) => name.trim().toLowerCase();
String _fontKey(String name) {
  final key = _key(name);
  return key.startsWith('@') ? key.substring(1) : key;
}

/// 逐个解码附件，保留失效别名。每个字体仅解析一次表目录，同一汉字只查一次。
final class _EmbeddedFonts {
  static final _extension = RegExp(r'\.(?:otf|ttf|ttc|otc)$');
  static final _suffix = RegExp(r'_(?:\d+_(\d+)_(\d+)|([bi]*)\d+)$');
  static final _subsetName = RegExp(r'^(?:f[0-9a-f]{7}$|[a-z0-9]{6,12}\+)');
  final _families = <String, List<_Face>>{};
  final _files = <String, List<_Face>>{};
  final _payload = StringBuffer();
  String? _attachment;

  void declare(String name) => _files.putIfAbsent(_fontKey(name), () => []);

  void addLine(String line, {required bool decode}) {
    const prefix = 'fontname:';
    if (line.length >= prefix.length && line.substring(0, prefix.length).toLowerCase() == prefix) {
      flush();
      final name = line.substring(prefix.length);
      for (final alias in _fileAliases(name)) {
        declare(alias);
      }
      if (decode) _attachment = name;
    } else if (_attachment != null) {
      _payload.write(line);
    }
  }

  void flush() {
    final name = _attachment;
    if (name == null) return;
    _attachment = null;
    final encoded = _payload.toString();
    _payload.clear();
    try {
      index(name, AssUueFontDecoder.decode(encoded));
    } on FormatException {
      return;
    }
  }

  static Set<String> _fileAliases(String name) {
    final stem = _fontKey(name).replaceFirst(_extension, '');
    return {stem, stem.replaceFirst(_suffix, '')};
  }

  // 字体集合中的表偏移相对于整个附件。校验偏移数组再遍历，并限制异常目录造成的重复解析。
  static const _collectionMagic = 0x74746366;
  static const _maxFaces = 256;
  static const _maxTables = 512;
  static const _maxNameRecords = 2048;
  static const _maxNameBytes = 1024;
  static const _maxFaceNameBytes = 64 * 1024;

  void index(String name, Uint8List data) {
    if (!AssUueFontDecoder.isValidFontMagic(data)) return;
    final header = ByteData.sublistView(data);
    if (header.getUint32(0) != _collectionMagic) {
      _indexFace(data, 0, name);
      return;
    }
    final count = header.getUint32(8);
    final end = 12 + count * 4;
    if (count == 0 || count > _maxFaces || end > data.length) return;
    final offsets = <int>{};
    for (var pos = 12; pos < end; pos += 4) {
      final offset = header.getUint32(pos);
      if (offset < end || offset + 12 > data.length || !offsets.add(offset)) continue;
      // 多字面集合的附件名不代表每个字体族，只接受各自的内部名称。
      _indexFace(data, offset, count == 1 ? name : null);
    }
  }

  void _indexFace(Uint8List data, int offset, String? file) {
    final header = Uint8List.sublistView(data, offset, offset + 12);
    if (!AssUueFontDecoder.isValidFontMagic(header)) return;
    final info = ByteData.sublistView(header);
    if (info.getUint32(0) == _collectionMagic) return;
    final count = info.getUint16(4);
    final start = offset + 12;
    if (count == 0 || count > _maxTables || start + count * 16 > data.length) return;
    final directory = Uint8List.sublistView(data, start, start + count * 16);
    var invalid = false;
    Uint8List? table(String tag) {
      final entry = AssUueFontDecoder.findTableRecord(directory, count, tag);
      if (entry == null) return null;
      final end = entry.offset + entry.length;
      if (end > data.length || (entry.offset < start + directory.length && end > offset)) {
        invalid = true;
        return null;
      }
      return Uint8List.sublistView(data, entry.offset, entry.offset + entry.length);
    }

    final suffix = file == null ? null : _suffix.firstMatch(_fontKey(file).replaceFirst(_extension, ''));
    final flags = suffix?[3];
    int? weight = flags != null ? (flags.contains('b') ? 700 : 400) : int.tryParse(suffix?[1] ?? '');
    bool? italic = flags != null ? flags.contains('i') : (suffix == null ? null : suffix[2] != '0');
    // 附件名常记录请求的字重，实际字面应以字体内部的字重、斜体及倾斜标记为准。
    final metrics = table('OS/2');
    if (metrics != null) {
      if (metrics.length < 64) {
        invalid = true;
      } else {
        final os2 = ByteData.sublistView(metrics);
        final actualWeight = os2.getUint16(4);
        final selection = os2.getUint16(62);
        if (actualWeight >= 1 && actualWeight <= 1000) weight = actualWeight;
        italic = (selection & 0x201) != 0;
      }
    }
    final maxp = table('maxp');
    if (maxp != null && maxp.length < 6) invalid = true;
    final names = table('name');
    final cmap = table('cmap');
    final _Face face = (
      weight: weight,
      italic: italic,
      cmap: invalid ? null : cmap,
      glyphCount: maxp != null && maxp.length >= 6 ? ByteData.sublistView(maxp).getUint16(4) : null,
    );
    if (names != null) {
      for (final alias in _fontNames(names).toSet()) {
        _families.putIfAbsent(alias, () => []).add(face);
      }
    }
    if (file != null) {
      for (final alias in _fileAliases(file)) {
        _files.putIfAbsent(alias, () => []).add(face);
      }
    }
  }

  // 附件文件名并不一定等于字体族名，读取字体内部的族名、全名和排版名。
  static Iterable<String> _fontNames(Uint8List table) sync* {
    if (table.length < 6) return;
    final data = ByteData.sublistView(table);
    final count = data.getUint16(2);
    final storage = data.getUint16(4);
    if (count > _maxNameRecords || storage < 6 + count * 12 || storage > table.length) return;
    var remaining = _maxFaceNameBytes;
    for (var pos = 6; pos < 6 + count * 12; pos += 12) {
      final platform = data.getUint16(pos);
      final id = data.getUint16(pos + 6);
      if ((platform != 0 && platform != 3) || !const {1, 4, 6, 16}.contains(id)) continue;
      final len = data.getUint16(pos + 8);
      final offset = storage + data.getUint16(pos + 10);
      if (len == 0 || len.isOdd || len > _maxNameBytes || offset + len > table.length) continue;
      remaining -= len;
      if (remaining < 0) return;
      yield _fontKey(String.fromCharCodes([for (var i = offset; i < offset + len; i += 2) data.getUint16(i)]));
    }
  }

  // 仅比较同名候选。未知属性不能排除，字重和斜体各有更接近的候选时保留两者。
  static List<_Face> _candidates(List<_Face> faces, _FontRequest request) {
    if (faces.length < 2) return faces;
    bool unknown(_Face face) => face.weight == null || face.italic == null;
    int distance(_Face face) => (face.weight! - request.weight).abs();
    var best = 0x7fffffff;
    var bestSameSlant = best;
    for (final face in faces) {
      if (unknown(face)) continue;
      final diff = distance(face);
      if (diff < best) best = diff;
      if (face.italic == request.italic && diff < bestSameSlant) bestSameSlant = diff;
    }
    return faces.where((face) {
      if (unknown(face)) return true;
      if (face.italic == request.italic) return distance(face) == bestSameSlant;
      return distance(face) == best && best < bestSameSlant;
    }).toList();
  }

  Set<int> missing(Map<_FontRequest, Set<int>> needed) {
    final result = <int>{};
    for (final entry in needed.entries) {
      final alias = entry.key.alias;
      final faces = _families[alias] ?? _files[alias];
      if (faces == null && !_subsetName.hasMatch(alias)) continue;
      final candidates = _candidates(faces ?? const [], entry.key);
      // 无法区分的同族字面须全部覆盖当前字，不能用别的字面掩盖当前样式的缺字。
      for (final point in entry.value) {
        if (candidates.isEmpty ||
            candidates.any(
              (face) =>
                  face.cmap == null ||
                  !AssUueFontDecoder.cmapTableContainsCodePoint(face.cmap!, point, glyphCount: face.glyphCount),
            )) {
          result.add(point);
        }
      }
    }
    return result;
  }
}
