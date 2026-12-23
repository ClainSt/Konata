part of 'cue_and_lrc_parser.dart';

/// 纯 Dart LRC 同步歌词解析器（支持多时间戳复用与同时间戳多语种多行聚合）。
class LrcParser {
  LrcParser._();

  static final RegExp _timeTagRegex = RegExp(r'\[(?:(\d{1,2}):)?(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]');
  static final RegExp _kanaRegex = RegExp(r'[\u3040-\u309F\u30A0-\u30FF]');
  static final RegExp _cjkHanRegex = RegExp(r'[\u4E00-\u9FFF]');
  static final RegExp _metaTagRegex = RegExp(r'^\[([a-zA-Z]+):(.*)\]$');

  /// 判断单行文本是否更像日文/外文原文而非中文译文，防止双语翻译因毫秒偏移倒挂为主行。
  static bool _isLikelyOriginalOverChineseTranslation(String candidate, String existingPrimary) {
    final candTrim = candidate.trim();
    final primTrim = existingPrimary.trim();
    if (candTrim.isEmpty || primTrim.isEmpty) return false;
    if (candTrim.startsWith('bg:')) return false;
    final candHasKana = _kanaRegex.hasMatch(candTrim);
    final primHasKana = _kanaRegex.hasMatch(primTrim);
    // 含假名的日文原文始终优先于不含假名的中文译文。
    if (candHasKana && !primHasKana && _cjkHanRegex.hasMatch(primTrim)) {
      return true;
    }
    return false;
  }

  /// 从原始字节解析 LRC 文档。
  static LrcDocument parseBytes(Uint8List bytes, {LegacyCodePageDecoder? legacyDecoder}) {
    final text = PlaybackTextDecoder.decodeBytes(bytes, legacyDecoder: legacyDecoder);
    return parseText(text);
  }

