part of 'playback_history_sync_slice.dart';

/// 跨设备可同步的单条播放历史与墓碑条目。
final class SyncPlaybackHistoryItem {
  /// 创建可同步播放历史条目。
  const SyncPlaybackHistoryItem({
    required this.id,
    required this.playbackKey,
    required this.canonicalWorkKey,
    this.secondaryWorkKeys = const <String>[],
    required this.workId,
    required this.episodeId,
    required this.variantId,
    required this.seasonNumber,
    this.episodeNumber,
    required this.isAudio,
    required this.episodeTitle,
    required this.sourceKind,
    required this.playedAtMs,
    required this.positionSeconds,
    required this.durationSeconds,
    required this.isCompleted,
    required this.updatedAtMs,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  /// 本地主键标识。
  final String id;

  /// 跨设备稳定逻辑播放键。
  final String playbackKey;

  /// 所属作品主跨端身份键。
  final String canonicalWorkKey;

  /// 所属作品辅助身份键列表。
  final List<String> secondaryWorkKeys;

  /// 来源设备作品主键。
  final String workId;

  /// 来源设备剧集主键。
  final String episodeId;

  /// 来源设备物理版本主键。
  final String variantId;

  /// 季号。
  final int seasonNumber;

  /// 集号或音轨序号。
  final int? episodeNumber;

  /// 是否为 CD 音频播放记录。
  final bool isAudio;

  /// 单集或音轨展示标题。
  final String episodeTitle;

  /// 媒体源协议类型。
  final MediaSourceKind sourceKind;

  /// 最近播放时间戳（UTC 毫秒）。
  final int playedAtMs;

  /// 播放进度（秒）。
  final int positionSeconds;

  /// 总时长（秒）。
  final int durationSeconds;

  /// 是否已达完播状态。
  final bool isCompleted;

  /// 最近状态更新时间戳（UTC 毫秒）。
  final int updatedAtMs;

  /// 最近修改设备标识。
  final String sourceDeviceId;

  /// 软删除墓碑时间戳（UTC 毫秒）。
  final int? deletedAtMs;

  /// 是否已软删除。
  bool get isDeleted => deletedAtMs != null;

  /// 用于墓碑与活跃记录裁决的有效时间戳。
  int get effectiveTimestampMs {
    if (deletedAtMs != null) {
      return math.max(deletedAtMs!, updatedAtMs);
    }
    return updatedAtMs > 0 ? updatedAtMs : playedAtMs;
  }

  /// 全部可用于跨设备匹配本地作品的身份键。
  Iterable<String> get allWorkKeys sync* {
    if (canonicalWorkKey.isNotEmpty) yield canonicalWorkKey;
    yield* secondaryWorkKeys;
  }

  /// 复制并按需替换字段。
  SyncPlaybackHistoryItem copyWith({
    String? id,
    String? playbackKey,
    String? canonicalWorkKey,
    List<String>? secondaryWorkKeys,
    String? workId,
    String? episodeId,
    String? variantId,
    int? seasonNumber,
    int? episodeNumber,
    bool? isAudio,
    String? episodeTitle,
    MediaSourceKind? sourceKind,
    int? playedAtMs,
    int? positionSeconds,
    int? durationSeconds,
    bool? isCompleted,
    int? updatedAtMs,
    String? sourceDeviceId,
    int? deletedAtMs,
    bool clearDeletedAtMs = false,
  }) {
    return SyncPlaybackHistoryItem(
      id: id ?? this.id,
      playbackKey: playbackKey ?? this.playbackKey,
      canonicalWorkKey: canonicalWorkKey ?? this.canonicalWorkKey,
      secondaryWorkKeys: secondaryWorkKeys ?? this.secondaryWorkKeys,
      workId: workId ?? this.workId,
      episodeId: episodeId ?? this.episodeId,
      variantId: variantId ?? this.variantId,
      seasonNumber: seasonNumber ?? this.seasonNumber,
      episodeNumber: episodeNumber ?? this.episodeNumber,
      isAudio: isAudio ?? this.isAudio,
      episodeTitle: episodeTitle ?? this.episodeTitle,
      sourceKind: sourceKind ?? this.sourceKind,
      playedAtMs: playedAtMs ?? this.playedAtMs,
      positionSeconds: positionSeconds ?? this.positionSeconds,
      durationSeconds: durationSeconds ?? this.durationSeconds,
      isCompleted: isCompleted ?? this.isCompleted,
      updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      sourceDeviceId: sourceDeviceId ?? this.sourceDeviceId,
      deletedAtMs: clearDeletedAtMs ? null : (deletedAtMs ?? this.deletedAtMs),
    );
  }

  /// 序列化为 JSON 对象（严格不含凭据与本机磁盘路径）。
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'playbackKey': playbackKey,
    'canonicalWorkKey': canonicalWorkKey,
    if (secondaryWorkKeys.isNotEmpty) 'secondaryWorkKeys': secondaryWorkKeys,
    'workId': workId,
    'episodeId': episodeId,
    'variantId': variantId,
    'seasonNumber': seasonNumber,
    if (episodeNumber != null) 'episodeNumber': episodeNumber,
    'isAudio': isAudio,
    'episodeTitle': episodeTitle,
    'sourceKind': sourceKind.name,
    'playedAtMs': playedAtMs,
    'positionSeconds': positionSeconds,
    'durationSeconds': durationSeconds,
    'isCompleted': isCompleted,
    'updatedAtMs': updatedAtMs,
    if (sourceDeviceId.isNotEmpty) 'sourceDeviceId': sourceDeviceId,
    if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
  };

  /// 从 JSON 对象反序列化播放历史条目；结构无效时返回 `null`。
  static SyncPlaybackHistoryItem? tryFromJson(Map<String, Object?> json) {
    final id = (json['id'] ?? '').toString().trim();
    final playbackKey = (json['playbackKey'] ?? '').toString().trim();
    final canonicalWorkKey = (json['canonicalWorkKey'] ?? '').toString().trim();
    final workId = (json['workId'] ?? '').toString().trim();
    final episodeId = (json['episodeId'] ?? '').toString().trim();
    final variantId = (json['variantId'] ?? '').toString().trim();
    if (id.isEmpty || playbackKey.isEmpty || workId.isEmpty || episodeId.isEmpty || variantId.isEmpty) {
      return null;
    }

    final rawKind = (json['sourceKind'] ?? '').toString();
    final sourceKind = MediaSourceKind.values.firstWhere(
      (k) => k.name == rawKind,
      orElse: () => throw const FormatException('同步包含未知播放来源类型'),
    );
    final rawSecondary = json['secondaryWorkKeys'];
    final secondary = rawSecondary is List
        ? <String>[
            for (final item in rawSecondary)
              if (item.toString().trim().isNotEmpty) item.toString().trim(),
          ]
        : const <String>[];
    final playedAt = (json['playedAtMs'] as num?)?.toInt() ?? 0;
    final updatedAt = (json['updatedAtMs'] as num?)?.toInt() ?? playedAt;
    return SyncPlaybackHistoryItem(
      id: id,
      playbackKey: playbackKey,
      canonicalWorkKey: canonicalWorkKey,
      secondaryWorkKeys: List<String>.unmodifiable(secondary),
      workId: workId,
      episodeId: episodeId,
      variantId: variantId,
      seasonNumber: (json['seasonNumber'] as num?)?.toInt() ?? 1,
      episodeNumber: (json['episodeNumber'] as num?)?.toInt(),
      isAudio: json['isAudio'] == true,
      episodeTitle: (json['episodeTitle'] ?? '').toString(),
      sourceKind: sourceKind,
      playedAtMs: playedAt,
      positionSeconds: (json['positionSeconds'] as num?)?.toInt() ?? 0,
      durationSeconds: (json['durationSeconds'] as num?)?.toInt() ?? 0,
      isCompleted: json['isCompleted'] == true,
      updatedAtMs: updatedAt,
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
    );
  }
}

/// 播放历史切片合并执行计划数据载荷。
final class PlaybackHistoryMergePlan {
  /// 创建播放历史合并计划载荷。
  const PlaybackHistoryMergePlan({required this.recordsToUpsert, this.clearExistingBeforeApply = false});

  /// 需要原子写入 `playback_records` 的最终合并条目清单。
  final List<SyncPlaybackHistoryItem> recordsToUpsert;

  /// 是否在写入前以软删除墓碑清空现有记录（仅覆盖还原模式使用）。
  final bool clearExistingBeforeApply;
}
