part of 'library_catalog_sync_slice.dart';

void _validateCatalogRelations(_ParsedCatalog catalog) {
  // 预览与落库统一核对引用。智能合并也不能静默跳过未能匹配父级的记录。
  final sources = {for (final source in catalog.sources) source.id};
  final series = {for (final group in catalog.series) group.id};
  final works = {for (final work in catalog.works) work.id: work};
  final episodes = {for (final ep in catalog.episodes) ep.id: ep};
  for (final work in catalog.works) {
    if (work.seriesId != null && !series.contains(work.seriesId)) {
      throw const FormatException('目录作品引用了不存在的系列');
    }
  }
  for (final episode in catalog.episodes) {
    if (!works.containsKey(episode.workId)) {
      throw const FormatException('目录分集引用了不存在的作品');
    }
  }
  for (final folder in catalog.ignoredFolders) {
    if (!sources.contains(folder.sourceId)) {
      throw const FormatException('忽略目录引用了不存在的媒体源');
    }
  }
  for (final variant in catalog.variants) {
    if (!sources.contains(variant.sourceId)) {
      throw const FormatException('目录文件引用了不存在的媒体源');
    }
    if (!works.containsKey(variant.workId) || variant.episodeId != null && !episodes.containsKey(variant.episodeId)) {
      throw const FormatException('目录文件引用了不存在的作品或分集');
    }
    if (variant.relativePath.isEmpty && !variant.isDeleted) {
      throw const FormatException('目录文件缺少相对路径');
    }
  }
  _validateVariantEpisodeRelations(catalog.variants, episodes, works);
}

void _validateVariantEpisodeRelations(
  Iterable<SyncLibraryVariantItem> variants,
  Map<String, SyncLibraryEpisodeItem> episodes,
  Map<String, SyncLibraryWorkItem> works,
) {
  for (final variant in variants) {
    // 已删除的关系由墓碑保留；父作品墓碑的遗留子项随后统一收敛。
    if (variant.isDeleted || works[variant.workId]?.isDeleted == true) {
      continue;
    }
    if (!works.containsKey(variant.workId)) {
      throw const FormatException('目录变体引用了不存在的作品');
    }
    final episodeId = variant.episodeId;
    if (episodeId == null || episodeId.isEmpty) continue;
    final episode = episodes[episodeId];
    if (episode == null || episode.isDeleted || episode.workId != variant.workId) {
      throw const FormatException('目录变体引用了无效或非所属作品分集');
    }
  }
}

Map<String, SyncLibrarySourceItem> _sourceAliases(_ParsedCatalog local, _ParsedCatalog remote) {
  final remoteById = {for (final row in remote.sources) row.id: row};
  final activeLocations = <String>{};
  for (final source in remote.sources) {
    if (!source.isDeleted && !activeLocations.add(source.normalizedLocationKey)) {
      throw const FormatException('备份存在相同地址的多个有效媒体源');
    }
  }
  for (final source in local.sources) {
    final direct = remoteById[source.id];
    if (direct != null &&
        !direct.isDeleted &&
        !source.isDeleted &&
        direct.normalizedLocationKey != source.normalizedLocationKey &&
        activeLocations.contains(source.normalizedLocationKey)) {
      throw const FormatException('不同地址的媒体源映射到同一本机源，请核对媒体源地址后重试');
    }
  }
  return catalogAliases(
    local: local.sources,
    remote: remote.sources,
    id: (row) => row.id,
    deleted: (row) => row.isDeleted,
    key: (row) => row.normalizedLocationKey,
  );
}

// 同一主键改址后，另一媒体源可能复用原址。不能把两个不同目录挂到同一本机源。
void _validateSourceRemap(_ParsedCatalog catalog, Map<String, String> sourceRemap) {
  final locations = <String, String>{};
  for (final source in catalog.sources) {
    final target = sourceRemap[source.id]!;
    final location = source.normalizedLocationKey;
    if (locations.putIfAbsent(target, () => location) != location) {
      throw const FormatException('不同地址的媒体源映射到同一本机源，请核对媒体源地址后重试');
    }
  }
}

