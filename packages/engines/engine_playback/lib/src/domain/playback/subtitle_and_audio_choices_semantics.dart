part of 'subtitle_and_audio_choices.dart';

/// 字幕与音轨统一语义解析视图模型。
class TrackSemanticInfo {
  const TrackSemanticInfo({
    required this.primaryTitle,
    required this.sourceFormatBadge,
    required this.rawTooltip,
    this.languageLabel = '',
    this.groupName = '',
  });

  /// 提炼后的主标题（`<语言> · <标记/组名>`）。
  final String primaryTitle;

  /// 来源与封装编码角标（如 `外挂 ASS` / `内封 FLAC`）。
  final String sourceFormatBadge;

  /// 完整原始文件名或原生轨道元数据（供 Tooltip 悬停查看）。
  final String rawTooltip;

  /// 识别出的规范中文语言名（如 `简日双语` / `简体中文` / `日语`）。
  final String languageLabel;

  /// 识别出的字幕组或制作组名。
  final String groupName;
}

class _TrackSemanticExtractor {
  _TrackSemanticExtractor._();

  static final RegExp _legacyStagePrefixRe = RegExp(r'^\d+_');
  static final RegExp _bracketGroupRe = RegExp(r'\[([^\[\]]+)\]');
  static final RegExp _crc32Re = RegExp(r'^[0-9a-fA-F]{8}$');
  static final RegExp _epNumRe = RegExp(
    r'^(?:ep?|v|sp|ova|oad|ncop|nced|pv|menu|mv)?\d{1,3}(?:v\d+)?$',
    caseSensitive: false,
  );
  static final RegExp _techNoiseTokenRe = RegExp(
    r'^(?:2160p|1080p|720p|480p|540p|4k|8k|1920x1080|3840x2160|1280x720|'
    r'x264|x265|h\.?264|h\.?265|hevc|avc|av1|vc1|vp9|'
    r'ma10p|hi10p|10bit|8bit|yuv420p10|yuv420p|'
    r'flac|aac|ac3|eac3|dts|dtshd|truehd|opus|vorbis|mp3|alac|wav|pcm|'
    r'bdrip|bd|webrip|webdl|web-dl|remux|hdr|hdr10|dv|dovi|sdr|2ch|5\.1|7\.1)$',
    caseSensitive: false,
  );

  static TrackSemanticInfo describeSubtitle({
    required String title,
    required String language,
    required String codec,
    required String? externalPath,
    required bool isExternal,
    required bool isDefault,
    required bool isForced,
  }) {
    final rawName = _extractFileName(externalPath);
    final rawCleanName = rawName.isNotEmpty ? rawName.replaceFirst(_legacyStagePrefixRe, '') : title.trim();
    final combinedForDetect = [title.trim(), rawCleanName].where((s) => s.isNotEmpty).join(' ');

    final langLabel = _detectLanguage(explicitLang: language, text: combinedForDetect);
    final qualifier = _detectSubtitleQualifier(combinedForDetect, isForced: isForced);
    final group = _extractMeaningfulGroup(rawCleanName.isNotEmpty ? rawCleanName : title);
    final cleanDesc = group.isEmpty && !_looksLikeExternalReleaseFileName(title)
        ? _extractCleanEmbeddedTitle(title)
        : '';

    final parts = <String>[
      if (langLabel.isNotEmpty) langLabel,
      if (qualifier.isNotEmpty) qualifier,
      if (group.isNotEmpty) group else if (cleanDesc.isNotEmpty) cleanDesc,
    ];

    final fallback = rawCleanName.isNotEmpty
        ? SubtitleAndAudioChoices.stemOf(rawCleanName)
        : (isExternal ? '外挂字幕' : '内置字幕');
    final primary = parts.isNotEmpty ? parts.join(' · ') : fallback;
    final badge = _formatBadge(isExternal: isExternal, codec: codec, externalPath: externalPath);
    final tooltip = rawCleanName.isNotEmpty ? rawCleanName : (title.trim().isNotEmpty ? title.trim() : primary);

    return TrackSemanticInfo(
      primaryTitle: primary,
      sourceFormatBadge: badge,
      rawTooltip: tooltip,
      languageLabel: langLabel,
      groupName: group,
    );
  }

