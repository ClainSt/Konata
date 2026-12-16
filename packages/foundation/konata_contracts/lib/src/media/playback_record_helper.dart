/// 播放记录领域判定与时间格式化纯函数辅助集。
abstract final class PlaybackRecordHelper {
  /// 音频播放记录在主键与集号标识中的统一前缀，用于与视频历史分栏隔离。
  static const String audioEpisodePrefix = 'cd::';

  /// 静态格式化季集编号标签（例如 `S01E03`；未解析集号时返回 `S01`）。
  static String formatEpisodeTag(int seasonNumber, int? episodeNumber) {
    final sStr = seasonNumber.toString().padLeft(2, '0');
    if (episodeNumber == null) {
      return 'S$sStr';
    }
    return 'S${sStr}E${episodeNumber.toString().padLeft(2, '0')}';
  }

  /// 视频达九成或总长超过 90 秒且剩余不超过 90 秒时完播。
  /// 音频达 95% 或总长超过 15 秒且剩余不超过 5 秒时完播。
  static bool computeCompleted({required int positionSeconds, required int durationSeconds, bool isAudio = false}) {
    if (durationSeconds <= 0 || positionSeconds <= 0) return false;
    return positionSeconds / durationSeconds >= (isAudio ? 0.95 : 0.90) ||
        (durationSeconds > (isAudio ? 15 : 90) && durationSeconds - positionSeconds <= (isAudio ? 5 : 90));
  }

  /// 完播覆盖实际断点，未知总长按零进度展示。
  static double progressRatio(int position, int duration, bool completed) {
    if (completed) return 1.0;
    return duration <= 0 ? 0.0 : (position / duration).clamp(0.0, 1.0);
  }

  /// 音频满 2 秒、视频超过 5 秒才允许续播。
  static bool canResume(int position, bool completed, bool isAudio) => !completed && position >= (isAudio ? 2 : 6);

  /// 音频历史兼容按会话主键或集号标记的记录。
  static bool isAudioRecord(String episodeId, String id) =>
      episodeId.startsWith(audioEpisodePrefix) || id.startsWith(audioEpisodePrefix);

  /// 展示用时钟，时长不足一小时省略小时位。
  static String formatClock(int totalSeconds) => _clock(totalSeconds, alwaysHours: false);

  /// 固定输出三段时钟，供外部播放器定位。
  static String formatHms(int totalSeconds) => _clock(totalSeconds, alwaysHours: true);

  static String _clock(int totalSeconds, {required bool alwaysHours}) {
    final safe = totalSeconds < 0 ? 0 : totalSeconds;
    final hours = safe ~/ 3600;
    final mm = (safe % 3600 ~/ 60).toString().padLeft(2, '0');
    final ss = (safe % 60).toString().padLeft(2, '0');
    if (!alwaysHours && hours == 0) return '$mm:$ss';
    return '${hours.toString().padLeft(2, '0')}:$mm:$ss';
  }
}