Set<(String, String)> _validateActiveVariantPaths(
  _ParsedCatalog catalog,
  Map<String, String> sourceRemap,
  CatalogVariantPaths paths,
) {
  final deletedWorks = {
    for (final work in catalog.works)
      if (work.isDeleted) work.id,
  };
  final seen = <(String, String)>{};
  for (final variant in catalog.variants) {
    if (variant.isDeleted || deletedWorks.contains(variant.workId)) {
      continue;
    }
    final key = paths.key(variant, sourceRemap[variant.sourceId]);
    if (!seen.add(key)) {
      throw const FormatException('目录存在重复活跃物理路径');
    }
  }
  return seen;
}

// 多版本特典按源和路径取稳定的首个有效文件，不依赖两端的文件编号或遍历顺序。
Map<String, (String, String)> _extraPaths(
  _ParsedCatalog catalog,
  CatalogVariantPaths paths,
  Map<String, String> sourceRemap,
) {
  final extras = {
    for (final ep in catalog.episodes)
      if (ep.category == EpisodeCategory.extra && !ep.isDeleted) ep.id,
  };
  final result = <String, (String, String)>{};
  for (final file in catalog.variants) {
    final id = file.episodeId;
    if (id == null || file.isDeleted || !extras.contains(id)) continue;
    final key = paths.key(file, sourceRemap[file.sourceId]);
    final old = result[id];
    if (old == null || key.$1.compareTo(old.$1) < 0 || key.$1 == old.$1 && key.$2.compareTo(old.$2) < 0) {
      result[id] = key;
    }
  }
  return result;
}

_ParsedCatalog _parseCatalog(Map<String, Object?> data, {bool strict = false}) {
  List<T> parseList<T>(String key, T? Function(Map<String, Object?> item) parser, String Function(T item) idOf) {
    final raw = data[key];
    if (raw is! List) {
      // 旧备份未写入忽略目录，仍支持恢复。
      if (strict && !(key == 'ignoredFolders' && !data.containsKey(key))) {
        throw FormatException('备份目录 $key 缺失或格式错误，已取消覆盖还原');
      }
      return const [];
    }
    final out = <T>[];
    final ids = <String>{};
    for (final item in raw) {
      if (item is! Map) continue;
      final parsed = parser(item is Map<String, Object?> ? item : SyncSanitizer.coerceStringKeyMap(item));
      if (parsed == null) continue;
      if (!ids.add(idOf(parsed))) {
        throw const FormatException('目录同类实体标识重复');
      }
      out.add(parsed);
    }
    if (strict && out.length != raw.length) {
      throw FormatException('备份目录 $key 含无效记录，已取消覆盖还原');
    }
    return out;
  }

  return _ParsedCatalog(
    sources: parseList('mediaSources', SyncLibrarySourceItem.tryFromJson, (s) => s.id),
    series: parseList('seriesGroups', SyncLibrarySeriesItem.tryFromJson, (s) => s.id),
    works: parseList('works', SyncLibraryWorkItem.tryFromJson, (w) => w.id),
    episodes: parseList('episodes', SyncLibraryEpisodeItem.tryFromJson, (e) => e.id),
    variants: parseList('variants', SyncLibraryVariantItem.tryFromJson, (v) => v.id),
    ignoredFolders: _effectiveIgnoredFolders(
      parseList('ignoredFolders', SyncLibraryIgnoredFolderItem.tryFromJson, (f) => f.id),
    ),
  );
}

(String, String) _ignoredKey(SyncLibraryIgnoredFolderItem folder) => (folder.sourceId, folder.relativePath);

