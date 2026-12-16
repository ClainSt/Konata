import 'dart:convert';
import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart';
import 'package:xml/xml.dart';

import 'lyric_cleaner.dart';
import 'ttml_lyric_converter.dart';

/// QQ 音乐逐字歌词解析结果。
class QrcParseResult {
  /// 创建逐字歌词解析结果。
  const QrcParseResult({
    required this.lrcContent,
    required this.hasWordTiming,
    required this.credits,
    required this.validLineCount,
  });

  /// 携带精确结束时间（`<mm:ss.xxx-mm:ss.xxx>`）的增强 LRC 正文；无效或占位时为空。
  final String lrcContent;

  /// 是否包含有效逐字时间戳。
  final bool hasWordTiming;

  /// 清洗提取的制作人员署名列表。
  final List<String> credits;

  /// 清洗后的有效演唱行数。
  final int validLineCount;
}

/// QQ 音乐逐字歌词解析器（纯领域算法，密文解包由数据层解密器负责）。
///
/// 支持解析：
/// - 嵌套歌词属性外框或裸逐字正文；
/// - 逐字行 `[lineStartMs,lineDurMs]字(wordStartMs,wordDurMs)...` 与 `[offset:]` 全局偏移。
abstract final class QrcLyricParser {
  static const QrcParseResult _empty = QrcParseResult(
    lrcContent: '',
    hasWordTiming: false,
    credits: [],
    validLineCount: 0,
  );

  static final RegExp _wordTokenRegex = RegExp(r'\((\d+),(\d+)\)');
  static final RegExp _offsetTagRegex = RegExp(r'^\[offset\s*:\s*([+-]?\d+)\s*\]$', caseSensitive: false);
  static final RegExp _lyricContentAttrRegex = RegExp(r'LyricContent="([\s\S]*?)"');

  /// 解析已解密的逐字歌词外框或正文为保留精确逐字结束时间的增强 LRC。
  static QrcParseResult parse(String decryptedQrc) {
    final content = _extractLyricContent(decryptedQrc);
    if (content.trim().isEmpty) return _empty;

    final decoded = CueLyricAlignmentHelper.decodeHtmlEntities(content);
    var offsetMillis = 0;
    final rawLines = <({int startMs, int durMs, String body})>[];

    for (final rawLine in decoded.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final offsetMatch = _offsetTagRegex.firstMatch(line);
      if (offsetMatch != null) {
        offsetMillis = int.tryParse(offsetMatch.group(1)!) ?? offsetMillis;
        continue;
      }
      final lineMatch = _lineRegex.firstMatch(line);
      if (lineMatch == null) continue;
      final startMs = int.tryParse(lineMatch.group(1)!) ?? 0;
      final durMs = int.tryParse(lineMatch.group(2)!) ?? 0;
      final body = lineMatch.group(3) ?? '';
      if (body.trim().isEmpty) continue;
      rawLines.add((startMs: startMs, durMs: durMs, body: body));
    }

    if (rawLines.isEmpty) return _empty;

    final builder = _WordLyricBuilder(_wordTokenRegex, offset: offsetMillis / 1000.0, timingAfterWord: true);
    for (final item in rawLines) {
      builder.add(item.startMs, item.durMs, item.body);
    }
    return builder.finish(QrcParseResult.new);
  }

  /// 从 XML 外壳提取 `LyricContent` 属性；若内部包含未转义特殊字符则降级正则提取。
  static String _extractLyricContent(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.contains('<Lyric_') && !trimmed.contains('LyricContent=')) {
      return trimmed;
    }
    try {
      final doc = XmlDocument.parse(trimmed);
      for (final el in doc.descendantElements) {
        final content = el.getAttribute('LyricContent');
        if (content != null && content.trim().isNotEmpty) {
          return content;
        }
      }
      return _lyricContentAttrRegex.firstMatch(trimmed)?.group(1) ?? trimmed;
    } on XmlException {
      // 歌词正文偶发包含未转义特殊字符，回退至属性边界提取。
      return _lyricContentAttrRegex.firstMatch(trimmed)?.group(1) ?? trimmed;
    }
  }
}

/// 网易云逐字歌词（YRC）解析结果。
class YrcParseResult {
  /// 创建逐字歌词解析结果。
  const YrcParseResult({
    required this.lrcContent,
    required this.hasWordTiming,
    required this.credits,
    required this.validLineCount,
  });

  /// 携带精确结束时间（`<mm:ss.xxx-mm:ss.xxx>`）的增强 LRC 正文；无效或占位时为空。
  final String lrcContent;

  /// 是否包含有效逐字时间戳。
  final bool hasWordTiming;

  /// 从头部 JSON 元数据或署名行提取的制作人员信息。
  final List<String> credits;

  /// 清洗后的有效演唱行数。
  final int validLineCount;
}

/// 网易云 YRC 逐字歌词解析器（纯领域算法）。
///
/// 支持解析：
/// - 头部或尾部 JSON 元数据行并提取制作人员署名；
/// - 逐字行 `[lineStartMs,lineDurMs](wordStartMs,wordDurMs,0)字...`，完整保留每个字的结束时间。
abstract final class YrcLyricParser {
  static const YrcParseResult _empty = YrcParseResult(
    lrcContent: '',
    hasWordTiming: false,
    credits: [],
    validLineCount: 0,
  );

  static final RegExp _wordTokenRegex = RegExp(r'\((-?\d+),(-?\d+)(?:,-?\d+)?\)');