  /// 从文本解析 LRC 文档：分离 `roma:` 独立注音与 `bg:` 和声，绑定逐字片段并预计算曲速。
  static LrcDocument parseText(String content) {
    final decoded = CueLyricAlignmentHelper.decodeHtmlEntities(content);
    var title = '';
    var artist = '';
    var album = '';
    var offsetMillis = 0;

    final rawEntries = <({double timeSeconds, String text, String rawBody, bool isRomaji, bool isHarmony})>[];

    for (final rawLine in decoded.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      final timeMatches = _timeTagRegex.allMatches(line).toList();
      if (timeMatches.isEmpty) {
        final meta = _metaTagRegex.firstMatch(line);
        if (meta != null) {
          final key = (meta.group(1) ?? '').trim().toLowerCase();
          final value = (meta.group(2) ?? '').trim();
          switch (key) {
            case 'ti':
              title = value;
            case 'ar':
              artist = value;
            case 'al':
              album = value;
            case 'offset':
              offsetMillis = int.tryParse(value) ?? offsetMillis;
          }
        }
        continue;
      }

      var rawBody = line.replaceAll(_timeTagRegex, '').trim();
      if (rawBody.isEmpty) continue;

      final isRomaji = rawBody.startsWith('roma:');
      final isHarmony = !isRomaji && rawBody.startsWith('bg:');
      if (isRomaji) {
        rawBody = rawBody.substring(5).trim();
      } else if (isHarmony) {
        rawBody = rawBody.substring(3).trim();
      }
      final lyricText = LyricVersionMatcher.stripInlineWordTags(rawBody).trim();
      if (lyricText.isEmpty) continue;

      for (final match in timeMatches) {
        final hours = int.tryParse(match.group(1) ?? '0') ?? 0;
        final mins = int.tryParse(match.group(2) ?? '0') ?? 0;
        final secs = int.tryParse(match.group(3) ?? '0') ?? 0;
        final fracRaw = match.group(4) ?? '0';
        final fracSeconds = switch (fracRaw.length) {
          1 => (int.tryParse(fracRaw) ?? 0) / 10.0,
          2 => (int.tryParse(fracRaw) ?? 0) / 100.0,
          _ => (int.tryParse(fracRaw.padRight(3, '0').substring(0, 3)) ?? 0) / 1000.0,
        };
        final baseTime = hours * 3600.0 + mins * 60.0 + secs + fracSeconds;
        rawEntries.add((
          timeSeconds: baseTime,
          text: lyricText,
          rawBody: rawBody,
          isRomaji: isRomaji,
          isHarmony: isHarmony,
        ));
      }
    }

    if (rawEntries.isEmpty) {
      return LrcDocument(title: title, artist: artist, album: album, offsetMillis: offsetMillis, lines: const []);
    }

    final offsetSeconds = offsetMillis / 1000.0;
    final romajiEntries = <CueTimedLyricEntry>[];
    final harmonyEntries = <({double timeSeconds, List<TimedLyricSpan> spans})>[];
    final bodyEntries = <CueTimedLyricEntry>[];
    for (final e in rawEntries) {
      final t = (e.timeSeconds - offsetSeconds) < 0 ? 0.0 : (e.timeSeconds - offsetSeconds);
      if (e.isRomaji) {
        romajiEntries.add(CueTimedLyricEntry(timeSeconds: t, text: e.text));
      } else if (e.isHarmony) {
        final spans = LyricVersionMatcher.parseInlineWordSpans(
          e.rawBody,
          lineStart: t,
          isHarmony: true,
          offsetSeconds: offsetSeconds,
        );
        harmonyEntries.add((timeSeconds: t, spans: spans));
      } else {
        bodyEntries.add(CueTimedLyricEntry(timeSeconds: t, text: e.text, rawBody: e.rawBody));
      }
    }

    if (bodyEntries.isEmpty && harmonyEntries.isEmpty) {
      return LrcDocument(title: title, artist: artist, album: album, offsetMillis: offsetMillis, lines: const []);
    }

    // 检测是否属于“前半段全文原文 + 后半段全文译文”的分块拼接形态（存在明显单次时间回卷）。
    final splitIndex = _detectTwoBlockTrackSplit(bodyEntries);
    final List<LrcCueLine> grouped;
    if (splitIndex != null) {
      final firstTrack = _collapseExactSlot(bodyEntries.sublist(0, splitIndex));
      final secondTrack = _collapseExactSlot(bodyEntries.sublist(splitIndex));
      final aligned = CueLyricAlignmentHelper.alignTrackWithDp(firstTrack, secondTrack);
      grouped = <LrcCueLine>[];
      for (var i = 0; i < firstTrack.length; i++) {
        final primary = firstTrack[i];
        final primaryWords = _extractLeadWords(primary, offsetSeconds: offsetSeconds);
        final paired = aligned[i]?.trim();
        final sameAsPrimary =
            paired == null || paired.isEmpty || _normalizeDupKey(paired) == _normalizeDupKey(primary.text);
        if (sameAsPrimary) {
          grouped.add(LrcCueLine(startSeconds: primary.timeSeconds, primaryText: primary.text, words: primaryWords));
        } else if (primaryWords.isEmpty && _isLikelyOriginalOverChineseTranslation(paired, primary.text)) {
          grouped.add(
            LrcCueLine(startSeconds: primary.timeSeconds, primaryText: paired, secondaryLines: [primary.text]),
          );
        } else {
          grouped.add(
            LrcCueLine(
              startSeconds: primary.timeSeconds,
              primaryText: primary.text,
              secondaryLines: [paired],
              words: primaryWords,
            ),
          );
        }
      }
    } else {
      grouped = _groupInterleavedLines(bodyEntries, offsetSeconds: offsetSeconds);
    }

    if (harmonyEntries.isNotEmpty) {
      _attachHarmony(grouped, harmonyEntries);
    }

    // 通过 DP 将独立 `roma:` 罗马音行对齐挂载到对应行的 `romajiText` 字段。
    if (romajiEntries.isNotEmpty && grouped.isNotEmpty) {
      romajiEntries.sort((a, b) => a.timeSeconds.compareTo(b.timeSeconds));
      final mainAnchors = [
        for (final g in grouped) CueTimedLyricEntry(timeSeconds: g.startSeconds, text: g.primaryText),
      ];
      final romaAligned = CueLyricAlignmentHelper.alignTrackWithDp(mainAnchors, romajiEntries);
      for (final kv in romaAligned.entries) {
        final line = grouped[kv.key];
        final roma = kv.value.trim();
        if (roma.isNotEmpty && _normalizeDupKey(roma) != _normalizeDupKey(line.primaryText)) {
          grouped[kv.key] = line.copyWith(romajiText: roma);
        }
      }
    }

    final finalized = <LrcCueLine>[];
    for (var i = 0; i < grouped.length; i++) {
      final nextStart = i + 1 < grouped.length ? grouped[i + 1].startSeconds : null;
      finalized.add(grouped[i].copyWith(endSeconds: nextStart));
    }

    final isJapaneseSong = MoraPaceEstimator.detectJapaneseSong(finalized.map((l) => l.primaryText));
    final secondsPerMora = MoraPaceEstimator.estimateSongSecondsPerMora([
      for (final l in finalized) (startSeconds: l.startSeconds, primaryText: l.primaryText, romajiText: l.romajiText),
    ], isJapaneseSong: isJapaneseSong);
    final estimatedSecondsPerChar = LrcDocument.computeEstimatedSecondsPerChar(finalized);

    return LrcDocument(
      title: title,
      artist: artist,
      album: album,
      offsetMillis: offsetMillis,
      lines: finalized,
      estimatedSecondsPerChar: estimatedSecondsPerChar,
      secondsPerMora: secondsPerMora,
      isJapaneseSong: isJapaneseSong,
    );
  }