/// 同一源下的精确目录路径是扫描规则的身份。历史别名只要仍有活跃行，
/// 该路径就仍被忽略；全部删除后才选择最新墓碑，避免别名墓碑误删有效规则。
List<SyncLibraryIgnoredFolderItem> _effectiveIgnoredFolders(Iterable<SyncLibraryIgnoredFolderItem> folders) {
  final byKey = <(String, String), SyncLibraryIgnoredFolderItem>{};
  for (final folder in folders) {
    final key = _ignoredKey(folder);
    final current = byKey[key];
    if (current == null ||
        (current.isDeleted && !folder.isDeleted) ||
        (current.isDeleted == folder.isDeleted &&
            (folder.effectiveTimestampMs > current.effectiveTimestampMs ||
                (folder.effectiveTimestampMs == current.effectiveTimestampMs &&
                    folder.id.compareTo(current.id) < 0)))) {
      byKey[key] = folder;
    }
  }
  return byKey.values.toList()..sort((a, b) => a.id.compareTo(b.id));
}

SyncLibrarySourceItem _mergeSource(SyncLibrarySourceItem local, SyncLibrarySourceItem remote) {
  if (local.isDeleted || remote.isDeleted) {
    if (remote.effectiveTimestampMs > local.effectiveTimestampMs) {
      return SyncLibrarySourceItem(
        id: local.id,
        canonicalKey: remote.canonicalKey ?? local.canonicalKey,
        kind: remote.kind,
        label: remote.label,
        location: remote.location,
        username: remote.username,
        createdAtMs: local.createdAtMs > 0 ? local.createdAtMs : remote.createdAtMs,
        updatedAtMs: remote.updatedAtMs,
        sourceDeviceId: remote.sourceDeviceId,
        deletedAtMs: remote.deletedAtMs,
      );
    }
    return local;
  }
  if (remote.updatedAtMs > local.updatedAtMs) {
    return SyncLibrarySourceItem(
      id: local.id,
      canonicalKey: remote.canonicalKey ?? local.canonicalKey,
      kind: local.kind,
      label: remote.label.isNotEmpty ? remote.label : local.label,
      location: local.location,
      // 只更新显示信息。更换用户名必须显式编辑本机连接并重新绑定凭据。
      username: local.username,
      createdAtMs: local.createdAtMs > 0 ? local.createdAtMs : remote.createdAtMs,
      updatedAtMs: remote.updatedAtMs,
      sourceDeviceId: remote.sourceDeviceId,
    );
  }
  return local;
}

SyncLibrarySeriesItem _mergeSeries(SyncLibrarySeriesItem local, SyncLibrarySeriesItem remote) {
  if (local.isDeleted || remote.isDeleted) {
    if (remote.effectiveTimestampMs > local.effectiveTimestampMs) {
      return SyncLibrarySeriesItem(
        id: local.id,
        canonicalKey: remote.canonicalKey ?? local.canonicalKey,
        title: remote.title.isNotEmpty ? remote.title : local.title,
        tmdbCollectionId: remote.tmdbCollectionId ?? local.tmdbCollectionId,
        rootFolderHint: remote.rootFolderHint ?? local.rootFolderHint,
        createdAtMs: local.createdAtMs > 0 ? local.createdAtMs : remote.createdAtMs,
        updatedAtMs: remote.updatedAtMs,
        sourceDeviceId: remote.sourceDeviceId,
        deletedAtMs: remote.deletedAtMs,
      );
    }
    return local;
  }
  if (remote.updatedAtMs > local.updatedAtMs) {
    return SyncLibrarySeriesItem(
      id: local.id,
      canonicalKey: remote.canonicalKey ?? local.canonicalKey,
      title: remote.title.isNotEmpty ? remote.title : local.title,
      tmdbCollectionId: remote.tmdbCollectionId ?? local.tmdbCollectionId,
      rootFolderHint: remote.rootFolderHint ?? local.rootFolderHint,
      createdAtMs: local.createdAtMs > 0 ? local.createdAtMs : remote.createdAtMs,
      updatedAtMs: remote.updatedAtMs,
      sourceDeviceId: remote.sourceDeviceId,
    );
  }
  return local;
}

