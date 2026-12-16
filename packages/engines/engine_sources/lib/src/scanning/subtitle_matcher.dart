import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import 'source_folder_rules.dart';

/// 外挂字幕跨文件名集号匹配所需的轻量季集语义摘要。
class SubtitleEpisodeProbe {
  /// 创建季集语义摘要。
  const SubtitleEpisodeProbe({this.category = EpisodeCategory.main, this.season = 1, this.episode});

  /// 剧集分类（正片或特典）。
  final EpisodeCategory category;

  /// 所属季号（默认 1）。
  final int season;

  /// 解析出的主集号。
  final int? episode;
}

/// 可选精细文件名解析回调签名（供上层注入完整发布名解析器，保持引擎解耦）。
typedef SubtitleEpisodeProbeParser = SubtitleEpisodeProbe Function(String fileName, {String? relativePath});

/// 单个视频的外挂字幕匹配结果。
class MatchedSubtitleSet {
  /// 构造匹配结果。
  const MatchedSubtitleSet({required this.subtitlePaths, this.subtitleGroupHint});

  /// 按优先级排序的外挂字幕相对路径列表。
  final List<String> subtitlePaths;

  /// 从挂载字幕文件名提取的字幕组提示（如 `SweetSub`）。
  final String? subtitleGroupHint;
}

/// 预处理后的外挂字幕条目：语言后缀剥离只做一次，集号语义按需惰性解析一次。
class PreparedSubtitle {
  PreparedSubtitle._(this.path, this.logicalDir, this.lowerCleanStem, this._episodeParser);

  /// 标准化斜杠分隔相对路径。
  final String path;

  /// 所属逻辑目录（字幕子目录折叠到其父目录）。
  final String logicalDir;

  /// 剥离语言后缀后的小写主干。
  final String lowerCleanStem;

  final SubtitleEpisodeProbeParser _episodeParser;

  late final SubtitleEpisodeProbe _parsed = _episodeParser(p.posix.basename(path), relativePath: path);
}

/// 跨语言后缀剥离与同目录按集号跨文件名外挂字幕匹配器。
class SubtitleMatcher {
  const SubtitleMatcher._();

  /// 支持挂载的外挂字幕扩展名集合（统一引用契约层权威常量表）。
  static const Set<String> supportedExtensions = KonataMediaExtensions.subtitle;

  static final RegExp _trailingLangBracket = RegExp(
    r'[\s._\-]*[\[(【](?:chs|cht|sc|tc|gb|big5|jpn?|eng?|jpsc|jptc|zh[-_]?(?:cn|tw|hk|hans|hant)|chs&jpn|cht&jpn|sc&jp|tc&jp|bilingual|简日|繁日|简体|繁体|双语|雙語|default|forced)[\])】]\s*$',
    caseSensitive: false,
  );

  static final RegExp _trailingLangSuffix = RegExp(
    r'(?:[\s._\-]+(?:chs|cht|sc|tc|gb|big5|jpn?|jap|eng?|jpsc|jptc|chs&jpn|cht&jpn|sc&jp|tc&jp|zh[-_]?(?:cn|tw|hk|hans|hant)|default|forced))+\s*$',
    caseSensitive: false,
  );

  /// 内置轻量集号提取兜底（零外部引擎依赖）。
  static SubtitleEpisodeProbe parseEpisodeFallback(String fileName, {String? relativePath}) {
    final probe = SourcePathRules.parseLightweightEpisodeProbe(fileName, relativePath: relativePath);
    return SubtitleEpisodeProbe(category: probe.category, season: probe.season, episode: probe.episode);
  }

  /// 判断文件名是否属于受支持的外挂字幕格式。
  static bool isSubtitleFile(String fileName) {
    final ext = p.posix.extension(fileName).toLowerCase();
    return supportedExtensions.contains(ext);
  }

  /// 剥离字幕主干尾部的语言、字体或版本标记。
  static String stripLanguageSuffixes(String fileName) {
    var stem = p.posix.basenameWithoutExtension(fileName).trim();
    var changed = true;
    while (changed) {
      changed = false;
      final b = stem.replaceFirst(_trailingLangBracket, '').trim();
      if (b != stem && b.isNotEmpty) {
        stem = b;
        changed = true;
      }
      final s = stem.replaceFirst(_trailingLangSuffix, '').trim();
      if (s != stem && s.isNotEmpty) {
        stem = s;
        changed = true;
      }
    }
    return stem;
  }

  /// 预处理一批字幕路径（跳过非字幕扩展名），供同目录多个视频重复比对。
  static List<PreparedSubtitle> prepare(
    Iterable<String> subtitleRelativePaths, {
    SubtitleEpisodeProbeParser? episodeParser,
  }) {
    final parser = episodeParser ?? parseEpisodeFallback;
    final prepared = <PreparedSubtitle>[];
    for (final rawSub in subtitleRelativePaths) {
      final subPosix = _toPosix(rawSub);
      final subFileName = p.posix.basename(subPosix);
      if (!isSubtitleFile(subFileName)) continue;
      prepared.add(
        PreparedSubtitle._(
          subPosix,
          SourcePathRules.logicalParentDirOfSubtitleDir(_dirname(subPosix)),
          stripLanguageSuffixes(subFileName).toLowerCase(),
          parser,
        ),
      );
    }
    return prepared;
  }

