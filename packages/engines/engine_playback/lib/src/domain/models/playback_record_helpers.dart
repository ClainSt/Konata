import 'package:konata_contracts/konata_contracts.dart' show PlaybackRecordHelper;
import 'package:konata_storage/konata_storage.dart';

/// 面向 [PlaybackRecordEntity] 的播放进度语义扩展。
extension PlaybackRecordEntityPlaybackX on PlaybackRecordEntity {
  /// 还原 UTC 更新对应的本地时间点对象。
  DateTime get playedAt => DateTime.fromMillisecondsSinceEpoch(playedAtMs, isUtc: true);

  /// 当前进度百分比（0.0 ~ 1.0）。
  double get progressRatio => PlaybackRecordHelper.progressRatio(positionSeconds, durationSeconds, isCompleted);

  /// 是否存在可续播的断点。
  bool get hasResumableProgress => PlaybackRecordHelper.canResume(positionSeconds, isCompleted, isAudioRecord);

  /// 是否属于音频播放历史。
  bool get isAudioRecord => PlaybackRecordHelper.isAudioRecord(episodeId.value, id);

  /// 生成用于展示的 `S01E03` 编号标签。
  String get episodeTag => PlaybackRecordHelper.formatEpisodeTag(seasonNumber, episodeNumber);
}