SyncLibraryWorkItem _mergeWork(
  SyncLibraryWorkItem local,
  SyncLibraryWorkItem remote,
  Set<({String id, String field})> protectedFields,
) {
  if (local.isDeleted && remote.isDeleted) {
    return remote.effectiveTimestampMs > local.effectiveTimestampMs ? remote.copyWith(id: local.id) : local;
  }
  if (local.isDeleted || remote.isDeleted) {
    final tomb = local.isDeleted ? local : remote;
    final active = local.isDeleted ? remote : local;
    if (tomb.effectiveTimestampMs >= active.effectiveTimestampMs) {
      return tomb.copyWith(id: local.id);
    }
    return active.copyWith(id: local.id);
  }

  final bool incomingWins;
  if (remote.updatedAtMs != local.updatedAtMs) {
    incomingWins = remote.updatedAtMs > local.updatedAtMs;
  } else if (remote.scrapeStatus != local.scrapeStatus) {
    incomingWins = remote.scrapeStatus == ScrapeStatus.matched;
  } else {
    incomingWins = _workRichness(remote) > _workRichness(local);
  }
  final winner = incomingWins ? remote : local;
  final loser = incomingWins ? local : remote;

  String? pickNonEmpty(String? a, String? b) => (a != null && a.trim().isNotEmpty) ? a : b;

  ArtworkRef? pickArtwork(ArtworkSlot slot, ArtworkRef? a, ArtworkRef? b) {
    if (protectedFields.isNotEmpty && protectedFields.contains((id: local.id, field: slot.name))) {
      return null;
    }
    if (a != null && b != null) {
      if (a.locked != b.locked) return a.locked ? a : b;
      return a;
    }
    return a ?? b;
  }

  final mergedKeys = <String>[
    winner.canonicalWorkKey,
    ...winner.secondaryWorkKeys,
    loser.canonicalWorkKey,
    ...loser.secondaryWorkKeys,
  ];
  final primaryKey = _pickPreferredWorkKey(mergedKeys);
  final secondaryKeys = <String>{
    for (final k in mergedKeys)
      if (k.isNotEmpty && k != primaryKey) k,
  }.toList(growable: false);

  return SyncLibraryWorkItem(
    id: local.id,
    canonicalWorkKey: primaryKey,
    secondaryWorkKeys: secondaryKeys,
    title: winner.title.trim().isNotEmpty ? winner.title : loser.title,
    tmdbId: winner.tmdbId ?? loser.tmdbId,
    tmdbMediaType: winner.tmdbMediaType ?? loser.tmdbMediaType,
    bangumiId: winner.bangumiId ?? loser.bangumiId,
    tvdbId: winner.tvdbId ?? loser.tvdbId,
    matchedSeason: winner.matchedSeason ?? loser.matchedSeason,
    originalTitle: pickNonEmpty(winner.originalTitle, loser.originalTitle),
    year: winner.year ?? loser.year,
    overview: pickNonEmpty(winner.overview, loser.overview),
    posterRef: pickArtwork(ArtworkSlot.poster, winner.posterRef, loser.posterRef),
    posterFallback: pickNonEmpty(winner.posterFallback, loser.posterFallback),
    bangumiPosterPath: pickNonEmpty(winner.bangumiPosterPath, loser.bangumiPosterPath),
    backdropRef: pickArtwork(ArtworkSlot.backdrop, winner.backdropRef, loser.backdropRef),
    portraitBackdropRef: pickArtwork(
      ArtworkSlot.portraitBackdrop,
      winner.portraitBackdropRef,
      loser.portraitBackdropRef,
    ),
    logoRef: pickArtwork(ArtworkSlot.logo, winner.logoRef, loser.logoRef),
    voteAverage: winner.voteAverage ?? loser.voteAverage,
    bangumiScore: winner.bangumiScore ?? loser.bangumiScore,
    folderTmdbHint: winner.folderTmdbHint ?? loser.folderTmdbHint,
    isManualLocked: local.isManualLocked || remote.isManualLocked,
    metadataLocked: local.metadataLocked || remote.metadataLocked,
    scrapeStatus: winner.scrapeStatus == ScrapeStatus.unmatched && loser.scrapeStatus != ScrapeStatus.unmatched
        ? loser.scrapeStatus
        : winner.scrapeStatus,
    reviewReason: winner.scrapeStatus == ScrapeStatus.matched
        ? null
        : pickNonEmpty(winner.reviewReason, loser.reviewReason),
    seriesId: pickNonEmpty(winner.seriesId, loser.seriesId),
    seriesOrder: winner.seriesOrder ?? loser.seriesOrder,
    seriesLabel: pickNonEmpty(winner.seriesLabel, loser.seriesLabel),
    seriesLocked: local.seriesLocked || remote.seriesLocked,
    updatedAtMs: math.max(local.updatedAtMs, remote.updatedAtMs),
    sourceDeviceId: winner.sourceDeviceId.isNotEmpty ? winner.sourceDeviceId : loser.sourceDeviceId,
  );
}