  // 两组时间均单调递增，最近主唱行只会向后移动。距离相同时仍取后一个下标。
  static void _attachHarmony(
    List<LrcCueLine> grouped,
    List<({double timeSeconds, List<TimedLyricSpan> spans})> harmonies,
  ) {
    harmonies.sort((a, b) => a.timeSeconds.compareTo(b.timeSeconds));
    final leadCount = grouped.length;
    var nearest = 0;
    var pendingIndex = -1;
    final pending = <TimedLyricSpan>[];

    // 连续和声可能落在同一行，换行时再一次性生成只读片段列表。
    void flush() {
      if (pendingIndex < 0) return;
      grouped[pendingIndex] = grouped[pendingIndex].copyWith(harmonyWords: List<TimedLyricSpan>.unmodifiable(pending));
      pending.clear();
    }

    for (final h in harmonies) {
      var target = -1;
      var distance = CueLyricAlignmentHelper.tightMatchToleranceSeconds;
      if (leadCount > 0) {
        var delta = (grouped[nearest].startSeconds - h.timeSeconds).abs();
        while (nearest + 1 < leadCount) {
          final next = (grouped[nearest + 1].startSeconds - h.timeSeconds).abs();
          if (next > delta) break;
          nearest++;
          delta = next;
        }
        if (delta <= distance) {
          distance = delta;
          target = nearest;
        }
      }
      // 独立成行的和声全在主唱段之后，只有最后一条可能最近，等距时它优先。
      if (grouped.length > leadCount && h.timeSeconds - grouped.last.startSeconds <= distance) {
        target = grouped.length - 1;
      }
      if (target < 0) {
        target = grouped.length;
        grouped.add(LrcCueLine(startSeconds: h.timeSeconds, primaryText: h.spans.map((s) => s.text).join().trim()));
      }
      if (target != pendingIndex) {
        flush();
        pendingIndex = target;
      }
      pending.addAll(h.spans);
    }
    flush();
    grouped.sort((a, b) => a.startSeconds.compareTo(b.startSeconds));
  }

  static List<TimedLyricSpan> _extractLeadWords(CueTimedLyricEntry entry, {required double offsetSeconds}) {
    if (!LyricVersionMatcher.hasInlineWordTags(entry.rawBody)) {
      return const <TimedLyricSpan>[];
    }
    return List<TimedLyricSpan>.unmodifiable(
      LyricVersionMatcher.parseInlineWordSpans(
        entry.rawBody,
        lineStart: entry.timeSeconds,
        isHarmony: false,
        offsetSeconds: offsetSeconds,
      ),
    );
  }

  static String _normalizeDupKey(String text) => text.trim().replaceAll(RegExp(r'\s+'), ' ');

