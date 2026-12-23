part of 'lyrics_resolver.dart';

/// 单曲歌词解析请求。
class LyricResolveRequest {
  /// 创建解析请求。
  const LyricResolveRequest({
    required this.trackKey,
    required this.query,
    this.albumKey = '',
    this.bangumiSubjectId,
    this.trackNumber,
    this.embeddedLrcText,
  });

  /// 物理曲目缓存键（见 [LyricsResolver.buildTrackKey]）。
  final String trackKey;

  /// 检索请求。
  final LyricSearchQuery query;

  /// 所属专辑缓存键（用于读取专辑级统一偏移）。
  final String albumKey;

  /// 所属作品已刮削的 Bangumi 条目编号（可选，用于弱文件名曲目表补全）。
  final int? bangumiSubjectId;

  /// 曲目在碟片内的轨号（可选，配合音乐曲目表定位）。
  final int? trackNumber;

  /// 文件内嵌或同目录外挂歌词文本（可选）。
  final String? embeddedLrcText;
}

/// 单曲歌词解析结果。
class LyricResolveOutcome {
  /// 创建解析结果。
  const LyricResolveOutcome({
    this.lrcDocument,
    this.activeSpanLines = const [],
    this.source,
    this.sourceId = '',
    this.fromCache = false,
    this.userEdited = false,
    this.trackOffsetMillis = 0,
    this.userOffsetLocked = false,
    this.candidates = const [],
    this.shortCircuitedInstrumental = false,
    this.staleAborted = false,
  });

  /// 解析后的同步歌词文档。
  final LrcDocument? lrcDocument;

  /// 主唱与和声逐字片段（仅含逐字标签或和声层时非空）。
  final List<ActiveSpanLyricLine> activeSpanLines;

  /// 命中来源。
  final LyricSource? source;

  /// 来源内部歌曲标识（用于在候选列表中高亮当前生效条目）。
  final String sourceId;

  /// 是否直接命中本地内嵌或持久化缓存（零网络）。
  final bool fromCache;

  /// 是否为用户手动选定或编辑锁定（永不被自动流程覆盖）。
  final bool userEdited;

  /// 该曲目持久化的单曲时间轴偏移（毫秒）。
  final int trackOffsetMillis;

  /// 单曲偏移是否已锁定。
  final bool userOffsetLocked;

  /// 本次竞速或手动检索得到的候选列表（供换源面板零延迟展示）。
  final List<ScoredLyricCandidate> candidates;

  /// 是否识别为伴奏或纯音乐并零网络短路。
  final bool shortCircuitedInstrumental;

  /// 是否因切歌或取消导致结果作废。
  final bool staleAborted;
}