SyncLibraryEpisodeItem _mergeEpisode(SyncLibraryEpisodeItem local, SyncLibraryEpisodeItem remote) {
  if (local.isDeleted || remote.isDeleted) {
    if (remote.effectiveTimestampMs > local.effectiveTimestampMs) {
      return remote.copyWith(id: local.id, workId: local.workId);
    }
    return local;
  }
  final newer = remote.updatedAtMs >= local.updatedAtMs ? remote : local;
  final older = identical(newer, remote) ? local : remote;
  String? pickNonEmpty(String? a, String? b) => (a != null && a.trim().isNotEmpty) ? a : b;
  return SyncLibraryEpisodeItem(
    id: local.id,
    canonicalKey: newer.canonicalKey ?? older.canonicalKey,
    workId: local.workId,
    seasonNumber: local.seasonNumber,
    episodeNumber: local.episodeNumber ?? remote.episodeNumber,
    episodeNumberEnd: local.episodeNumberEnd ?? remote.episodeNumberEnd,
    category: local.category,
    extraType: local.extraType ?? remote.extraType,
    title: pickNonEmpty(newer.title, older.title),
    overview: pickNonEmpty(newer.overview, older.overview),
    stillPath: pickNonEmpty(newer.stillPath, older.stillPath),
    updatedAtMs: math.max(local.updatedAtMs, remote.updatedAtMs),
    sourceDeviceId: newer.sourceDeviceId,
  );
}

SyncLibraryVariantItem? _matchVariant(
  SyncLibraryVariantItem incoming,
  List<String> pathIds,
  Map<String, SyncLibraryVariantItem> variants,
  Map<String, SyncLibraryWorkItem> works,
) {
  final exact = variants[incoming.id];
  if (exact != null && exact.sourceId == incoming.sourceId) {
    // 标识命中后仍须检查同路径的其他活跃文件，不能把冲突当成重命名。
    if (!incoming.isDeleted) {
      for (final id in pathIds) {
        if (id == exact.id) continue;
        final other = variants[id]!;
        if (!other.isDeleted && works[other.workId]?.isDeleted != true) {
          throw const FormatException('变体标识与活跃物理路径交叉冲突');
        }
      }
    }
    return exact;
  }
  if (pathIds.isEmpty) return null;
  if (pathIds.length == 1) return variants[pathIds.single]!;

  // 多个历史身份中只有活跃更新可对齐唯一活跃文件，墓碑歧义不得猜测。
  SyncLibraryVariantItem? active;
  if (!incoming.isDeleted) {
    for (final id in pathIds) {
      final candidate = variants[id]!;
      if (candidate.isDeleted || works[candidate.workId]?.isDeleted == true) {
        continue;
      }
      if (active != null) {
        throw const FormatException('物理路径对应多个历史身份，无法安全合并');
      }
      active = candidate;
    }
  }
  if (active == null) {
    throw const FormatException('物理路径对应多个历史身份，无法安全合并');
  }
  return active;
}

