/// 仅供内置播放器的内存字幕使用，让可等价换算的底部居中对白跟随字幕位置。
String normalizeAssBottomAnchors(String content) {
  if (!content.contains(r'\pos')) return content;
  return _AssAnchors().normalize(content);
}

typedef _Style = ({int alignment, int left, int right});

final class _AssAnchors {
  static final _lines = RegExp(r'[^\r\n]+');
  static final _position = RegExp(r'\\pos\(\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*\)');
  static final _safeTag = RegExp(
    r'^(?:k[fo]?\d+|K\d+|fn(?!@).*|(?:[1-4]?c|[1-4]a|alpha)(?:&H[0-9A-Fa-f]+&?)?|'
    r'(?:b|i|u|s|fs|fscx|fscy|fsp|bord|shad|q)(?:[-+]?\d+(?:\.\d+)?)?)$',
  );

  final _styles = <String, _Style?>{};
  String _section = '';
  int _width = 0;
  int _height = 0;
  Map<String, int> _format = const {};

  String normalize(String content) {
    StringBuffer? result;
    var copied = 0;
    for (final match in _lines.allMatches(content)) {
      final line = match[0]!;
      final replacement = _process(line);
      if (replacement == null) continue;
      (result ??= StringBuffer())
        ..write(content.substring(copied, match.start))
        ..write(replacement);
      copied = match.end;
    }
    if (result == null) return content;
    result.write(content.substring(copied));
    return result.toString();
  }

  String? _process(String line) {
    final trimmed = line.trimLeft();
    if (trimmed.startsWith('[')) {
      _section = trimmed.trimRight().toLowerCase();
      _format = const {};
      return null;
    }
    if (_section != '[script info]' && _section != '[v4+ styles]' && _section != '[events]') return null;
    final colon = line.indexOf(':');
    if (colon < 0) return null;
    final key = line.substring(0, colon).trim().toLowerCase();
    if (_section == '[script info]') {
      if (key == 'playresx') _width = _width == 0 ? _resolution(line, colon) : -1;
      if (key == 'playresy') _height = _height == 0 ? _resolution(line, colon) : -1;
      return null;
    }
    if (key == 'format') {
      final columns = line.substring(colon + 1).toLowerCase().split(',');
      _format = {for (var i = 0; i < columns.length; i++) columns[i].trim(): i};
      if (_format.length != columns.length) _format = const {};
    } else if (_section == '[v4+ styles]' && key == 'style') {
      final fields = line.substring(colon + 1).split(',');
      final nameIndex = _format['name'];
      if (nameIndex == null || nameIndex >= fields.length) return null;
      final name = fields[nameIndex].trim();
      // 同名样式或缺列时不能确定播放器采用的边距。
      _styles[name] = name.isEmpty || _styles.containsKey(name) || fields.length != _format.length
          ? null
          : _readStyle(fields);
    } else if (_section == '[events]' && key == 'dialogue' && _width > 0 && _height > 0 && line.contains(r'\pos')) {
      return _dialogue(line, colon + 1);
    }
    return null;
  }

  int _resolution(String line, int colon) {
    final value = int.tryParse(line.substring(colon + 1).trim(), radix: 10);
    return value != null && value > 0 && value <= 0x7fffffff ? value : -1;
  }

  _Style? _readStyle(List<String> fields) {
    final alignment = _number(fields, 'alignment');
    final left = _number(fields, 'marginl');
    final right = _number(fields, 'marginr');
    final angle = _format['angle'];
    final font = _format['fontname'];
    if (alignment < 1 ||
        alignment > 9 ||
        left < 0 ||
        right < 0 ||
        (angle != null && double.tryParse(fields[angle].trim()) != 0) ||
        (font != null && fields[font].trimLeft().startsWith('@'))) {
      return null;
    }
    return (alignment: alignment, left: left, right: right);
  }

  int _number(List<String> fields, String column) {
    final index = _format[column];
    return index == null ? -1 : int.tryParse(fields[index].trim(), radix: 10) ?? -1;
  }

  String? _dialogue(String line, int start) {
    final styleIndex = _format['style'];
    final marginIndex = _format['marginv'];
    final effectIndex = _format['effect'];
    if (styleIndex == null || marginIndex == null || effectIndex == null || _format['text'] != _format.length - 1) {
      return null;
    }
    // 仅切分正文之前的字段，正文与定位坐标中的逗号保持原样。
    final fields = <String>[];
    var cursor = start;
    for (var i = 0; i < _format.length - 1; i++) {
      final comma = line.indexOf(',', cursor);
      if (comma < 0) return null;
      fields.add(line.substring(cursor, comma));
      cursor = comma + 1;
    }
    final style = _styles[fields[styleIndex].trim()];
    if (style == null || fields[effectIndex].trim().isNotEmpty || _number(fields, 'marginv') < 0) return null;
    final left = _number(fields, 'marginl');
    final right = _number(fields, 'marginr');
    if (left < 0 || right < 0 || (left == 0 ? style.left : left) != (right == 0 ? style.right : right)) return null;

    final text = line.substring(cursor);
    final pos = _position.firstMatch(text);
    if (pos == null || text.indexOf(r'\pos', pos.end) >= 0) return null;
    final x = double.parse(pos[1]!);
    final y = double.parse(pos[2]!);
    // 零边距会回退到样式默认值。仅接受居中且底部五分之一内能精确换算的坐标。
    if ((x - _width / 2).abs() > 1 || y < _height * .8 || y >= _height || y != y.truncateToDouble()) return null;
    if (!_plainBottomText(text, pos, style.alignment)) return null;
    final oldMargin = fields[marginIndex];
    fields[marginIndex] = oldMargin.replaceFirst(oldMargin.trim(), (_height - y.toInt()).toString());
    // Windows 内置 libmpv 0.42 实测，空变换保持原定位行不参与同层避让，
    // 直接删掉定位会让独立双语行互换上下。此写法仅用于 libass 内存副本。
    final converted = text.replaceRange(pos.start, pos.end, r'\t()');
    return '${line.substring(0, start)}${fields.join(',')},$converted';
  }

  bool _plainBottomText(String text, RegExpMatch pos, int alignment) {
    var cursor = 0;
    var anchored = false;
    var explicitBottom = false;
    while (cursor < text.length) {
      final open = text.indexOf('{', cursor);
      if (open < 0) break;
      if (!anchored && text.substring(cursor, open).trim().isNotEmpty) return false;
      final close = text.indexOf('}', open + 1);
      if (close < 0 || !text.startsWith(r'\', open + 1)) return false;
      final block = text.substring(open + 2, close);
      if (block.contains('{')) return false;
      for (final tag in block.split(r'\')) {
        if (tag == 'an2') {
          explicitBottom = true;
        } else if (tag.startsWith('pos')) {
          if (anchored || pos.start <= open || pos.end > close || tag.length != pos.end - pos.start - 1) return false;
          anchored = true;
        } else if (!_safeTag.hasMatch(tag)) {
          return false;
        }
      }
      cursor = close + 1;
    }
    return anchored && (explicitBottom || alignment == 2);
  }
}