  static TrackSemanticInfo describeAudio({
    required String title,
    required String language,
    required String codec,
    required int? channelCount,
    required String? externalPath,
    required bool isExternal,
  }) {
    final rawName = _extractFileName(externalPath);
    final rawCleanName = rawName.isNotEmpty ? rawName.replaceFirst(_legacyStagePrefixRe, '') : title.trim();
    final combinedForDetect = [title.trim(), rawCleanName].where((s) => s.isNotEmpty).join(' ');

    final langLabel = _detectLanguage(explicitLang: language, text: combinedForDetect);
    final isCommentary = _hasToken(combinedForDetect, const ['commentary', 'comment', 'comm', '评论', '副音轨']);
    final group = _extractMeaningfulGroup(rawCleanName);
    final cleanDesc = (!isCommentary && group.isEmpty) ? _extractCleanEmbeddedTitle(title) : '';

    final parts = <String>[
      if (langLabel.isNotEmpty) langLabel else (isExternal ? '外挂音轨' : '主音轨'),
      if (isCommentary) '评论',
      if (group.isNotEmpty) group else if (cleanDesc.isNotEmpty && cleanDesc != '主音轨') cleanDesc,
      if (channelCount != null && channelCount > 0) '${channelCount}ch',
    ];

    final badge = _formatBadge(isExternal: isExternal, codec: codec, externalPath: externalPath);
    final tooltip = rawCleanName.isNotEmpty
        ? rawCleanName
        : (title.trim().isNotEmpty ? title.trim() : parts.join(' · '));

    return TrackSemanticInfo(
      primaryTitle: parts.join(' · '),
      sourceFormatBadge: badge,
      rawTooltip: tooltip,
      languageLabel: langLabel,
      groupName: group,
    );
  }