SyncLibraryVariantItem _mergeVariant(
  SyncLibraryVariantItem local,
  SyncLibraryVariantItem remote,
  Map<String, SyncLibraryEpisodeItem> episodes, {
  bool? preferRemoteRelation,
}) {
  final differentOwners = local.workId != remote.workId;
  if (local.isDeleted || remote.isDeleted || differentOwners && preferRemoteRelation != null) {
    final useRemote = preferRemoteRelation ?? (_compareVariantDeletionVersion(remote, local, episodes) > 0);
    if (useRemote) {
      return SyncLibraryVariantItem(
        id: local.id,
        canonicalKey: remote.canonicalKey ?? local.canonicalKey,
        workId: remote.workId,
        episodeId: remote.episodeId,
        sourceId: local.sourceId,
        relativePath: local.relativePath,
        fileName: local.fileName,
        fileSize: local.fileSize,
        remoteFileId: local.remoteFileId ?? remote.remoteFileId,
        assetKind: local.assetKind,
        releaseGroup: local.releaseGroup,
        subtitleGroup: local.subtitleGroup,
        videoCodec: local.videoCodec,
        bitDepth: local.bitDepth,
        resolution: local.resolution,
        audioCodec: local.audioCodec,
        externalSubtitles: local.externalSubtitles,
        mappingLocked: remote.mappingLocked,
        workLocked: remote.workLocked,
        assetScope: remote.assetScope,
        scopeLocked: remote.scopeLocked,
        updatedAtMs: remote.updatedAtMs,
        sourceDeviceId: remote.sourceDeviceId,
        deletedAtMs: remote.deletedAtMs,
      );
    }
    return local;
  }
  final useRemoteRelation = differentOwners
      ? (local.workLocked != remote.workLocked ? remote.workLocked : _compareVariantRelationVersion(remote, local) > 0)
      : preferRemoteRelation ?? _compareSameWorkMapping(remote, local, episodes) > 0;
  final relation = useRemoteRelation ? remote : local;
  final useRemoteScope = remote.scopeLocked && !local.scopeLocked;
  // 归属、分集与映射锁来自同一关系胜方，人工空绑定不能被旧映射补回。
  return SyncLibraryVariantItem(
    id: local.id,
    canonicalKey: remote.canonicalKey ?? local.canonicalKey,
    workId: relation.workId,
    episodeId: relation.episodeId,
    sourceId: local.sourceId,
    relativePath: local.relativePath,
    fileName: local.fileName.isNotEmpty ? local.fileName : remote.fileName,
    fileSize: local.fileSize > 0 ? local.fileSize : remote.fileSize,
    remoteFileId: local.remoteFileId ?? remote.remoteFileId,
    assetKind: local.assetKind,
    releaseGroup: local.releaseGroup ?? remote.releaseGroup,
    subtitleGroup: local.subtitleGroup ?? remote.subtitleGroup,
    videoCodec: local.videoCodec ?? remote.videoCodec,
    bitDepth: local.bitDepth ?? remote.bitDepth,
    resolution: local.resolution ?? remote.resolution,
    audioCodec: local.audioCodec ?? remote.audioCodec,
    externalSubtitles: local.externalSubtitles.isNotEmpty ? local.externalSubtitles : remote.externalSubtitles,
    mappingLocked: relation.mappingLocked,
    workLocked: local.workLocked || remote.workLocked,
    assetScope: useRemoteScope ? remote.assetScope : local.assetScope,
    scopeLocked: local.scopeLocked || remote.scopeLocked,
    // 不以败方的时间或设备覆盖关系版本，防止旧快照改变后续裁决。
    updatedAtMs: relation.updatedAtMs,
    sourceDeviceId: relation.sourceDeviceId,
  );
}

/// 删除与恢复取完整关系版本，同时间删除优先，防止过期快照复活文件。
int _compareVariantDeletionVersion(
  SyncLibraryVariantItem a,
  SyncLibraryVariantItem b,
  Map<String, SyncLibraryEpisodeItem> episodes,
) {
  final timeOrder = a.effectiveTimestampMs.compareTo(b.effectiveTimestampMs);
  if (timeOrder != 0) return timeOrder;
  if (a.isDeleted != b.isDeleted) return a.isDeleted ? 1 : -1;
  final versionOrder = _compareVariantRelationVersion(a, b);
  if (versionOrder != 0) return versionOrder;
  final deletionOrder = (a.deletedAtMs ?? 0).compareTo(b.deletedAtMs ?? 0);
  if (deletionOrder != 0) return deletionOrder;
  final updateOrder = a.updatedAtMs.compareTo(b.updatedAtMs);
  if (updateOrder != 0) return updateOrder;
  if (a.workLocked != b.workLocked) return a.workLocked ? 1 : -1;
  final mappingOrder = _compareSameWorkMapping(a, b, episodes);
  if (mappingOrder != 0) return mappingOrder;
  if (a.scopeLocked != b.scopeLocked) return a.scopeLocked ? 1 : -1;
  return a.assetScope.name.compareTo(b.assetScope.name);
}