  /// 将网易云 YRC 原文转换为保留精确逐字结束时间的增强 LRC。
  static YrcParseResult parse(String rawYrc) {
    final decoded = CueLyricAlignmentHelper.decodeHtmlEntities(rawYrc).trim();
    if (decoded.isEmpty) return _empty;

    final builder = _WordLyricBuilder(_wordTokenRegex);
    final credits = builder.credits;

    for (final rawLine in decoded.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      if (line.startsWith('{') && line.endsWith('}')) {
        final jsonText = _extractJsonMetadataLine(line);
        if (jsonText != null &&
            jsonText.isNotEmpty &&
            !LyricCleaner.isContributorOrNoiseLine(jsonText) &&
            !credits.contains(jsonText)) {
          credits.add(jsonText);
        }
        continue;
      }

      final lineMatch = _lineRegex.firstMatch(line);
      if (lineMatch == null) continue;
      final lineStartMs = int.tryParse(lineMatch.group(1)!) ?? 0;
      final lineDurMs = int.tryParse(lineMatch.group(2)!) ?? 0;
      final body = lineMatch.group(3) ?? '';
      if (body.trim().isEmpty) continue;

      builder.add(lineStartMs, lineDurMs, body);
    }
    return builder.finish(YrcParseResult.new);
  }

  /// 提取网易云 YRC 首尾 JSON 署名对象中的拼接文本。
  static String? _extractJsonMetadataLine(String rawJson) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return null;
      final chunks = decoded['c'];
      if (chunks is! List) return null;
      final buf = StringBuffer();
      for (final item in chunks) {
        if (item is Map && item['tx'] is String) {
          buf.write(item['tx'] as String);
        }
      }
      final joined = buf.toString().trim();
      return joined.isEmpty ? null : joined;
    } on FormatException {
      return null;
    }
  }
}

/// 两种逐字格式共用的行头为起始毫秒、持续毫秒及正文。
final RegExp _lineRegex = RegExp(r'^\[(\d+),(\d+)\](.*)$');

/// 按词块重建带结束时间的增强 LRC，过滤占位、署名和噪声行。
final class _WordLyricBuilder {
  _WordLyricBuilder(this.tokenPattern, {this.offset = 0, this.timingAfterWord = false});

  final RegExp tokenPattern;
  final double offset;
  final bool timingAfterWord;
  final credits = <String>[];
  final _output = StringBuffer();
  var _validLines = 0;
  var _hasWordTiming = false;
  var _hasPlaceholder = false;

  double _seconds(int ms) => ms / 1000.0 - offset;

  void add(int startMs, int durationMs, String body) {
    final start = math.max(0.0, _seconds(startMs));
    final end = durationMs > 0 ? _seconds(startMs + durationMs) : start;
    final tokens = tokenPattern.allMatches(body).toList();
    final plain = StringBuffer();
    final timed = StringBuffer();
    var hasWord = false;

    // QRC 的时间标记在字后，YRC 的在字前。无标记纯文本和 QRC 尾部均原样保留。
    var cursor = 0;
    for (var i = 0; i < tokens.length; i++) {
      final current = tokens[i];
      final next = i + 1 < tokens.length ? tokens[i + 1] : null;
      final piece = timingAfterWord
          ? body.substring(cursor, current.start)
          : body.substring(current.end, next?.start ?? body.length);
      cursor = current.end;
      if (piece.isEmpty) continue;

      final wordMs = int.tryParse(current.group(1)!) ?? startMs;
      final duration = int.tryParse(current.group(2)!) ?? 0;
      final wordStart = math.max(0.0, _seconds(wordMs));
      final double wordEnd;
      if (duration > 0) {
        final explicitEnd = _seconds(wordMs + duration);
        wordEnd = timingAfterWord ? math.max(wordStart, explicitEnd) : explicitEnd;
      } else if (next != null) {
        wordEnd = math.max(wordStart, _seconds(int.tryParse(next.group(1)!) ?? wordMs));
      } else {
        wordEnd = math.max(wordStart, timingAfterWord ? math.max(start, end) : end);
      }
      plain.write(piece);
      timed.write(LyricVersionMatcher.formatWordSpanTag(wordStart, wordEnd));
      timed.write(piece);
      hasWord = true;
    }
    if (tokens.isEmpty || (timingAfterWord && cursor < body.length)) {
      final tail = body.substring(cursor);
      plain.write(tail);
      timed.write(tail);
    }

    final text = plain.toString().trim();
    if (text.isEmpty) return;
    if (LyricCleaner.isPlaceholderLine(text)) {
      _hasPlaceholder = true;
      return;
    }
    if (LyricCleaner.isContributorOrNoiseLine(text)) return;
    if (LyricCleaner.isCreditLine(text, timeSeconds: start, isLeadingSection: _validLines == 0)) {
      if (!credits.contains(text)) credits.add(text);
      return;
    }
    _validLines++;
    _hasWordTiming = _hasWordTiming || hasWord;
    _output.writeln('[${TtmlLyricConverter.formatLrcTag(start)}]${timed.toString().trim()}');
  }

  T finish<T>(
    T Function({
      required String lrcContent,
      required bool hasWordTiming,
      required List<String> credits,
      required int validLineCount,
    })
    create,
  ) {
    const minLines = LyricCleaner.minValidLyricLines;
    final valid = _validLines >= minLines && (!_hasPlaceholder || _validLines > minLines);
    return create(
      lrcContent: valid ? _output.toString().trimRight() : '',
      hasWordTiming: valid && _hasWordTiming,
      credits: credits,
      validLineCount: valid ? _validLines : 0,
    );
  }
}