  /// 针对单个视频相对路径在同目录（含字幕子目录）中匹配外挂字幕。
  static MatchedSubtitleSet matchForVideo({
    required String videoRelativePath,
    required List<String> allSubtitleRelativePaths,
    SubtitleEpisodeProbeParser? episodeParser,
  }) {
    return matchPrepared(
      videoRelativePath: videoRelativePath,
      subtitles: prepare(allSubtitleRelativePaths, episodeParser: episodeParser),
      episodeParser: episodeParser,
    );
  }

  /// 与 [matchForVideo] 规则一致，但使用 [prepare] 预处理过的字幕列表。
  static MatchedSubtitleSet matchPrepared({
    required String videoRelativePath,
    required List<PreparedSubtitle> subtitles,
    SubtitleEpisodeProbeParser? episodeParser,
  }) {
    final normalizedVideo = _toPosix(videoRelativePath);
    final videoDir = _dirname(normalizedVideo);
    final videoFileName = p.posix.basename(normalizedVideo);
    final lowerVideoStem = p.posix.basenameWithoutExtension(videoFileName).toLowerCase();
    final parser = episodeParser ?? parseEpisodeFallback;
    SubtitleEpisodeProbe? parsedVideo;

    final prefixMatches = <String>[];
    final episodeMatches = <String>[];

    for (final sub in subtitles) {
      if (sub.logicalDir != videoDir) continue;
      final lowerCleanSub = sub.lowerCleanStem;

      // 优先按剥离语言后缀后的同前缀或完全同主干匹配。
      if (_matchesStem(lowerCleanSub, lowerVideoStem)) {
        prefixMatches.add(sub.path);
        continue;
      }

      // 其次按同目录季号与集号跨文件名自动匹配。
      final video = parsedVideo ??= parser(videoFileName, relativePath: normalizedVideo);
      if (video.category != EpisodeCategory.main || video.episode == null) {
        continue;
      }
      final parsedSub = sub._parsed;
      if (parsedSub.category == EpisodeCategory.main &&
          parsedSub.episode == video.episode &&
          parsedSub.season == video.season) {
        episodeMatches.add(sub.path);
      }
    }

    return _merge(prefixMatches, episodeMatches);
  }

  /// 播放器按文件主干匹配外挂字幕时兼容音轨子目录，不跨文件名推断集号。
  static List<String> matchByFileName({required String videoRelativePath, required List<String> allSubtitlePaths}) {
    final videoPosix = _toPosix(videoRelativePath);
    final videoDir = SourcePathRules.parentDirOf(videoPosix);
    final videoStem = p.posix.basenameWithoutExtension(videoPosix).toLowerCase();
    final matched = <String>[];

    for (final rawSub in allSubtitlePaths) {
      final subPosix = _toPosix(rawSub);
      final subName = p.posix.basename(subPosix);
      if (!KonataMediaExtensions.isSubtitleFile(subName)) {
        continue;
      }
      var logicalDir = SourcePathRules.parentDirOf(subPosix);
      if (logicalDir.isNotEmpty && SourcePathRules.isSidecarSubdirName(p.posix.basename(logicalDir))) {
        logicalDir = SourcePathRules.parentDirOf(logicalDir);
      }
      if (logicalDir != videoDir) {
        continue;
      }
      final cleanSub = stripLanguageSuffixes(subName).toLowerCase();
      if (_matchesStem(cleanSub, videoStem)) {
        matched.add(subPosix);
      }
    }

    matched.sort((a, b) => _subtitlePriority(a).compareTo(_subtitlePriority(b)));
    return matched;
  }

  // 点、下划线、空格与左方括号是主干后允许出现的分隔符。
  static bool _isBoundary(int code) => code == 0x2e || code == 0x5f || code == 0x20 || code == 0x5b;

  static bool _matchesStem(String subtitle, String stem) =>
      subtitle.startsWith(stem) && (subtitle.length == stem.length || _isBoundary(subtitle.codeUnitAt(stem.length)));

  static MatchedSubtitleSet _merge(List<String> prefixMatches, Iterable<String> episodeMatches) {
    final merged = <String>[...prefixMatches];
    for (final epSub in episodeMatches) {
      if (!merged.contains(epSub)) merged.add(epSub);
    }

    // 按简中与双语权重排序，确保优选简体字幕排在前面。
    merged.sort((a, b) => _subtitlePriority(a).compareTo(_subtitlePriority(b)));

    String? groupHint;
    if (merged.isNotEmpty) {
      groupHint = _extractSubtitleGroup(p.posix.basename(merged.first));
    }

    return MatchedSubtitleSet(subtitlePaths: merged, subtitleGroupHint: groupHint);
  }

