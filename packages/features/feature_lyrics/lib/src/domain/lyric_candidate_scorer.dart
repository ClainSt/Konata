import 'package:engine_playback/engine_playback.dart';

import 'lyric_candidate.dart';
import 'lyric_cleaner.dart';
import 'lyric_search_query.dart';

/// 歌词候选自动采用与低置信度阈值。
abstract final class LyricMatchThresholds {
  /// 达到该分数的带时间轴候选可立即上屏。
  static const double autoAccept = 0.85;

  /// 低于该分数的候选一律不自动显示。
  static const double lowConfidence = 0.60;

  /// 时长差超过该秒数直接淘汰（防止截短版与完整版错配）。
  static const double hardDurationRejectSeconds = 25.0;

  /// 时间轴校验允许的最大逆序行比例。
  static const double maxOutOfOrderRatio = 0.10;

  /// 时间轴校验异常（逆序过多 / 首尾时间严重越界）置信度惩罚。
  static const double timingAnomalyPenalty = 0.20;
}

/// 自动采用需要曲目身份证据；完整度与译文等能力仅用于同身份候选排序。
enum LyricIdentityEvidence {
  /// 已知冲突，或没有足够线索建立独立佐证。
  manualOnly,

  /// 原名和近似时长相符，但还需独立来源同步正文互证。
  needsCorroboration,

  /// 曲名或可靠别名与已知歌手或专辑吻合。
  confirmed,
}

/// 跨来源统一歌词候选打分器（曲名 / 歌手 / 时长 / 专辑加权 + 清洗占位否决 + 时间轴校验 + 能力与交叉验证加分）。
abstract final class LyricCandidateScorer {
  static const Set<TrackVersionTag> _criticalTags = {
    TrackVersionTag.tvSize,
    TrackVersionTag.shortVer,
    TrackVersionTag.live,
    TrackVersionTag.acoustic,
    TrackVersionTag.remix,
  };

  /// 判定候选能否自动匹配，不把缺失字段、来源偏好或歌词附加能力当作身份证据。
  static LyricIdentityEvidence identityEvidence(
    LyricSearchQuery query,
    LyricCandidate candidate,
  ) {
    if (_hasVersionConflict(query.title, candidate.title) ||
        candidate.isInstrumental !=
            LyricVersionMatcher.isInstrumentalTrack(
              title: query.title,
              fileName: query.fileName,
            )) {
      return LyricIdentityEvidence.manualOnly;
    }
    final title = _titleMatch(query, candidate.title);
    if (title < 0.80) return LyricIdentityEvidence.manualOnly;
    final hasArtists =
        query.artist.trim().isNotEmpty && candidate.artist.trim().isNotEmpty;
    if (hasArtists) {
      return LyricTextSimilarity.artistSimilarity(
                query.artist,
                candidate.artist,
              ) >=
              0.80
          ? LyricIdentityEvidence.confirmed
          : LyricIdentityEvidence.manualOnly;
    }
    final hasAlbums =
        query.album.trim().isNotEmpty && candidate.album.trim().isNotEmpty;
    if (hasAlbums) {
      return LyricTextSimilarity.titleSimilarity(
                query.album,
                candidate.album,
              ) >=
              0.85
          ? LyricIdentityEvidence.confirmed
          : LyricIdentityEvidence.manualOnly;
    }
    final local = query.durationSeconds, remote = candidate.durationSeconds;
    if (title == 1 &&
        local != null &&
        local > 0 &&
        remote != null &&
        remote > 0 &&
        (local - remote).abs() <= 2.5) {
      return LyricIdentityEvidence.needsCorroboration;
    }
    return LyricIdentityEvidence.manualOnly;
  }

  static double _titleMatch(LyricSearchQuery query, String title) {
    var best = LyricTextSimilarity.titleSimilarity(query.title, title);
    if (best == 1) return best;
    for (final alias in query.titleAliases) {
      final match = LyricTextSimilarity.titleSimilarity(alias, title);
      if (match > best) best = match;
      if (best == 1) break;
    }
    return best;
  }

