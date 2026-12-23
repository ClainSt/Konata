part of 'library_catalog_sync_models.dart';

/// 可跨设备同步的逻辑剧集与特典条目。
final class SyncLibraryEpisodeItem {
  /// 创建可同步剧集条目。
  const SyncLibraryEpisodeItem({
    required this.id,
    required this.workId,
    required this.seasonNumber,
    this.canonicalKey,
    this.episodeNumber,
    this.episodeNumberEnd,
    this.category = EpisodeCategory.main,
    this.extraType,
    this.title,
    this.overview,
    this.stillPath,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  factory SyncLibraryEpisodeItem.fromRecord(EpisodeRecord rec, {String fallbackDeviceId = ''}) {
    return SyncLibraryEpisodeItem(
      id: rec.id.value,
      canonicalKey: rec.canonicalKey,
      workId: rec.workId.value,
      seasonNumber: rec.seasonNumber,
      episodeNumber: rec.episodeNumber,
      episodeNumberEnd: rec.episodeNumberEnd,
      category: rec.category,
      extraType: rec.extraType,
      title: rec.title,
      overview: rec.overview,
      stillPath: SyncSanitizer.sanitizeRemotePath(rec.stillPath),
      updatedAtMs: rec.updatedAtMs,
      sourceDeviceId: rec.sourceDeviceId.isEmpty ? fallbackDeviceId : rec.sourceDeviceId,
      deletedAtMs: rec.deletedAtMs,
    );
  }

  final String id;
  final String? canonicalKey;
  final String workId;
  final int seasonNumber;
  final int? episodeNumber;
  final int? episodeNumberEnd;
  final EpisodeCategory category;
  final ExtraKind? extraType;
  final String? title;
  final String? overview;
  final String? stillPath;
  final int updatedAtMs;
  final String sourceDeviceId;
  final int? deletedAtMs;

  bool get isDeleted => deletedAtMs != null;
  int get effectiveTimestampMs => deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

  SyncLibraryEpisodeItem copyWith({String? id, String? workId}) {
    return SyncLibraryEpisodeItem(
      id: id ?? this.id,
      canonicalKey: canonicalKey,
      workId: workId ?? this.workId,
      seasonNumber: seasonNumber,
      episodeNumber: episodeNumber,
      episodeNumberEnd: episodeNumberEnd,
      category: category,
      extraType: extraType,
      title: title,
      overview: overview,
      stillPath: stillPath,
      updatedAtMs: updatedAtMs,
      sourceDeviceId: sourceDeviceId,
      deletedAtMs: deletedAtMs,
    );
  }

  EpisodeRecord toRecord({String? overrideId, String? overrideWorkId}) => EpisodeRecord(
    id: EpisodeId.trusted(overrideId ?? id),
    canonicalKey: canonicalKey,
    workId: WorkId.trusted(overrideWorkId ?? workId),
    seasonNumber: seasonNumber,
    episodeNumber: episodeNumber,
    episodeNumberEnd: episodeNumberEnd,
    category: category,
    extraType: extraType,
    title: title,
    overview: overview,
    stillPath: stillPath,
    updatedAtMs: updatedAtMs,
    sourceDeviceId: sourceDeviceId,
    deletedAtMs: deletedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    if (canonicalKey != null) 'canonicalKey': canonicalKey,
    'workId': workId,
    'seasonNumber': seasonNumber,
    if (episodeNumber != null) 'episodeNumber': episodeNumber,
    if (episodeNumberEnd != null) 'episodeNumberEnd': episodeNumberEnd,
    'category': category.name,
    if (extraType != null) 'extraType': extraType!.name,
    if (title != null) 'title': title,
    if (overview != null) 'overview': overview,
    if (stillPath != null) 'stillPath': stillPath,
    'updatedAtMs': updatedAtMs,
    if (sourceDeviceId.isNotEmpty) 'sourceDeviceId': sourceDeviceId,
    if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
  };

  static SyncLibraryEpisodeItem? tryFromJson(Map<String, Object?> json) {
    final id = (json['id'] ?? '').toString().trim();
    final workId = (json['workId'] ?? '').toString().trim();
    if (id.isEmpty || workId.isEmpty) return null;
    final rawCat = (json['category'] ?? '').toString();
    final category = EpisodeCategory.values.firstWhere((c) => c.name == rawCat, orElse: () => EpisodeCategory.main);
    final rawExtra = json['extraType']?.toString();
    ExtraKind? extraType;
    if (rawExtra != null && rawExtra.isNotEmpty) {
      for (final candidate in ExtraKind.values) {
        if (candidate.name == rawExtra) {
          extraType = candidate;
          break;
        }
      }
    }
    return SyncLibraryEpisodeItem(
      id: id,
      canonicalKey: json['canonicalKey']?.toString(),
      workId: workId,
      seasonNumber: (json['seasonNumber'] as num?)?.toInt() ?? 1,
      episodeNumber: (json['episodeNumber'] as num?)?.toInt(),
      episodeNumberEnd: (json['episodeNumberEnd'] as num?)?.toInt(),
      category: category,
      extraType: extraType,
      title: json['title']?.toString(),
      overview: json['overview']?.toString(),
      stillPath: SyncSanitizer.sanitizeRemotePath(json['stillPath']?.toString()),
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
    );
  }
}

/// 可跨设备同步的物理文件变体与人工映射锁条目。
final class SyncLibraryVariantItem {
  /// 创建可同步物理文件变体条目。
  const SyncLibraryVariantItem({
    required this.id,
    required this.workId,
    required this.sourceId,
    required this.relativePath,
    required this.fileName,
    required this.fileSize,
    this.remoteFileId,
    this.canonicalKey,
    this.episodeId,
    this.assetKind = AssetKind.video,
    this.releaseGroup,
    this.subtitleGroup,
    this.videoCodec,
    this.bitDepth,
    this.resolution,
    this.audioCodec,
    this.externalSubtitles = const <String>[],
    this.mappingLocked = false,
    this.workLocked = false,
    this.assetScope = SupplementaryAssetScope.workExclusive,
    this.scopeLocked = false,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  factory SyncLibraryVariantItem.fromRecord(MediaVariantRecord rec, {String fallbackDeviceId = ''}) {
    return SyncLibraryVariantItem(
      id: rec.id.value,
      canonicalKey: rec.canonicalKey,
      workId: rec.workId.value,
      episodeId: rec.episodeId?.value,
      sourceId: rec.sourceId.value,
      relativePath: SyncSanitizer.normalizeRelativePath(rec.relativePath),
      fileName: rec.fileName,
      fileSize: rec.fileSize,
      remoteFileId: rec.remoteFileId,
      assetKind: rec.assetKind,
      releaseGroup: rec.releaseGroup,
      subtitleGroup: rec.subtitleGroup,
      videoCodec: rec.videoCodec,
      bitDepth: rec.bitDepth,
      resolution: rec.resolution,
      audioCodec: rec.audioCodec,
      externalSubtitles: rec.externalSubtitles,
      mappingLocked: rec.mappingLocked,
      workLocked: rec.workLocked,
      assetScope: rec.assetScope,
      scopeLocked: rec.scopeLocked,
      updatedAtMs: rec.updatedAtMs,
      sourceDeviceId: rec.sourceDeviceId.isEmpty ? fallbackDeviceId : rec.sourceDeviceId,
      deletedAtMs: rec.deletedAtMs,
    );
  }

  final String id;
  final String? canonicalKey;
  final String workId;
  final String? episodeId;
  final String sourceId;
  final String relativePath;
  final String fileName;
  final int fileSize;
  final String? remoteFileId;
  final AssetKind assetKind;
  final String? releaseGroup;
  final String? subtitleGroup;
  final String? videoCodec;
  final String? bitDepth;
  final String? resolution;
  final String? audioCodec;
  final List<String> externalSubtitles;
  final bool mappingLocked;
  final bool workLocked;
  final SupplementaryAssetScope assetScope;
  final bool scopeLocked;
  final int updatedAtMs;
  final String sourceDeviceId;
  final int? deletedAtMs;

  bool get isDeleted => deletedAtMs != null;
  int get effectiveTimestampMs => deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

  String get normalizedRelativePath => SyncSanitizer.normalizeRelativePath(relativePath);

  SyncLibraryVariantItem copyWith({
    String? id,
    String? workId,
    String? episodeId,
    bool clearEpisodeId = false,
    String? sourceId,
  }) {
    return SyncLibraryVariantItem(
      id: id ?? this.id,
      canonicalKey: canonicalKey,
      workId: workId ?? this.workId,
      episodeId: clearEpisodeId ? null : (episodeId ?? this.episodeId),
      sourceId: sourceId ?? this.sourceId,
      relativePath: relativePath,
      fileName: fileName,
      fileSize: fileSize,
      remoteFileId: remoteFileId,
      assetKind: assetKind,
      releaseGroup: releaseGroup,
      subtitleGroup: subtitleGroup,
      videoCodec: videoCodec,
      bitDepth: bitDepth,
      resolution: resolution,
      audioCodec: audioCodec,
      externalSubtitles: externalSubtitles,
      mappingLocked: mappingLocked,
      workLocked: workLocked,
      assetScope: assetScope,
      scopeLocked: scopeLocked,
      updatedAtMs: updatedAtMs,
      sourceDeviceId: sourceDeviceId,
      deletedAtMs: deletedAtMs,
    );
  }

  MediaVariantRecord toRecord() => MediaVariantRecord(
    id: VariantId.trusted(id),
    canonicalKey: canonicalKey,
    workId: WorkId.trusted(workId),
    episodeId: episodeId != null && episodeId!.isNotEmpty ? EpisodeId.trusted(episodeId!) : null,
    sourceId: SourceId.trusted(sourceId),
    relativePath: relativePath,
    fileName: fileName,
    fileSize: fileSize,
    remoteFileId: remoteFileId,
    assetKind: assetKind,
    releaseGroup: releaseGroup,
    subtitleGroup: subtitleGroup,
    videoCodec: videoCodec,
    bitDepth: bitDepth,
    resolution: resolution,
    audioCodec: audioCodec,
    externalSubtitles: externalSubtitles,
    mappingLocked: mappingLocked,
    workLocked: workLocked,
    assetScope: assetScope,
    scopeLocked: scopeLocked,
    updatedAtMs: updatedAtMs,
    sourceDeviceId: sourceDeviceId,
    deletedAtMs: deletedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    if (canonicalKey != null) 'canonicalKey': canonicalKey,
    'workId': workId,
    if (episodeId != null && episodeId!.isNotEmpty) 'episodeId': episodeId,
    'sourceId': sourceId,
    'relativePath': relativePath,
    'fileName': fileName,
    'fileSize': fileSize,
    if (remoteFileId != null && remoteFileId!.isNotEmpty) 'remoteFileId': remoteFileId,
    'assetKind': assetKind.name,
    if (releaseGroup != null) 'releaseGroup': releaseGroup,
    if (subtitleGroup != null) 'subtitleGroup': subtitleGroup,
    if (videoCodec != null) 'videoCodec': videoCodec,
    if (bitDepth != null) 'bitDepth': bitDepth,
    if (resolution != null) 'resolution': resolution,
    if (audioCodec != null) 'audioCodec': audioCodec,
    if (externalSubtitles.isNotEmpty) 'externalSubtitles': externalSubtitles,
    if (mappingLocked) 'mappingLocked': true,
    if (workLocked) 'workLocked': true,
    if (assetScope != SupplementaryAssetScope.workExclusive) 'assetScope': assetScope.name,
    if (scopeLocked) 'scopeLocked': true,
    'updatedAtMs': updatedAtMs,
    if (sourceDeviceId.isNotEmpty) 'sourceDeviceId': sourceDeviceId,
    if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
  };

  static SyncLibraryVariantItem? tryFromJson(Map<String, Object?> json) {
    final id = (json['id'] ?? '').toString().trim();
    final workId = (json['workId'] ?? '').toString().trim();
    final sourceId = (json['sourceId'] ?? '').toString().trim();
    if (id.isEmpty || workId.isEmpty || sourceId.isEmpty) return null;
    final rawKind = (json['assetKind'] ?? '').toString();
    final assetKind = AssetKind.values.firstWhere((k) => k.name == rawKind, orElse: () => AssetKind.video);
    final rawScope = (json['assetScope'] ?? '').toString();
    final assetScope = SupplementaryAssetScope.values.firstWhere(
      (s) => s.name == rawScope,
      orElse: () => SupplementaryAssetScope.workExclusive,
    );
    final rawSubs = json['externalSubtitles'];
    final subs = rawSubs is List
        ? <String>[
            for (final item in rawSubs)
              if (item.toString().trim().isNotEmpty) item.toString().trim(),
          ]
        : const <String>[];
    return SyncLibraryVariantItem(
      id: id,
      canonicalKey: json['canonicalKey']?.toString(),
      workId: workId,
      episodeId: json['episodeId']?.toString(),
      sourceId: sourceId,
      relativePath: SyncSanitizer.normalizeRelativePath((json['relativePath'] ?? '').toString()),
      fileName: (json['fileName'] ?? '').toString(),
      fileSize: (json['fileSize'] as num?)?.toInt() ?? 0,
      remoteFileId: json['remoteFileId'] is String && (json['remoteFileId'] as String).isNotEmpty
          ? json['remoteFileId'] as String
          : null,
      assetKind: assetKind,
      releaseGroup: json['releaseGroup']?.toString(),
      subtitleGroup: json['subtitleGroup']?.toString(),
      videoCodec: json['videoCodec']?.toString(),
      bitDepth: json['bitDepth']?.toString(),
      resolution: json['resolution']?.toString(),
      audioCodec: json['audioCodec']?.toString(),
      externalSubtitles: List<String>.unmodifiable(subs),
      mappingLocked: json['mappingLocked'] == true,
      workLocked: json['workLocked'] == true,
      assetScope: assetScope,
      scopeLocked: json['scopeLocked'] == true,
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
    );
  }
}