int _compareSameWorkMapping(
  SyncLibraryVariantItem a,
  SyncLibraryVariantItem b,
  Map<String, SyncLibraryEpisodeItem> episodes,
) {
  if (a.mappingLocked != b.mappingLocked) {
    return a.mappingLocked ? 1 : -1;
  }
  // 未锁定的缺失映射不抹去已有分集，人工锁定的空映射则参与版本裁决。
  if (!a.mappingLocked && (a.episodeId == null) != (b.episodeId == null)) {
    return a.episodeId == null ? -1 : 1;
  }
  final versionOrder = _compareVariantRelationVersion(a, b);
  if (versionOrder != 0) return versionOrder;
  if (a.episodeId == b.episodeId) return 0;
  // 同时刻、同来源的冲突优先用语义槽位，避免本机分集主键差异影响裁决。
  String slot(SyncLibraryVariantItem variant) {
    final id = variant.episodeId;
    if (id == null) return '';
    final episode = episodes[id];
    return episode == null ? id : _episodeSlotKey(variant.workId, episode);
  }

  final slotOrder = slot(a).compareTo(slot(b));
  if (slotOrder != 0) return slotOrder;
  return (a.episodeId ?? '').compareTo(b.episodeId ?? '');
}

int _compareVariantRelationVersion(SyncLibraryVariantItem a, SyncLibraryVariantItem b) {
  final timeOrder = a.effectiveTimestampMs.compareTo(b.effectiveTimestampMs);
  if (timeOrder != 0) return timeOrder;
  final deviceOrder = a.sourceDeviceId.compareTo(b.sourceDeviceId);
  if (deviceOrder != 0) return deviceOrder;
  return a.workId.compareTo(b.workId);
}

String _episodeSlotKey(String workId, SyncLibraryEpisodeItem ep) {
  if (ep.category == EpisodeCategory.main && ep.episodeNumber != null) {
    return '$workId::main::s${ep.seasonNumber}::e${ep.episodeNumber}::${ep.episodeNumberEnd ?? ''}';
  }
  if (ep.category == EpisodeCategory.extra) {
    return '$workId::extra::${ep.extraType?.name ?? ''}::${ep.episodeNumber ?? ''}::${SyncSanitizer.normalizeTitleKey(ep.title ?? '')}';
  }
  return '$workId::single::${ep.category.name}::${SyncSanitizer.normalizeTitleKey(ep.title ?? '')}';
}

int _workRichness(SyncLibraryWorkItem w) {
  var score = 0;
  if (w.scrapeStatus == ScrapeStatus.matched) score += 8;
  if (w.tmdbId != null) score += 4;
  if (w.bangumiId != null) score += 4;
  if (w.isManualLocked || w.metadataLocked) score += 3;
  if (w.posterRef != null) score += 2;
  if (w.backdropRef != null) score += 2;
  if (w.portraitBackdropRef != null) score += 1;
  if (w.logoRef != null) score += 2;
  if (w.overview != null && w.overview!.isNotEmpty) score += 1;
  if (w.seriesId != null && w.seriesId!.isNotEmpty) score += 1;
  return score;
}

String _pickPreferredWorkKey(List<String> keys) {
  for (final k in keys) {
    if (k.startsWith('tmdb:')) return k;
  }
  for (final k in keys) {
    if (k.startsWith('bgm:')) return k;
  }
  return keys.isEmpty ? '' : keys.first;
}