  /// 探测文本是否由两个完整的单调时间轴轨道前后拼接而成（如原文整段 + 译文整段）。
  static int? _detectTwoBlockTrackSplit(List<CueTimedLyricEntry> entries) {
    if (entries.length < 6) return null;
    int? dropIndex;
    for (var i = 1; i < entries.length; i++) {
      if (entries[i].timeSeconds + 5.0 < entries[i - 1].timeSeconds) {
        if (dropIndex != null) return null;
        dropIndex = i;
      }
    }
    if (dropIndex == null) return null;
    final leftCount = dropIndex;
    final rightCount = entries.length - dropIndex;
    if (leftCount < 3 || rightCount < 3) return null;
    // 确保第二段内部基本单调递增，避免把多时间戳复用的标准 LRC 误判为双轨。
    var rightDrops = 0;
    for (var i = dropIndex + 1; i < entries.length; i++) {
      if (entries[i].timeSeconds + 0.5 < entries[i - 1].timeSeconds) {
        rightDrops++;
      }
    }
    if (rightDrops > rightCount * 0.1) return null;
    return dropIndex;
  }

  static List<CueTimedLyricEntry> _collapseExactSlot(List<CueTimedLyricEntry> track) {
    final sorted = [...track]..sort((a, b) => a.timeSeconds.compareTo(b.timeSeconds));
    final out = <CueTimedLyricEntry>[];
    for (final entry in sorted) {
      if (out.isNotEmpty &&
          (entry.timeSeconds - out.last.timeSeconds).abs() <= 0.05 &&
          _normalizeDupKey(entry.text) == _normalizeDupKey(out.last.text)) {
        continue;
      }
      out.add(entry);
    }
    return out;
  }

  /// 归并交错排列的双语行：同时间戳（<=50ms）直接聚合；<=150ms 且属于不同语种（原文+译文）时同步聚合，保留逐字片段。
  static List<LrcCueLine> _groupInterleavedLines(List<CueTimedLyricEntry> rawBody, {required double offsetSeconds}) {
    final adjusted = [...rawBody]..sort((a, b) => a.timeSeconds.compareTo(b.timeSeconds));

    const exactTolerance = 0.05;
    const crossLangTolerance = CueLyricAlignmentHelper.tightMatchToleranceSeconds;
    final grouped = <LrcCueLine>[];

    for (final entry in adjusted) {
      final entryWords = _extractLeadWords(entry, offsetSeconds: offsetSeconds);
      if (grouped.isNotEmpty) {
        final prev = grouped.last;
        final dt = (entry.timeSeconds - prev.startSeconds).abs();
        final shouldMerge =
            dt <= exactTolerance || (dt <= crossLangTolerance && _isCrossLanguagePair(entry.text, prev.primaryText));
        if (shouldMerge) {
          final entryKey = _normalizeDupKey(entry.text);
          final prevPrimaryKey = _normalizeDupKey(prev.primaryText);
          final alreadyInSecondary = prev.secondaryLines.any((s) => _normalizeDupKey(s) == entryKey);
          if (entryKey == prevPrimaryKey) {
            if (prev.words.isEmpty && entryWords.isNotEmpty) {
              grouped[grouped.length - 1] = prev.copyWith(words: entryWords);
            }
          } else if (!alreadyInSecondary) {
            final upgradeAsLead =
                (entryWords.isNotEmpty && prev.words.isEmpty) ||
                (prev.words.isEmpty && _isLikelyOriginalOverChineseTranslation(entry.text, prev.primaryText));
            if (upgradeAsLead) {
              grouped[grouped.length - 1] = prev.copyWith(
                primaryText: entry.text,
                secondaryLines: [prev.primaryText, ...prev.secondaryLines],
                words: entryWords.isNotEmpty ? entryWords : prev.words,
              );
            } else {
              grouped[grouped.length - 1] = prev.copyWith(secondaryLines: [...prev.secondaryLines, entry.text]);
            }
          }
          continue;
        }
      }
      grouped.add(LrcCueLine(startSeconds: entry.timeSeconds, primaryText: entry.text, words: entryWords));
    }
    return grouped;
  }

  static bool _isCrossLanguagePair(String a, String b) {
    final aKana = _kanaRegex.hasMatch(a);
    final bKana = _kanaRegex.hasMatch(b);
    final aHan = _cjkHanRegex.hasMatch(a);
    final bHan = _cjkHanRegex.hasMatch(b);
    if (aKana != bKana && (aHan || bHan)) return true;
    final aLatin = RegExp(r'[A-Za-z]{3,}').hasMatch(a);
    final bLatin = RegExp(r'[A-Za-z]{3,}').hasMatch(b);
    if ((aLatin && !aHan && bHan && !bKana) || (bLatin && !bHan && aHan && !aKana)) {
      return true;
    }
    return false;
  }
}