  static int _subtitlePriority(String path) {
    final lower = path.toLowerCase();
    if (lower.contains('chs') || lower.contains('jpsc') || lower.contains('[sc]') || lower.contains('.sc.')) {
      return 0;
    }
    if (lower.contains('cht') || lower.contains('jptc') || lower.contains('[tc]') || lower.contains('.tc.')) {
      return 1;
    }
    if (lower.endsWith('.ass') || lower.endsWith('.ssa')) return 2;
    return 3;
  }

  static final _groupPattern = RegExp(r'^\[([^\[\]]+)\]');

  static String? _extractSubtitleGroup(String subFileName) {
    final m = _groupPattern.firstMatch(subFileName.trim());
    if (m != null) {
      final token = m.group(1)!.trim();
      if (token.isNotEmpty && token.length <= 32) return token;
    }
    return null;
  }

  static String _dirname(String posixPath) {
    final dir = p.posix.dirname(posixPath);
    return dir == '.' ? '' : dir;
  }

  static String _toPosix(String path) => path.replaceAll('\\', '/');
}

/// 一次目录扫描内复用的字幕索引。保持输入次序，匹配结果与逐视频比对一致。
class SubtitleBatchMatcher {
  /// 仅收录指定逻辑目录及其字幕子目录的条目。
  SubtitleBatchMatcher(
    this.directory,
    Iterable<PreparedSubtitle> subtitles, {
    SubtitleEpisodeProbeParser? episodeParser,
  }) : _parser = episodeParser ?? SubtitleMatcher.parseEpisodeFallback,
       _subtitles = [
         for (final sub in subtitles)
           if (sub.logicalDir == directory) sub,
       ];

  /// 字幕子目录折叠后的相对目录。
  final String directory;
  final SubtitleEpisodeProbeParser _parser;
  final List<PreparedSubtitle> _subtitles;
  final _byEpisode = <(int, int), List<int>>{};
  late final _pending = List<int>.generate(_subtitles.length, (i) => i);
  // 只排序下标，避免为长文件名的每个分隔符复制一份前缀字符串。
  late final _byStem = List<int>.generate(_subtitles.length, (i) => i)
    ..sort((a, b) => _subtitles[a].lowerCleanStem.compareTo(_subtitles[b].lowerCleanStem));

  List<String> _prefixPaths(String stem) {
    var lo = 0;
    var hi = _byStem.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (_subtitles[_byStem[mid]].lowerCleanStem.compareTo(stem) < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final matches = <int>[];
    for (var i = lo; i < _byStem.length; i++) {
      final index = _byStem[i];
      final candidate = _subtitles[index].lowerCleanStem;
      if (!candidate.startsWith(stem)) break;
      if (SubtitleMatcher._matchesStem(candidate, stem)) matches.add(index);
    }
    if (matches.length > 1) matches.sort();
    return [for (final i in matches) _subtitles[i].path];
  }

  /// 按主干和季集号匹配。纯前缀命中的字幕不提前调用外部集号解析器。
  MatchedSubtitleSet match(String videoRelativePath) {
    final path = SubtitleMatcher._toPosix(videoRelativePath);
    if (SubtitleMatcher._dirname(path) != directory) {
      return const MatchedSubtitleSet(subtitlePaths: []);
    }
    final file = p.posix.basename(path);
    final stem = p.posix.basenameWithoutExtension(file).toLowerCase();
    final prefix = _prefixPaths(stem);
    if (prefix.length == _subtitles.length) {
      return SubtitleMatcher._merge(prefix, const []);
    }
    final video = _parser(file, relativePath: path);
    if (video.category != EpisodeCategory.main || video.episode == null) {
      return SubtitleMatcher._merge(prefix, const []);
    }

    // 首次需要跨文件名匹配时只解析未命中前缀的条目，后续视频至多补齐剩余条目。
    if (_pending.isNotEmpty) {
      _pending.removeWhere((i) {
        final sub = _subtitles[i];
        if (SubtitleMatcher._matchesStem(sub.lowerCleanStem, stem)) {
          return false;
        }
        final parsed = sub._parsed;
        if (parsed.category == EpisodeCategory.main && parsed.episode != null) {
          (_byEpisode[(parsed.season, parsed.episode!)] ??= []).add(i);
        }
        return true;
      });
    }
    final sameEpisode = _byEpisode[(video.season, video.episode!)];
    if (sameEpisode == null) return SubtitleMatcher._merge(prefix, const []);
    // 补录可能改变插入顺序，合并前恢复原枚举顺序，保留同优先级字幕的先后关系。
    if (sameEpisode.length > 1) sameEpisode.sort();
    return SubtitleMatcher._merge(prefix, sameEpisode.map((i) => _subtitles[i].path));
  }
}
