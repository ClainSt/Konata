import 'package:konata_contracts/konata_contracts.dart' show PlaybackRecordHelper;

import 'media_source.dart';

/// 强类型播放历史记录领域实体（含精确到秒进度与完播状态）。
class PlaybackRecord {
  /// 创建播放历史记录实例。
  const PlaybackRecord({
    required this.id,
    required this.workId,
    required this.episodeId,
    required this.variantId,
    required this.seasonNumber,
    this.episodeNumber,
    required this.episodeTitle,
    required this.sourceType,
    required this.playedAt,
    this.positionSeconds = 0,
    this.durationSeconds = 0,
    this.isCompleted = false,
  });

  /// 播放记录主键（UUID 或确定性会话键）。
  final String id;

  /// 所属作品 ID。
  final String workId;

  /// 所属逻辑剧集 ID。
  final String episodeId;

  /// 实际播放的物理版本 ID。
  final String variantId;

  /// 季号。
  final int seasonNumber;

  /// 集号（独立电影/未编号单作可为空）。
  final int? episodeNumber;

  /// 剧集展示标题。
  final String episodeTitle;

  /// 媒体源协议类型（本地 / WebDAV / SMB）。
  final MediaSourceKind sourceType;

  /// 播放触发或最后更新时间戳。
  final DateTime playedAt;

  /// 当前播放位置（秒，取整）。
  final int positionSeconds;

  /// 视频总时长（秒，取整）。
  final int durationSeconds;

  /// 是否已满足完播条件或手动标为已看。
  final bool isCompleted;

  /// 当前进度百分比（0.0 ~ 1.0）。
  double get progressRatio => PlaybackRecordHelper.progressRatio(positionSeconds, durationSeconds, isCompleted);

  /// 是否存在可续播的断点。
  bool get hasResumableProgress => PlaybackRecordHelper.canResume(positionSeconds, isCompleted, isAudioRecord);

  /// 是否属于音频播放历史。
  bool get isAudioRecord => PlaybackRecordHelper.isAudioRecord(episodeId, id);

  /// 生成用于展示的 `S01E03` 编号标签。
  String get episodeTag => PlaybackRecordHelper.formatEpisodeTag(seasonNumber, episodeNumber);

  /// 复制并按需替换字段。
  PlaybackRecord copyWith({
    String? id,
    String? variantId,
    int? seasonNumber,
    int? episodeNumber,
    String? episodeTitle,
    MediaSourceKind? sourceType,
    DateTime? playedAt,
    int? positionSeconds,
    int? durationSeconds,
    bool? isCompleted,
  }) {
    return PlaybackRecord(
      id: id ?? this.id,
      workId: workId,
      episodeId: episodeId,
      variantId: variantId ?? this.variantId,
      seasonNumber: seasonNumber ?? this.seasonNumber,
      episodeNumber: episodeNumber ?? this.episodeNumber,
      episodeTitle: episodeTitle ?? this.episodeTitle,
      sourceType: sourceType ?? this.sourceType,
      playedAt: playedAt ?? this.playedAt,
      positionSeconds: positionSeconds ?? this.positionSeconds,
      durationSeconds: durationSeconds ?? this.durationSeconds,
      isCompleted: isCompleted ?? this.isCompleted,
    );
  }
}