  static String _extractFileName(String? rawPath) {
    if (rawPath == null) return '';
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty || trimmed.startsWith('memory://')) return '';
    final withoutQuery = trimmed.split('?').first;
    final lastSeg = withoutQuery.replaceAll('\\', '/').split('/').last;
    try {
      return Uri.decodeComponent(lastSeg);
    } catch (_) {
      return lastSeg;
    }
  }

  static String _formatBadge({required bool isExternal, required String codec, String? externalPath}) {
    final prefix = isExternal ? '外挂' : '内封';
    var rawCodec = codec.trim().toLowerCase();
    if (rawCodec.isEmpty && externalPath != null) {
      final ext = SubtitleAndAudioChoices.extensionOf(externalPath);
      if (ext.isNotEmpty) rawCodec = ext.substring(1);
    }
    final normalizedCodec = switch (rawCodec) {
      'subrip' || 'srt' => 'SRT',
      'ass' => 'ASS',
      'ssa' => 'SSA',
      'webvtt' || 'vtt' => 'VTT',
      'hdmv_pgs_subtitle' || 'pgs' || 'sup' => 'PGS',
      'dvd_subtitle' || 'vobsub' || 'idx' => 'VOBSUB',
      'dvb_subtitle' => 'DVB',
      'flac' => 'FLAC',
      'aac' => 'AAC',
      'opus' => 'OPUS',
      'ac3' => 'AC3',
      'eac3' => 'EAC3',
      'dts' => 'DTS',
      'truehd' => 'TrueHD',
      'alac' => 'ALAC',
      'mp3' => 'MP3',
      'mka' => 'MKA',
      _ when rawCodec.startsWith('pcm') => 'PCM',
      _ => rawCodec.toUpperCase(),
    };
    return normalizedCodec.isNotEmpty ? '$prefix $normalizedCodec' : prefix;
  }

  static String _detectLanguage({required String explicitLang, required String text}) {
    final lowerText = text.toLowerCase();
    final lowerExplicit = explicitLang.trim().toLowerCase();

    // 1. 优先判定简日/繁日双语复合标记
    if (_matchesAnyPattern(lowerText, _bilingualScPatterns) ||
        (_hasAnyLanguageCode(lowerText, const ['sc', 'chs', 'zh-hans', 'gb', 'simp']) &&
            _hasAnyLanguageCode(lowerText, const ['jp', 'jpn', 'ja', 'jap']))) {
      return '简日双语';
    }
    if (_matchesAnyPattern(lowerText, _bilingualTcPatterns) ||
        (_hasAnyLanguageCode(lowerText, const ['tc', 'cht', 'zh-hant', 'big5', 'trad']) &&
            _hasAnyLanguageCode(lowerText, const ['jp', 'jpn', 'ja', 'jap']))) {
      return '繁日双语';
    }

    // 2. 简体中文 / 繁体中文（先看文件名和标题语义，再回退显式 lang 代码）
    if (_hasAnyLanguageCode(lowerText, const [
      'sc',
      'chs',
      'zh-cn',
      'zh_cn',
      'zh-hans',
      'zh_hans',
      'zhs',
      'gb',
      'simp',
      '简体',
      '简中',
      '简体中文',
    ])) {
      return '简体中文';
    }
    if (_hasAnyLanguageCode(lowerText, const [
      'tc',
      'cht',
      'zh-tw',
      'zh_tw',
      'zh-hk',
      'zh_hk',
      'zh-hant',
      'zh_hant',
      'zht',
      'big5',
      'trad',
      '繁体',
      '繁體',
      '繁中',
      '繁体中文',
      '繁體中文',
    ])) {
      return '繁体中文';
    }

    // 3. 根据 track.lang 显式语言字段判别
    switch (lowerExplicit) {
      case 'chs':
      case 'sc':
      case 'zh-cn':
      case 'zh_cn':
      case 'zh-hans':
      case 'zhs':
        return '简体中文';
      case 'cht':
      case 'tc':
      case 'zh-tw':
      case 'zh-hk':
      case 'zh-hant':
      case 'zht':
        return '繁体中文';
      case 'chi':
      case 'zh':
      case 'zho':
        if (lowerText.contains('繁') || lowerText.contains('雙')) {
          return '繁体中文';
        }
        return '简体中文';
      case 'jp':
      case 'jpn':
      case 'ja':
      case 'jap':
        return '日语';
      case 'en':
      case 'eng':
        return '英语';
      case 'ko':
      case 'kor':
        return '韩语';
    }

    // 4. 从标题/文件名尾缀提取单语种标记
    if (_hasAnyLanguageCode(lowerText, const ['jp', 'jpn', 'ja', 'jap', 'japanese', '日语', '日語', '日文'])) {
      return '日语';
    }
    if (_hasAnyLanguageCode(lowerText, const ['en', 'eng', 'english', '英语', '英文'])) {
      return '英语';
    }
    if (_hasAnyLanguageCode(lowerText, const ['ko', 'kor', 'korean', '韩语'])) {
      return '韩语';
    }
    return '';
  }

  static final List<RegExp> _bilingualScPatterns = List<RegExp>.unmodifiable([
    RegExp(
      r'(?:^|[._\-\s\[\]()/])(jpsc|scjp|chs[&+_\-]?jpn?|jpn?[&+_\-]?chs|sc[&+_\-]?jpn?|jpn?[&+_\-]?sc|zh-hans-jp)(?=$|[._\-\s\[\]()/])',
    ),
    RegExp(r'简日双语|簡日雙語|简日'),
  ]);

  static final List<RegExp> _bilingualTcPatterns = List<RegExp>.unmodifiable([
    RegExp(
      r'(?:^|[._\-\s\[\]()/])(jptc|tcjp|cht[&+_\-]?jpn?|jpn?[&+_\-]?cht|tc[&+_\-]?jpn?|jpn?[&+_\-]?tc|zh-hant-jp)(?=$|[._\-\s\[\]()/])',
    ),
    RegExp(r'繁日双语|繁日雙語|繁日'),
  ]);

  static bool _matchesAnyPattern(String text, List<RegExp> patterns) {
    for (final p in patterns) {
      if (p.hasMatch(text)) return true;
    }
    return false;
  }

  static bool _hasAnyLanguageCode(String lowerText, List<String> codes) {
    for (final code in codes) {
      final escaped = RegExp.escape(code);
      final re = RegExp('(?:^|[._\\-\\s\\[\\]()/&,+])$escaped(?=\$|[._\\-\\s\\[\\]()/&,+.])');
      if (re.hasMatch(lowerText)) return true;
      if (code.codeUnitAt(0) > 127 && lowerText.contains(code)) return true;
    }
    return false;
  }

  static bool _hasToken(String text, List<String> tokens) => _hasAnyLanguageCode(text.toLowerCase(), tokens);

  static String _detectSubtitleQualifier(String text, {required bool isForced}) {
    final lower = text.toLowerCase();
    if (_hasToken(lower, const ['comment', 'comm', 'commentary', '评论'])) {
      return '评论';
    }
    if (RegExp(r'signs?\s*[&+_/]\s*songs?').hasMatch(lower) ||
        lower.contains('屏幕字/歌词') ||
        (lower.contains('sign') && lower.contains('song'))) {
      return '屏幕字/歌词';
    }
    if (_hasToken(lower, const ['sign', 'signs', '屏幕字'])) {
      return '屏幕字';
    }
    if (_hasToken(lower, const ['song', 'songs', 'lyrics', '歌词'])) {
      return '歌词';
    }
    if (isForced || _hasToken(lower, const ['forced', '强制'])) {
      return '强制';
    }
    return '';
  }

  static String _extractMeaningfulGroup(String rawText) {
    if (rawText.trim().isEmpty) return '';
    for (final match in _bracketGroupRe.allMatches(rawText)) {
      final candidate = (match.group(1) ?? '').trim();
      if (candidate.isEmpty) continue;
      if (_isNoiseBracketContent(candidate)) continue;
      return candidate;
    }
    return '';
  }

  static bool _isNoiseBracketContent(String raw) {
    final trimmed = raw.trim();
    if (_crc32Re.hasMatch(trimmed) || _epNumRe.hasMatch(trimmed)) {
      return true;
    }
    final subTokens = trimmed.split(RegExp(r'[._\-\s&+/]+')).map((t) => t.trim()).where((t) => t.isNotEmpty).toList();
    if (subTokens.isEmpty) return true;

    for (final tok in subTokens) {
      final low = tok.toLowerCase();
      if (_epNumRe.hasMatch(low) || _techNoiseTokenRe.hasMatch(low) || _isPureLanguageOrQualifierToken(low)) {
        continue;
      }
      return false;
    }
    return true;
  }

  static bool _isPureLanguageOrQualifierToken(String low) {
    const tokens = {
      'jpsc',
      'scjp',
      'jptc',
      'tcjp',
      'sc',
      'chs',
      'tc',
      'cht',
      'jp',
      'jpn',
      'ja',
      'jap',
      'en',
      'eng',
      'gb',
      'big5',
      'simp',
      'trad',
      'zh',
      'chi',
      'zho',
      'sub',
      'subs',
      'ass',
      'srt',
      'sign',
      'signs',
      'song',
      'songs',
      'comm',
      'comment',
      'commentary',
      'forced',
    };
    return tokens.contains(low);
  }

  static final RegExp _releaseFileExtRe = RegExp(r'\.(?:ass|ssa|srt|vtt|sup|idx|sub|mkv|mp4)$', caseSensitive: false);
  static final RegExp _releaseTechNoiseRe = RegExp(
    r'\b(?:2160p|1080p|720p|480p|x265|x264|hevc|avc|ma10p|hi10p|flac|bdrip|webrip|web-dl|remux)\b',
    caseSensitive: false,
  );

  static bool _looksLikeExternalReleaseFileName(String rawTitle) {
    final t = rawTitle.trim();
    if (t.isEmpty) return false;
    return _releaseFileExtRe.hasMatch(t) || _releaseTechNoiseRe.hasMatch(t);
  }

  static String _extractCleanEmbeddedTitle(String rawTitle) {
    var cleaned = rawTitle.trim();
    if (cleaned.isEmpty) return '';
    cleaned = cleaned
        .replaceAll(
          RegExp(
            r'\b(?:jpsc|scjp|jptc|tcjp|chs|cht|zh-cn|zh-tw|zh-hans|zh-hant|'
            r'zh-hans-jp|zh-hant-jp|jpn|jap|eng|sc|tc|jp|ja|en|gb|big5|simp|trad|'
            r'signs?\s*[&+_/]\s*songs?|signs?|songs?|commentary|comment|comm|forced)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'简体中文|繁体中文|繁體中文|简日双语|繁日双语|繁日雙語|简中|繁中|简体|繁体|繁體|日语|日語|英语|屏幕字|歌词|评论'), ' ')
        .replaceAll(RegExp(r'[\[\]()·\-_&+/:]+'), ' ')
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
    return cleaned;
  }
}
