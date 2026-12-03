import 'dart:math' as math;

import 'package:engine_sources/engine_sources.dart'
    show SourceLocationValidator;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'sync_models.dart';

/// 可跨设备同步的媒体源元数据条目（严格不含密码）。
final class SyncLibrarySourceItem {
  /// 创建可同步媒体源条目。
  const SyncLibrarySourceItem({
    required this.id,
    required this.kind,
    required this.label,
    required this.location,
    this.canonicalKey,
    this.username,
    this.createdAtMs = 0,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  /// 从存储层 [MediaSourceRecord] 构建同步条目并清洗潜在内嵌密码。
  factory SyncLibrarySourceItem.fromRecord(
    MediaSourceRecord rec, {
    String fallbackDeviceId = '',
  }) {
    final safeLocation = _safeLocation(rec.kind, rec.location);
    return SyncLibrarySourceItem(
      id: rec.id.value,
      canonicalKey: rec.kind == MediaSourceKind.cloudDrive
          ? null
          : rec.canonicalKey,
      kind: rec.kind,
      label: rec.label,
      location: safeLocation,
      username: rec.kind == MediaSourceKind.cloudDrive ? null : rec.username,
      createdAtMs: rec.createdAtMs,
      updatedAtMs: rec.updatedAtMs,
      sourceDeviceId: rec.sourceDeviceId.isEmpty
          ? fallbackDeviceId
          : rec.sourceDeviceId,
      deletedAtMs: rec.deletedAtMs,
    );
  }

  static String _safeLocation(MediaSourceKind kind, String location) {
    if (kind == MediaSourceKind.cloudDrive) {
      final checked = SourceLocationValidator.validate(kind, location);
      if (!checked.isValid) throw const FormatException('云盘同步地址无效或含凭据');
      return checked.normalizedLocation;
    }
    if (kind == MediaSourceKind.local) return location;
    final uri = Uri.tryParse(location.trim());
    if (uri == null || !uri.hasAuthority) {
      final checked = SourceLocationValidator.validate(kind, location);
      if (!checked.isValid) throw const FormatException('远程媒体源地址无效');
      return checked.normalizedLocation;
    }
    // 旧库可能在源地址中携带临时签名；跨设备只传递协议、主机与目录。
    return uri
        .replace(userInfo: '')
        .removeFragment()
        .toString()
        .split('?')
        .first;
  }

  final String id;
  final String? canonicalKey;
  final MediaSourceKind kind;
  final String label;
  final String location;
  final String? username;
  final int createdAtMs;
  final int updatedAtMs;
  final String sourceDeviceId;
  final int? deletedAtMs;

  bool get isDeleted => deletedAtMs != null;
  int get effectiveTimestampMs =>
      deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

  String get normalizedLocationKey =>
      SyncSanitizer.normalizeSourceLocationKey(kind, location);

  MediaSourceRecord toRecord({String? overrideId}) => MediaSourceRecord(
    id: SourceId.trusted(overrideId ?? id),
    canonicalKey: canonicalKey,
    kind: kind,
    label: label,
    location: location,
    username: username,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs,
    sourceDeviceId: sourceDeviceId,
    deletedAtMs: deletedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    if (kind != MediaSourceKind.cloudDrive && canonicalKey != null)
      'canonicalKey': canonicalKey,
    'kind': kind.name,
    'label': label,
    'location': _safeLocation(kind, location),
    if (kind != MediaSourceKind.cloudDrive &&
        username != null &&
        username!.isNotEmpty)
      'username': username,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
    if (sourceDeviceId.isNotEmpty) 'sourceDeviceId': sourceDeviceId,
    if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
  };

  static SyncLibrarySourceItem? tryFromJson(Map<String, Object?> json) {
    final id = (json['id'] ?? '').toString().trim();
    final location = (json['location'] ?? '').toString().trim();
    if (id.isEmpty || location.isEmpty) return null;
    final rawKind = (json['kind'] ?? '').toString();
    final kind = MediaSourceKind.values.firstWhere(
      (k) => k.name == rawKind,
      orElse: () => throw const FormatException('同步包含未知媒体源类型'),
    );
    return SyncLibrarySourceItem(
      id: id,
      canonicalKey: kind == MediaSourceKind.cloudDrive
          ? null
          : json['canonicalKey']?.toString(),
      kind: kind,
      label: (json['label'] ?? '').toString(),
      location: _safeLocation(kind, location),
      username: kind == MediaSourceKind.cloudDrive
          ? null
          : json['username']?.toString(),
      createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
    );
  }
}

/// 可跨设备同步的系列合集编组条目。
final class SyncLibrarySeriesItem {
  /// 创建可同步系列编组条目。
  const SyncLibrarySeriesItem({
    required this.id,
    required this.title,
    this.canonicalKey,
    this.tmdbCollectionId,
    this.rootFolderHint,
    this.createdAtMs = 0,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  factory SyncLibrarySeriesItem.fromRecord(
    SeriesGroupRecord rec, {
    String fallbackDeviceId = '',
  }) {
    final safeHint =
        rec.rootFolderHint != null &&
            SyncSanitizer.isLocalFilesystemPath(rec.rootFolderHint!)
        ? null
        : rec.rootFolderHint;
    return SyncLibrarySeriesItem(
      id: rec.id.value,
      canonicalKey: rec.canonicalKey,
      title: rec.title,
      tmdbCollectionId: rec.tmdbCollectionId,
      rootFolderHint: safeHint,
      createdAtMs: rec.createdAtMs,
      updatedAtMs: rec.updatedAtMs,
      sourceDeviceId: rec.sourceDeviceId.isEmpty
          ? fallbackDeviceId
          : rec.sourceDeviceId,
      deletedAtMs: rec.deletedAtMs,
    );
  }

  final String id;
  final String? canonicalKey;
  final String title;
  final int? tmdbCollectionId;
  final String? rootFolderHint;
  final int createdAtMs;
  final int updatedAtMs;
  final String sourceDeviceId;
  final int? deletedAtMs;

  bool get isDeleted => deletedAtMs != null;
  int get effectiveTimestampMs =>
      deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

  SeriesGroupRecord toRecord({String? overrideId}) => SeriesGroupRecord(
    id: SeriesGroupId.trusted(overrideId ?? id),
    canonicalKey: canonicalKey,
    title: title,
    tmdbCollectionId: tmdbCollectionId,
    rootFolderHint: rootFolderHint,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs,
    sourceDeviceId: sourceDeviceId,
    deletedAtMs: deletedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    if (canonicalKey != null) 'canonicalKey': canonicalKey,
    'title': title,
    if (tmdbCollectionId != null) 'tmdbCollectionId': tmdbCollectionId,
    if (rootFolderHint != null && rootFolderHint!.isNotEmpty)
      'rootFolderHint': rootFolderHint,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
    if (sourceDeviceId.isNotEmpty) 'sourceDeviceId': sourceDeviceId,
    if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
  };

  static SyncLibrarySeriesItem? tryFromJson(Map<String, Object?> json) {
    final id = (json['id'] ?? '').toString().trim();
    if (id.isEmpty) return null;
    final rawHint = json['rootFolderHint']?.toString();
    final safeHint =
        rawHint != null && SyncSanitizer.isLocalFilesystemPath(rawHint)
        ? null
        : rawHint;
    return SyncLibrarySeriesItem(
      id: id,
      canonicalKey: json['canonicalKey']?.toString(),
      title: (json['title'] ?? '').toString(),
      tmdbCollectionId: (json['tmdbCollectionId'] as num?)?.toInt(),
      rootFolderHint: safeHint,
      createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
    );
  }
}

/// 可跨设备同步的完整作品条目（严守 `ArtworkRef.localCustom -> null` 序列化铁律）。
final class SyncLibraryWorkItem {
  /// 创建可同步作品条目。
  const SyncLibraryWorkItem({
    required this.id,
    required this.canonicalWorkKey,
    this.secondaryWorkKeys = const <String>[],
    required this.title,
    this.tmdbId,
    this.tmdbMediaType,
    this.bangumiId,
    this.tvdbId,
    this.matchedSeason,
    this.originalTitle,
    this.year,
    this.overview,
    this.posterRef,
    this.posterFallback,
    this.bangumiPosterPath,
    this.backdropRef,
    this.portraitBackdropRef,
    this.logoRef,
    this.voteAverage,
    this.bangumiScore,
    this.folderTmdbHint,
    this.isManualLocked = false,
    this.metadataLocked = false,
    this.scrapeStatus = ScrapeStatus.unmatched,
    this.reviewReason,
    this.seriesId,
    this.seriesOrder,
    this.seriesLabel,
    this.seriesLocked = false,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  /// 从 [WorkRecord] 构建同步作品条目并自动剔除本机自定义艺术图绝对路径。
  factory SyncLibraryWorkItem.fromRecord(
    WorkRecord rec, {
    String fallbackDeviceId = '',
  }) {
    final primaryKey = SyncSanitizer.primaryWorkKeyFor(rec);
    final secondaryKeys = SyncSanitizer.allWorkKeysFor(
      rec,
    ).where((k) => k != primaryKey).toList(growable: false);

    // 通过 `toSyncJson()` -> `tryFromJson()` 确保任意 `LocalCustomArtworkRef` 归零为 `null`。
    final safePosterRef = ArtworkRef.tryFromJson(rec.posterRef?.toSyncJson());
    final safeBackdropRef = ArtworkRef.tryFromJson(
      rec.backdropRef?.toSyncJson(),
    );
    final safePortraitBackdropRef = ArtworkRef.tryFromJson(
      rec.portraitBackdropRef?.toSyncJson(),
    );
    final safeLogoRef = ArtworkRef.tryFromJson(rec.logoRef?.toSyncJson());

    return SyncLibraryWorkItem(
      id: rec.id.value,
      canonicalWorkKey: primaryKey,
      secondaryWorkKeys: secondaryKeys,
      title: rec.title,
      tmdbId: rec.tmdbId,
      tmdbMediaType: rec.tmdbMediaType,
      bangumiId: rec.bangumiId,
      tvdbId: rec.tvdbId,
      matchedSeason: rec.matchedSeason,
      originalTitle: rec.originalTitle,
      year: rec.year,
      overview: rec.overview,
      posterRef: safePosterRef,
      posterFallback: SyncSanitizer.sanitizeRemotePath(rec.posterFallback),
      bangumiPosterPath: SyncSanitizer.sanitizeRemotePath(
        rec.bangumiPosterPath,
      ),
      backdropRef: safeBackdropRef,
      portraitBackdropRef: safePortraitBackdropRef,
      logoRef: safeLogoRef,
      voteAverage: rec.voteAverage,
      bangumiScore: rec.bangumiScore,
      folderTmdbHint: rec.folderTmdbHint,
      isManualLocked: rec.isManualLocked,
      metadataLocked: rec.metadataLocked,
      scrapeStatus: rec.scrapeStatus,
      reviewReason: rec.reviewReason,
      seriesId: rec.seriesId?.value,
      seriesOrder: rec.seriesOrder,
      seriesLabel: rec.seriesLabel,
      seriesLocked: rec.seriesLocked,
      updatedAtMs: rec.updatedAtMs,
      sourceDeviceId: rec.sourceDeviceId.isEmpty
          ? fallbackDeviceId
          : rec.sourceDeviceId,
      deletedAtMs: rec.deletedAtMs,
    );
  }

  final String id;
  final String canonicalWorkKey;
  final List<String> secondaryWorkKeys;
  final String title;
  final int? tmdbId;
  final TmdbMediaType? tmdbMediaType;
  final int? bangumiId;
  final int? tvdbId;
  final int? matchedSeason;
  final String? originalTitle;
  final int? year;
  final String? overview;
  final ArtworkRef? posterRef;
  final String? posterFallback;
  final String? bangumiPosterPath;
  final ArtworkRef? backdropRef;
  final ArtworkRef? portraitBackdropRef;
  final ArtworkRef? logoRef;
  final double? voteAverage;
  final double? bangumiScore;
  final int? folderTmdbHint;
  final bool isManualLocked;
  final bool metadataLocked;
  final ScrapeStatus scrapeStatus;
  final String? reviewReason;
  final String? seriesId;
  final int? seriesOrder;
  final String? seriesLabel;
  final bool seriesLocked;
  final int updatedAtMs;
  final String sourceDeviceId;
  final int? deletedAtMs;

  bool get isDeleted => deletedAtMs != null;
  int get effectiveTimestampMs =>
      deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

  Iterable<String> get allWorkKeys sync* {
    if (canonicalWorkKey.isNotEmpty) yield canonicalWorkKey;
    yield* secondaryWorkKeys;
  }

  SyncLibraryWorkItem copyWith({
    String? id,
    String? seriesId,
    bool clearSeriesId = false,
  }) {
    return SyncLibraryWorkItem(
      id: id ?? this.id,
      canonicalWorkKey: canonicalWorkKey,
      secondaryWorkKeys: secondaryWorkKeys,
      title: title,
      tmdbId: tmdbId,
      tmdbMediaType: tmdbMediaType,
      bangumiId: bangumiId,
      tvdbId: tvdbId,
      matchedSeason: matchedSeason,
      originalTitle: originalTitle,
      year: year,
      overview: overview,
      posterRef: posterRef,
      posterFallback: posterFallback,
      bangumiPosterPath: bangumiPosterPath,
      backdropRef: backdropRef,
      portraitBackdropRef: portraitBackdropRef,
      logoRef: logoRef,
      voteAverage: voteAverage,
      bangumiScore: bangumiScore,
      folderTmdbHint: folderTmdbHint,
      isManualLocked: isManualLocked,
      metadataLocked: metadataLocked,
      scrapeStatus: scrapeStatus,
      reviewReason: reviewReason,
      seriesId: clearSeriesId ? null : (seriesId ?? this.seriesId),
      seriesOrder: seriesOrder,
      seriesLabel: seriesLabel,
      seriesLocked: seriesLocked,
      updatedAtMs: updatedAtMs,
      sourceDeviceId: sourceDeviceId,
      deletedAtMs: deletedAtMs,
    );
  }

  WorkRecord toRecord({
    String? overrideId,
    String? overrideSeriesId,
    ArtworkRef? preservePosterRef,
    ArtworkRef? preserveBackdropRef,
    ArtworkRef? preservePortraitBackdropRef,
    ArtworkRef? preserveLogoRef,
  }) {
    return WorkRecord(
      id: WorkId.trusted(overrideId ?? id),
      canonicalKey: canonicalWorkKey,
      tmdbId: tmdbId,
      tmdbMediaType: tmdbMediaType,
      bangumiId: bangumiId,
      tvdbId: tvdbId,
      matchedSeason: matchedSeason,
      title: title,
      originalTitle: originalTitle,
      year: year,
      overview: overview,
      posterRef: preservePosterRef ?? posterRef,
      posterFallback: posterFallback,
      bangumiPosterPath: bangumiPosterPath,
      backdropRef: preserveBackdropRef ?? backdropRef,
      portraitBackdropRef: preservePortraitBackdropRef ?? portraitBackdropRef,
      logoRef: preserveLogoRef ?? logoRef,
      voteAverage: voteAverage,
      bangumiScore: bangumiScore,
      folderTmdbHint: folderTmdbHint,
      isManualLocked: isManualLocked,
      metadataLocked: metadataLocked,
      scrapeStatus: scrapeStatus,
      reviewReason: reviewReason,
      seriesId: (overrideSeriesId ?? seriesId)?.isNotEmpty == true
          ? SeriesGroupId.trusted(overrideSeriesId ?? seriesId!)
          : null,
      seriesOrder: seriesOrder,
      seriesLabel: seriesLabel,
      seriesLocked: seriesLocked,
      updatedAtMs: updatedAtMs,
      sourceDeviceId: sourceDeviceId,
      deletedAtMs: deletedAtMs,
    );
  }

  /// 序列化为跨设备同步 JSON（`LocalCustomArtworkRef` 一律序列化为 `null`）。
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'canonicalWorkKey': canonicalWorkKey,
    if (secondaryWorkKeys.isNotEmpty) 'secondaryWorkKeys': secondaryWorkKeys,
    'title': title,
    if (tmdbId != null) 'tmdbId': tmdbId,
    if (tmdbMediaType != null) 'tmdbMediaType': tmdbMediaType!.name,
    if (bangumiId != null) 'bangumiId': bangumiId,
    if (tvdbId != null) 'tvdbId': tvdbId,
    if (matchedSeason != null) 'matchedSeason': matchedSeason,
    if (originalTitle != null) 'originalTitle': originalTitle,
    if (year != null) 'year': year,
    if (overview != null) 'overview': overview,
    'posterRef': posterRef?.toSyncJson(),
    if (posterFallback != null) 'posterFallback': posterFallback,
    if (bangumiPosterPath != null) 'bangumiPosterPath': bangumiPosterPath,
    'backdropRef': backdropRef?.toSyncJson(),
    'portraitBackdropRef': portraitBackdropRef?.toSyncJson(),
    'logoRef': logoRef?.toSyncJson(),
    if (voteAverage != null) 'voteAverage': voteAverage,
    if (bangumiScore != null) 'bangumiScore': bangumiScore,
    if (folderTmdbHint != null) 'folderTmdbHint': folderTmdbHint,
    if (isManualLocked) 'isManualLocked': true,
    if (metadataLocked) 'metadataLocked': true,
    'scrapeStatus': scrapeStatus.name,
    if (reviewReason != null) 'reviewReason': reviewReason,
    if (seriesId != null) 'seriesId': seriesId,
    if (seriesOrder != null) 'seriesOrder': seriesOrder,
    if (seriesLabel != null) 'seriesLabel': seriesLabel,
    if (seriesLocked) 'seriesLocked': true,
    'updatedAtMs': updatedAtMs,
    if (sourceDeviceId.isNotEmpty) 'sourceDeviceId': sourceDeviceId,
    if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
  };

  static SyncLibraryWorkItem? tryFromJson(Map<String, Object?> json) {
    final id = (json['id'] ?? '').toString().trim();
    if (id.isEmpty) return null;
    final rawType = json['tmdbMediaType']?.toString();
    final mediaType = rawType == TmdbMediaType.tv.name
        ? TmdbMediaType.tv
        : (rawType == TmdbMediaType.movie.name ? TmdbMediaType.movie : null);
    final rawStatus = (json['scrapeStatus'] ?? '').toString();
    final scrapeStatus = ScrapeStatus.values.firstWhere(
      (s) => s.name == rawStatus,
      orElse: () => ScrapeStatus.unmatched,
    );
    final rawSecondary = json['secondaryWorkKeys'];
    final secondary = rawSecondary is List
        ? <String>[
            for (final item in rawSecondary)
              if (item.toString().trim().isNotEmpty) item.toString().trim(),
          ]
        : const <String>[];

    ArtworkRef? parseSyncArtwork(Object? raw) {
      if (raw is! Map) return null;
      final parsed = ArtworkRef.tryFromJson(
        SyncSanitizer.coerceStringKeyMap(raw),
      );
      if (parsed is LocalCustomArtworkRef) {
        return null;
      }
      return parsed;
    }

    return SyncLibraryWorkItem(
      id: id,
      canonicalWorkKey: (json['canonicalWorkKey'] ?? '').toString().trim(),
      secondaryWorkKeys: List<String>.unmodifiable(secondary),
      title: (json['title'] ?? '').toString(),
      tmdbId: (json['tmdbId'] as num?)?.toInt(),
      tmdbMediaType: mediaType,
      bangumiId: (json['bangumiId'] as num?)?.toInt(),
      tvdbId: (json['tvdbId'] as num?)?.toInt(),
      matchedSeason: (json['matchedSeason'] as num?)?.toInt(),
      originalTitle: json['originalTitle']?.toString(),
      year: (json['year'] as num?)?.toInt(),
      overview: json['overview']?.toString(),
      posterRef: parseSyncArtwork(json['posterRef']),
      posterFallback: SyncSanitizer.sanitizeRemotePath(
        json['posterFallback']?.toString(),
      ),
      bangumiPosterPath: SyncSanitizer.sanitizeRemotePath(
        json['bangumiPosterPath']?.toString(),
      ),
      backdropRef: parseSyncArtwork(json['backdropRef']),
      portraitBackdropRef: parseSyncArtwork(json['portraitBackdropRef']),
      logoRef: parseSyncArtwork(json['logoRef']),
      voteAverage: (json['voteAverage'] as num?)?.toDouble(),
      bangumiScore: (json['bangumiScore'] as num?)?.toDouble(),
      folderTmdbHint: (json['folderTmdbHint'] as num?)?.toInt(),
      isManualLocked: json['isManualLocked'] == true,
      metadataLocked: json['metadataLocked'] == true,
      scrapeStatus: scrapeStatus,
      reviewReason: json['reviewReason']?.toString(),
      seriesId: json['seriesId']?.toString(),
      seriesOrder: (json['seriesOrder'] as num?)?.toInt(),
      seriesLabel: json['seriesLabel']?.toString(),
      seriesLocked: json['seriesLocked'] == true,
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
    );
  }
}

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

  factory SyncLibraryEpisodeItem.fromRecord(
    EpisodeRecord rec, {
    String fallbackDeviceId = '',
  }) {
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
      sourceDeviceId: rec.sourceDeviceId.isEmpty
          ? fallbackDeviceId
          : rec.sourceDeviceId,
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
  int get effectiveTimestampMs =>
      deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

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

  EpisodeRecord toRecord({String? overrideId, String? overrideWorkId}) =>
      EpisodeRecord(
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
    final category = EpisodeCategory.values.firstWhere(
      (c) => c.name == rawCat,
      orElse: () => EpisodeCategory.main,
    );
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
      stillPath: SyncSanitizer.sanitizeRemotePath(
        json['stillPath']?.toString(),
      ),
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

  factory SyncLibraryVariantItem.fromRecord(
    MediaVariantRecord rec, {
    String fallbackDeviceId = '',
  }) {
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
      sourceDeviceId: rec.sourceDeviceId.isEmpty
          ? fallbackDeviceId
          : rec.sourceDeviceId,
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
  int get effectiveTimestampMs =>
      deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

  String get normalizedRelativePath =>
      SyncSanitizer.normalizeRelativePath(relativePath);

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
    episodeId: episodeId != null && episodeId!.isNotEmpty
        ? EpisodeId.trusted(episodeId!)
        : null,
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
    if (remoteFileId != null && remoteFileId!.isNotEmpty)
      'remoteFileId': remoteFileId,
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
    if (assetScope != SupplementaryAssetScope.workExclusive)
      'assetScope': assetScope.name,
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
    final assetKind = AssetKind.values.firstWhere(
      (k) => k.name == rawKind,
      orElse: () => AssetKind.video,
    );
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
      relativePath: SyncSanitizer.normalizeRelativePath(
        (json['relativePath'] ?? '').toString(),
      ),
      fileName: (json['fileName'] ?? '').toString(),
      fileSize: (json['fileSize'] as num?)?.toInt() ?? 0,
      remoteFileId:
          json['remoteFileId'] is String &&
              (json['remoteFileId'] as String).isNotEmpty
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

/// 可跨设备同步的忽略目录条目。
final class SyncLibraryIgnoredFolderItem {
  /// 创建忽略目录条目。
  const SyncLibraryIgnoredFolderItem({
    required this.id,
    required this.sourceId,
    required this.relativePath,
    this.canonicalKey,
    this.createdAtMs = 0,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  factory SyncLibraryIgnoredFolderItem.fromRecord(
    IgnoredFolderRecord rec, {
    String fallbackDeviceId = '',
  }) {
    return SyncLibraryIgnoredFolderItem(
      id: rec.id,
      canonicalKey: rec.canonicalKey,
      sourceId: rec.sourceId.value,
      relativePath: SyncSanitizer.normalizeRelativePath(rec.relativePath),
      createdAtMs: rec.createdAtMs,
      updatedAtMs: rec.updatedAtMs,
      sourceDeviceId: rec.sourceDeviceId.isEmpty
          ? fallbackDeviceId
          : rec.sourceDeviceId,
      deletedAtMs: rec.deletedAtMs,
    );
  }

  final String id;
  final String? canonicalKey;
  final String sourceId;
  final String relativePath;
  final int createdAtMs;
  final int updatedAtMs;
  final String sourceDeviceId;
  final int? deletedAtMs;

  bool get isDeleted => deletedAtMs != null;
  int get effectiveTimestampMs =>
      deletedAtMs != null ? math.max(deletedAtMs!, updatedAtMs) : updatedAtMs;

  SyncLibraryIgnoredFolderItem copyWith({String? id, String? sourceId}) {
    return SyncLibraryIgnoredFolderItem(
      id: id ?? this.id,
      canonicalKey: canonicalKey,
      sourceId: sourceId ?? this.sourceId,
      relativePath: relativePath,
      createdAtMs: createdAtMs,
      updatedAtMs: updatedAtMs,
      sourceDeviceId: sourceDeviceId,
      deletedAtMs: deletedAtMs,
    );
  }

  IgnoredFolderRecord toRecord() => IgnoredFolderRecord(
    id: id,
    canonicalKey: canonicalKey,
    sourceId: SourceId.trusted(sourceId),
    relativePath: relativePath,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs,
    sourceDeviceId: sourceDeviceId,
    deletedAtMs: deletedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    if (canonicalKey != null) 'canonicalKey': canonicalKey,
    'sourceId': sourceId,
    'relativePath': relativePath,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
    if (sourceDeviceId.isNotEmpty) 'sourceDeviceId': sourceDeviceId,
    if (deletedAtMs != null) 'deletedAtMs': deletedAtMs,
  };

  static SyncLibraryIgnoredFolderItem? tryFromJson(Map<String, Object?> json) {
    final id = (json['id'] ?? '').toString().trim();
    final sourceId = (json['sourceId'] ?? '').toString().trim();
    final rel = SyncSanitizer.normalizeRelativePath(
      (json['relativePath'] ?? '').toString(),
    );
    if (id.isEmpty || sourceId.isEmpty || rel.isEmpty) return null;
    return SyncLibraryIgnoredFolderItem(
      id: id,
      canonicalKey: json['canonicalKey']?.toString(),
      sourceId: sourceId,
      relativePath: rel,
      createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
    );
  }
}

/// 完整媒体库目录切片合并执行计划。
final class LibraryCatalogMergePlan {
  /// 创建媒体库目录合并计划。
  const LibraryCatalogMergePlan({
    required this.sourcesToUpsert,
    required this.seriesToUpsert,
    required this.worksToUpsert,
    required this.episodesToUpsert,
    required this.variantsToUpsert,
    required this.ignoredFoldersToUpsert,
    this.clearExistingBeforeApply = false,
    this.reconcileWorkIds = const <String>{},
  });

  final List<SyncLibrarySourceItem> sourcesToUpsert;
  final List<SyncLibrarySeriesItem> seriesToUpsert;
  final List<SyncLibraryWorkItem> worksToUpsert;
  final List<SyncLibraryEpisodeItem> episodesToUpsert;
  final List<SyncLibraryVariantItem> variantsToUpsert;
  final List<SyncLibraryIgnoredFolderItem> ignoredFoldersToUpsert;

  /// 是否在写入前以软删除清理现有本地目录（仅覆盖还原模式使用，仍保留复用媒体源与密码）。
  final bool clearExistingBeforeApply;

  /// 合并后仍有有效子记录的已删除作品，由公共事务收敛墓碑。
  final Set<String> reconcileWorkIds;
}