  /// 对单个候选打分（元数据 `0.0 ~ 1.0` 加能力与交叉验证加分）；时长严重失配返回 `null`（淘汰），占位或残缺歌词返回 `0.0`。
  ///
  /// 调用方已提前完成清洗时可通过 [precleaned] 复用结果，避免高频竞速重复正则扫描。
  static double? score(
    LyricSearchQuery query,
    LyricCandidate candidate, {
    bool crossSourceAgree = false,
    CleanedLyricResult? precleaned,
  }) {
    final meta = scoreMetadata(
      query,
      title: candidate.title,
      artist: candidate.artist,
      album: candidate.album,
      durationSeconds: candidate.durationSeconds,
      isCandidateInstrumental: candidate.isInstrumental,
    );
    if (meta == null) return null;

    if (!candidate.isSynced) {
      // 纯文本无时间戳候选：必须通过内容有效性校验，且不加同步时间轴分。
      if (!LyricCleaner.isValidPlainLyrics(candidate.plainLyrics)) {
        return 0.0;
      }
      return meta < 0.0 ? 0.0 : meta;
    }

    if (candidate.lrcContent.trim().isEmpty) return 0.0;
    final cleaned = precleaned ?? LyricCleaner.clean(candidate.lrcContent);
    if (cleaned.isPlaceholder) return 0.0;

    // 候选被来源显式标记为纯音乐而当前曲目并非伴奏时，不叠加同步/能力加分，防止越过低置信度阈值误显示。
    final instrumentalConflict =
        candidate.isInstrumental &&
        !LyricVersionMatcher.isInstrumentalTrack(
          title: query.title,
          fileName: query.fileName,
        );
    var value = instrumentalConflict ? meta : (meta + 0.08);
    if (!instrumentalConflict) {
      if (candidate.hasTranslation) value += 0.05;
      if (candidate.hasWordTiming) value += 0.04;
      if (crossSourceAgree) value += 0.05;
    }

    // 时间轴完整性校验：逆序过多或首尾明显越界时降低置信度。
    if (_hasTimingAnomaly(
      cleaned,
      trackDurationSeconds: query.durationSeconds ?? candidate.durationSeconds,
    )) {
      value -= LyricMatchThresholds.timingAnomalyPenalty;
    }

    // 能力加分允许超过 1.0，保证元数据同为满分的候选之间仍按译文 / 逐字 / 交叉验证排序。
    return value < 0.0 ? 0.0 : value;
  }

  /// 仅依据元数据打分（用于搜索结果预筛，不含能力加分）；时长严重失配返回 `null`。
  static double? scoreMetadata(
    LyricSearchQuery query, {
    required String title,
    String artist = '',
    String album = '',
    double? durationSeconds,
    bool isCandidateInstrumental = false,
  }) {
    final durS = _durationScore(query.durationSeconds, durationSeconds);
    if (durS == null) return null;

    final titleS = _titleMatch(query, title);

    final artistS = LyricTextSimilarity.artistSimilarity(query.artist, artist);
    final albumS = query.album.trim().isEmpty || album.trim().isEmpty
        ? 0.5
        : LyricTextSimilarity.titleSimilarity(query.album, album);

    var value = 0.40 * titleS + 0.25 * artistS + 0.25 * durS + 0.10 * albumS;
    if (_hasVersionConflict(query.title, title)) {
      value -= 0.30;
    }
    if (titleS < 0.6) value -= 0.50;
    if (isCandidateInstrumental &&
        !LyricVersionMatcher.isInstrumentalTrack(
          title: query.title,
          fileName: query.fileName,
        )) {
      value -= 0.40;
    }
    return value.clamp(0.0, 1.0);
  }

  static bool _hasTimingAnomaly(
    CleanedLyricResult cleaned, {
    double? trackDurationSeconds,
  }) {
    if (cleaned.outOfOrderRatio > LyricMatchThresholds.maxOutOfOrderRatio) {
      return true;
    }
    final dur = trackDurationSeconds;
    if (dur == null || dur < 30.0) return false;
    final first = cleaned.firstLineSeconds;
    final last = cleaned.lastLineSeconds;
    if (last != null && last > dur + 3.0) return true;
    if (first != null && first > dur * 0.5) return true;
    return false;
  }

  static double? _durationScore(double? local, double? remote) {
    if (local == null || local <= 0 || remote == null || remote <= 0) {
      return 0.5;
    }
    final d = (local - remote).abs();
    if (d > LyricMatchThresholds.hardDurationRejectSeconds) return null;
    if (d <= 1.0) return 1.0;
    if (d <= 2.5) return 0.9;
    if (d <= 5.0) return 0.6;
    if (d <= 10.0) return 0.3;
    return 0.0;
  }

  /// 仅比较曲名中的关键版本标签（如电视剪辑版、短版、现场版、不插电版、混音版），歌手括注不参与。
  static bool _hasVersionConflict(String queryTitle, String candidateTitle) {
    final queryTags = LyricVersionMatcher.extractVersionTags(title: queryTitle);
    final candTags = LyricVersionMatcher.extractVersionTags(
      title: candidateTitle,
    );
    for (final tag in _criticalTags) {
      if (queryTags.contains(tag) != candTags.contains(tag)) return true;
    }
    return false;
  }
}