// 展示内容相同也要保存较新的版本，防止迟到的旧删除记录生效。
bool _sourceChanged(SyncLibrarySourceItem a, SyncLibrarySourceItem b) {
  return a.updatedAtMs != b.updatedAtMs ||
      a.label != b.label ||
      a.location != b.location ||
      a.username != b.username ||
      a.deletedAtMs != b.deletedAtMs;
}

bool _seriesChanged(SyncLibrarySeriesItem a, SyncLibrarySeriesItem b) {
  return a.updatedAtMs != b.updatedAtMs ||
      a.title != b.title ||
      a.tmdbCollectionId != b.tmdbCollectionId ||
      a.rootFolderHint != b.rootFolderHint ||
      a.deletedAtMs != b.deletedAtMs;
}

bool _workChanged(SyncLibraryWorkItem a, SyncLibraryWorkItem b) {
  return a.updatedAtMs != b.updatedAtMs ||
      a.tmdbId != b.tmdbId ||
      a.tmdbMediaType != b.tmdbMediaType ||
      a.bangumiId != b.bangumiId ||
      a.tvdbId != b.tvdbId ||
      a.matchedSeason != b.matchedSeason ||
      a.title != b.title ||
      a.originalTitle != b.originalTitle ||
      a.year != b.year ||
      a.overview != b.overview ||
      a.posterRef != b.posterRef ||
      a.posterFallback != b.posterFallback ||
      a.bangumiPosterPath != b.bangumiPosterPath ||
      a.backdropRef != b.backdropRef ||
      a.portraitBackdropRef != b.portraitBackdropRef ||
      a.logoRef != b.logoRef ||
      a.voteAverage != b.voteAverage ||
      a.bangumiScore != b.bangumiScore ||
      a.folderTmdbHint != b.folderTmdbHint ||
      a.isManualLocked != b.isManualLocked ||
      a.metadataLocked != b.metadataLocked ||
      a.scrapeStatus != b.scrapeStatus ||
      a.reviewReason != b.reviewReason ||
      a.seriesId != b.seriesId ||
      a.seriesOrder != b.seriesOrder ||
      a.seriesLabel != b.seriesLabel ||
      a.seriesLocked != b.seriesLocked ||
      a.deletedAtMs != b.deletedAtMs;
}

bool _episodeChanged(SyncLibraryEpisodeItem a, SyncLibraryEpisodeItem b) {
  return a.updatedAtMs != b.updatedAtMs ||
      a.episodeNumber != b.episodeNumber ||
      a.episodeNumberEnd != b.episodeNumberEnd ||
      a.extraType != b.extraType ||
      a.title != b.title ||
      a.overview != b.overview ||
      a.stillPath != b.stillPath ||
      a.deletedAtMs != b.deletedAtMs;
}

bool _variantChanged(SyncLibraryVariantItem a, SyncLibraryVariantItem b) {
  if (a.workId != b.workId ||
      a.episodeId != b.episodeId ||
      a.fileName != b.fileName ||
      a.fileSize != b.fileSize ||
      a.remoteFileId != b.remoteFileId ||
      a.releaseGroup != b.releaseGroup ||
      a.subtitleGroup != b.subtitleGroup ||
      a.videoCodec != b.videoCodec ||
      a.bitDepth != b.bitDepth ||
      a.resolution != b.resolution ||
      a.audioCodec != b.audioCodec ||
      a.mappingLocked != b.mappingLocked ||
      a.workLocked != b.workLocked ||
      a.assetScope != b.assetScope ||
      a.scopeLocked != b.scopeLocked ||
      a.deletedAtMs != b.deletedAtMs ||
      a.updatedAtMs != b.updatedAtMs ||
      a.sourceDeviceId != b.sourceDeviceId) {
    return true;
  }
  if (a.externalSubtitles.length != b.externalSubtitles.length) return true;
  for (var i = 0; i < a.externalSubtitles.length; i++) {
    if (a.externalSubtitles[i] != b.externalSubtitles[i]) return true;
  }
  return false;
}
