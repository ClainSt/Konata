import 'dart:math' as math;

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'library_catalog_identity.dart';
import 'library_catalog_sync_models.dart';
import 'library_catalog_sync_writer.dart';
import 'sync_models.dart';
import 'sync_work_aliases.dart';

export 'library_catalog_sync_models.dart';

/// 媒体库目录与整理状态同步切片贡献者（`sliceId: 'library_catalog_slice'`）。
///
/// 基于 `WorkDao` 与 `library.db` 全表集合，完整支持全量作品目录直通、合集编组、
/// 标签、人工锁定态与软删除墓碑同步；严格执行 `ArtworkRef.localCustom -> null` 序列化铁律。
final class LibraryCatalogSyncSlice implements SyncSliceContributor<LibraryCatalogMergePlan> {
  /// 创建绑定 `library.db` 的媒体库目录同步切片实例。
  const LibraryCatalogSyncSlice({required LibraryDatabase this._libraryDb, this._nowMs});

  /// 创建仅用于元数据声明与纯函数合并规划的未绑定切片实例。
  const LibraryCatalogSyncSlice.unbound() : _libraryDb = null, _nowMs = null;

  /// 切片稳定唯一标识。
  static const String id = 'library_catalog_slice';

  final LibraryDatabase? _libraryDb;
  final int Function()? _nowMs;

  @override
  String get sliceId => id;

  @override
  String get displayName => '媒体库与整理元数据';

  @override
  int get schemaVersion => 1;

  @override
  Future<SyncSlicePayload> exportSlice({required String localDeviceId}) async {
    final db = _libraryDb;
    if (db == null) {
      throw StateError('LibraryCatalogSyncSlice 未绑定 LibraryDatabase，无法执行导出');
    }

    final sources = db.mediaSources.listAll(includeDeleted: true);
    final series = db.seriesGroups.listAll(includeDeleted: true);
    final works = db.works.listAllWithTombstones();
    final variants = db.mediaVariants.listAll(includeDeleted: true);

    // 批量读取子表，保留旧实现的父级过滤及墓碑语义，避免逐作品查询。
    final workIds = works.map((work) => work.id).toSet();
    final sourceIds = sources.map((source) => source.id).toSet();
    final episodes = db.episodes.listAll(includeDeleted: true).where((episode) => workIds.contains(episode.workId));
    final ignored = db.ignoredFolders
        .listAll(includeDeleted: true)
        .where((folder) => sourceIds.contains(folder.sourceId));

    final syncSources = <SyncLibrarySourceItem>[
      for (final s in sources) SyncLibrarySourceItem.fromRecord(s, fallbackDeviceId: localDeviceId),
    ]..sort((a, b) => a.id.compareTo(b.id));

    final syncSeries = <SyncLibrarySeriesItem>[
      for (final g in series) SyncLibrarySeriesItem.fromRecord(g, fallbackDeviceId: localDeviceId),
    ]..sort((a, b) => a.id.compareTo(b.id));

    final protectedFields = <({String id, String field})>{};
    void protect(WorkRecord work, ArtworkSlot slot, ArtworkRef? ref) {
      if (ref is LocalCustomArtworkRef && ref.locked) {
        protectedFields.add((id: work.id.value, field: slot.name));
      }
    }

    for (final work in works) {
      protect(work, ArtworkSlot.poster, work.posterRef);
      protect(work, ArtworkSlot.backdrop, work.backdropRef);
      protect(work, ArtworkSlot.portraitBackdrop, work.portraitBackdropRef);
      protect(work, ArtworkSlot.logo, work.logoRef);
    }

    final syncWorks = <SyncLibraryWorkItem>[
      for (final w in works) SyncLibraryWorkItem.fromRecord(w, fallbackDeviceId: localDeviceId),
    ]..sort((a, b) => a.id.compareTo(b.id));

    final syncEpisodes = <SyncLibraryEpisodeItem>[
      for (final e in episodes) SyncLibraryEpisodeItem.fromRecord(e, fallbackDeviceId: localDeviceId),
    ]..sort((a, b) => a.id.compareTo(b.id));

    final syncVariants = <SyncLibraryVariantItem>[
      for (final v in variants) SyncLibraryVariantItem.fromRecord(v, fallbackDeviceId: localDeviceId),
    ]..sort((a, b) => a.id.compareTo(b.id));

    final syncIgnored = _effectiveIgnoredFolders([
      for (final f in ignored) SyncLibraryIgnoredFolderItem.fromRecord(f, fallbackDeviceId: localDeviceId),
    ]);

    final now = _nowMs?.call() ?? DateTime.now().millisecondsSinceEpoch;
    return SyncSlicePayload(
      sliceId: sliceId,
      schemaVersion: schemaVersion,
      exportedAtMs: now,
      sourceDeviceId: localDeviceId,
      localProtectedFields: Set.unmodifiable(protectedFields),
      data: <String, Object?>{
        'mediaSources': <Map<String, Object?>>[for (final s in syncSources) s.toJson()],
        'seriesGroups': <Map<String, Object?>>[for (final g in syncSeries) g.toJson()],
        'works': <Map<String, Object?>>[for (final w in syncWorks) w.toJson()],
        'episodes': <Map<String, Object?>>[for (final e in syncEpisodes) e.toJson()],
        'variants': <Map<String, Object?>>[for (final v in syncVariants) v.toJson()],
        'ignoredFolders': <Map<String, Object?>>[for (final f in syncIgnored) f.toJson()],
      },
    );
  }

  @override
  SyncMergePlan<LibraryCatalogMergePlan> planMerge({
    required SyncSlicePayload local,
    required SyncSlicePayload remote,
  }) {
    final localCatalog = _parseCatalog(local.data);
    final remoteCatalog = _parseCatalog(remote.data);
    _validateCatalogRelations(remoteCatalog);

    var insertCount = 0;
    var updateCount = 0;
    var deleteCount = 0;
    var skippedCount = 0;

    // 1. 媒体源按 ID -> 归一化协议地址 去重合并，守护本机已有媒体源 ID。
    final localSourceById = <String, SyncLibrarySourceItem>{for (final s in localCatalog.sources) s.id: s};
    final sourceAliases = _sourceAliases(localCatalog, remoteCatalog);
    final sourceRemap = <String, String>{};
    final sourcesToUpsert = <SyncLibrarySourceItem>[];

    for (final src in remoteCatalog.sources) {
      final matched = localSourceById[src.id] ?? sourceAliases[src.id];
      if (matched != null &&
          (matched.kind == MediaSourceKind.cloudDrive || src.kind == MediaSourceKind.cloudDrive) &&
          matched.normalizedLocationKey != src.normalizedLocationKey) {
        throw const FormatException('云盘媒体源身份冲突，拒绝合并');
      }
      if (matched == null) {
        sourceRemap[src.id] = src.id;
        localSourceById[src.id] = src;
        if (!src.isDeleted) {
          insertCount++;
        } else {
          skippedCount++;
        }
        sourcesToUpsert.add(src);
        continue;
      }
      sourceRemap[src.id] = matched.id;
      final merged = _mergeSource(matched, src);
      if (_sourceChanged(matched, merged)) {
        if (!matched.isDeleted && merged.isDeleted) {
          deleteCount++;
        } else {
          updateCount++;
        }
        sourcesToUpsert.add(merged);
        localSourceById[merged.id] = merged;
      } else {
        skippedCount++;
      }
    }

    _validateSourceRemap(remoteCatalog, sourceRemap);
    final variantPaths = CatalogVariantPaths(localSourceById.values);
    final remoteActivePaths = _validateActiveVariantPaths(remoteCatalog, sourceRemap, variantPaths);
    _validateActiveVariantPaths(localCatalog, const {}, variantPaths);

    // 2. 系列编组按 ID -> TMDB Collection -> 归一化标题 去重合并。
    final localSeriesById = <String, SyncLibrarySeriesItem>{for (final g in localCatalog.series) g.id: g};
    final byCollection = catalogAliases(
      local: localCatalog.series,
      remote: remoteCatalog.series,
      id: (row) => row.id,
      deleted: (row) => row.isDeleted,
      key: (row) => row.tmdbCollectionId,
    );
    final byTitle = catalogAliases(
      local: localCatalog.series,
      remote: remoteCatalog.series,
      id: (row) => row.id,
      deleted: (row) => row.isDeleted,
      key: (row) => SyncSanitizer.normalizeTitleKey(row.title),
    );
    final seriesRemap = <String, String>{};
    final seriesToUpsert = <SyncLibrarySeriesItem>[];

    for (final group in remoteCatalog.series) {
      final named = byTitle[group.id];
      final matched =
          localSeriesById[group.id] ??
          byCollection[group.id] ??
          (named?.tmdbCollectionId != null &&
                  group.tmdbCollectionId != null &&
                  named!.tmdbCollectionId != group.tmdbCollectionId
              ? null
              : named);
      if (matched == null) {
        seriesRemap[group.id] = group.id;
        localSeriesById[group.id] = group;
        if (!group.isDeleted) {
          insertCount++;
        } else {
          skippedCount++;
        }
        seriesToUpsert.add(group);
        continue;
      }
      seriesRemap[group.id] = matched.id;
      final merged = _mergeSeries(matched, group);
      if (_seriesChanged(matched, merged)) {
        if (!matched.isDeleted && merged.isDeleted) {
          deleteCount++;
        } else {
          updateCount++;
        }
        seriesToUpsert.add(merged);
        localSeriesById[merged.id] = merged;
      } else {
        skippedCount++;
      }
    }

    // 3. 作品按跨源强身份聚类与 ID 合并（涵盖标题、匹配、标签、合集与全部锁）。
    final aliasUnion = SyncWorkAliases();
    for (final w in localCatalog.works) {
      aliasUnion.register(w.canonicalWorkKey, w.secondaryWorkKeys);
    }
    for (final w in remoteCatalog.works) {
      aliasUnion.register(w.canonicalWorkKey, w.secondaryWorkKeys);
    }

    final localWorkById = <String, SyncLibraryWorkItem>{for (final w in localCatalog.works) w.id: w};
    late final workAliases = catalogAliases(
      local: localCatalog.works,
      remote: remoteCatalog.works,
      id: (row) => row.id,
      deleted: (row) => row.isDeleted,
      key: (row) =>
          row.canonicalWorkKey.isEmpty ? null : aliasUnion.resolve(row.canonicalWorkKey, row.secondaryWorkKeys),
    );
    final workRemap = <String, String>{};
    final worksToUpsert = <SyncLibraryWorkItem>[];
    final droppedRemoteWorkIds = <String>{};

    for (final remoteWork in remoteCatalog.works) {
      final remappedSeriesId = remoteWork.seriesId == null
          ? null
          : (seriesRemap[remoteWork.seriesId!] ?? remoteWork.seriesId);
      final incoming = remoteWork.copyWith(seriesId: remappedSeriesId, clearSeriesId: remappedSeriesId == null);
      final matched = localWorkById[incoming.id] ?? workAliases[incoming.id];
      if (matched == null) {
        workRemap[incoming.id] = incoming.id;
        localWorkById[incoming.id] = incoming;
        if (incoming.isDeleted) {
          droppedRemoteWorkIds.add(incoming.id);
          skippedCount++;
        } else {
          insertCount++;
        }
        worksToUpsert.add(incoming);
        continue;
      }

      workRemap[incoming.id] = matched.id;
      final merged = _mergeWork(matched, incoming, local.localProtectedFields);
      if (merged.isDeleted) {
        droppedRemoteWorkIds.add(incoming.id);
      }
      if (_workChanged(matched, merged)) {
        if (!matched.isDeleted && merged.isDeleted) {
          deleteCount++;
        } else if (matched.isDeleted && !merged.isDeleted) {
          insertCount++;
        } else {
          updateCount++;
        }
        worksToUpsert.add(merged);
        localWorkById[merged.id] = merged;
      } else {
        skippedCount++;
      }
    }

    // 4. 逻辑剧集与特典对齐合并。
    final localEpById = <String, SyncLibraryEpisodeItem>{for (final e in localCatalog.episodes) e.id: e};
    // 同名同号特典的跨端键也可能相同，只有文件身份一致才允许对齐不同编号。
    late final localExtraPaths = _extraPaths(localCatalog, variantPaths, const {});
    late final remoteExtraPaths = _extraPaths(remoteCatalog, variantPaths, sourceRemap);
    (String, (String, String)?)? aliasKey(SyncLibraryEpisodeItem row, {required bool remote}) {
      final workId = remote ? workRemap[row.workId]! : row.workId;
      final slot = _episodeSlotKey(workId, row);
      if (row.category != EpisodeCategory.extra) return (slot, null);
      final path = (remote ? remoteExtraPaths : localExtraPaths)[row.id];
      return path == null ? null : (slot, path);
    }

    // 分集标识与作品归属都命中时，无需构造整库的分集槽位键。
    late final episodeAliases = catalogAliases(
      local: localCatalog.episodes,
      remote: remoteCatalog.episodes,
      id: (row) => row.id,
      deleted: (row) => row.isDeleted,
      key: (row) => aliasKey(row, remote: false),
      remoteKey: (row) => aliasKey(row, remote: true),
    );
    // 同一集的多个有效文件仍共用逻辑分集，已明确移除的编号不参与槽位复用。
    late final retiringEpisodeIds = {
      for (final row in remoteCatalog.episodes)
        if (row.isDeleted) row.id,
    };
    late final activeSlots = {
      for (final row in localCatalog.episodes)
        if (row.category != EpisodeCategory.extra && !row.isDeleted && !retiringEpisodeIds.contains(row.id))
          _episodeSlotKey(row.workId, row): row.id,
    };
    final episodeRemap = <String, String>{};
    final episodesToUpsert = <SyncLibraryEpisodeItem>[];

    for (final ep in remoteCatalog.episodes) {
      final targetWorkId = workRemap[ep.workId]!;
      final incoming = ep.workId == targetWorkId ? ep : ep.copyWith(workId: targetWorkId);
      late final slotKey = _episodeSlotKey(targetWorkId, incoming);
      final existingById = localEpById[incoming.id];
      final matched = (existingById != null && existingById.workId == targetWorkId)
          ? existingById
          : (ep.isDeleted || ep.category == EpisodeCategory.extra ? null : localEpById[activeSlots[slotKey]]) ??
                episodeAliases[ep.id];

      if (matched == null) {
        final safeId = localEpById.containsKey(incoming.id) ? '$targetWorkId::${incoming.id}' : incoming.id;
        if (localEpById.containsKey(safeId)) {
          throw const FormatException('分集备用编号已被其他分集占用，无法安全合并');
        }
        final created = incoming.copyWith(id: safeId);
        episodeRemap[ep.id] = safeId;
        localEpById[safeId] = created;
        if (!created.isDeleted && created.category != EpisodeCategory.extra) activeSlots[slotKey] = safeId;
        if (!created.isDeleted && !droppedRemoteWorkIds.contains(ep.workId)) {
          insertCount++;
        } else {
          skippedCount++;
        }
        episodesToUpsert.add(created);
        continue;
      }

      episodeRemap[ep.id] = matched.id;
      final merged = _mergeEpisode(matched, incoming);
      if (_episodeChanged(matched, merged)) {
        if (!matched.isDeleted && merged.isDeleted) {
          deleteCount++;
        } else {
          updateCount++;
        }
        episodesToUpsert.add(merged);
        localEpById[merged.id] = merged;
      } else {
        skippedCount++;
      }
    }

    // 5. 物理文件变体与人工映射锁对齐合并。
    final localVarById = <String, SyncLibraryVariantItem>{for (final v in localCatalog.variants) v.id: v};
    // 解析与派生标识均已验证唯一性。同一路径只需顺序遍历，无需为每个文件分配集合。
    final localVarIdsByPath = <(String, String), List<String>>{};
    final remoteRetiredIds = <String>{};
    final reusedPaths = <(String, String)>{};
    for (final variant in remoteCatalog.variants) {
      if (!variant.isDeleted && !droppedRemoteWorkIds.contains(variant.workId)) {
        continue;
      }
      final key = variantPaths.key(variant, sourceRemap[variant.sourceId]);
      if (!remoteActivePaths.contains(key)) continue;
      // 原路径已经有另一条有效文件，旧删除记录只能按自身编号同步。
      reusedPaths.add(key);
      remoteRetiredIds.add(variant.id);
    }
    for (final variant in localCatalog.variants) {
      localVarIdsByPath.putIfAbsent(variantPaths.key(variant), () => []).add(variant.id);
    }
    final variantsToUpsert = <SyncLibraryVariantItem>[];
    late final activeLocalEpisodes = <String>{
      for (final ep in localCatalog.episodes)
        if (!ep.isDeleted) ep.id,
    };
    late final activeRemoteEpisodes = <String>{
      for (final ep in remoteCatalog.episodes)
        if (!ep.isDeleted) episodeRemap[ep.id]!,
    };

    for (final v in remoteCatalog.variants) {
      final targetWorkId = workRemap[v.workId]!;
      final targetSourceId = sourceRemap[v.sourceId]!;
      final targetEpId = v.episodeId == null ? null : (episodeRemap[v.episodeId!] ?? v.episodeId);
      final incoming = v.workId == targetWorkId && v.sourceId == targetSourceId && v.episodeId == targetEpId
          ? v
          : v.copyWith(
              workId: targetWorkId,
              episodeId: targetEpId,
              clearEpisodeId: targetEpId == null,
              sourceId: targetSourceId,
            );
      final pathKey = variantPaths.key(incoming);
      final pathIds = localVarIdsByPath[pathKey] ?? const <String>[];
      final matched = _matchVariant(
        incoming,
        !reusedPaths.contains(pathKey)
            ? pathIds
            : remoteRetiredIds.contains(incoming.id)
            ? const []
            : [
                for (final id in pathIds)
                  if (!remoteRetiredIds.contains(id) && !localVarById[id]!.isDeleted) id,
              ],
        localVarById,
        localWorkById,
      );

      if (matched == null) {
        final safeId = localVarById.containsKey(incoming.id) ? '$targetSourceId::${incoming.id}' : incoming.id;
        if (localVarById.containsKey(safeId)) {
          throw const FormatException('变体派生标识已被其他物理文件占用');
        }
        final created = incoming.copyWith(id: safeId);
        localVarById[safeId] = created;
        if (!created.isDeleted && !droppedRemoteWorkIds.contains(v.workId)) {
          insertCount++;
        } else {
          skippedCount++;
        }
        variantsToUpsert.add(created);
        continue;
      }

      if (matched.remoteFileId != null &&
          incoming.remoteFileId != null &&
          matched.remoteFileId != incoming.remoteFileId) {
        throw const FormatException('远端文件标识冲突，拒绝合并');
      }
      // 已移除作品的旧关联不能覆盖仍有效的新归属，双向合并采用同一规则。
      bool? preferRemoteRelation;
      if (matched.workId != incoming.workId) {
        final localParent = localWorkById[matched.workId];
        final remoteParent = localWorkById[incoming.workId];
        if (localParent?.isDeleted == true && remoteParent?.isDeleted == false && !incoming.isDeleted) {
          preferRemoteRelation = true;
        } else if (remoteParent?.isDeleted == true && localParent?.isDeleted == false && !matched.isDeleted) {
          preferRemoteRelation = false;
        }
      } else if (matched.episodeId != incoming.episodeId &&
          !matched.isDeleted &&
          !incoming.isDeleted &&
          !matched.mappingLocked &&
          !incoming.mappingLocked &&
          _compareVariantRelationVersion(matched, incoming) == 0) {
        // 同一文件的同版本映射有分歧时，优先保留能区分两条同名特典的一端。
        final left = localEpById[matched.episodeId];
        final right = localEpById[incoming.episodeId];
        if (left != null &&
            right != null &&
            left.category == EpisodeCategory.extra &&
            right.category == EpisodeCategory.extra &&
            _episodeSlotKey(left.workId, left) == _episodeSlotKey(right.workId, right)) {
          final localHasBoth = activeLocalEpisodes.contains(right.id);
          final remoteHasBoth = activeRemoteEpisodes.contains(left.id);
          if (localHasBoth != remoteHasBoth) preferRemoteRelation = remoteHasBoth;
        }
      }
      final merged = _mergeVariant(matched, incoming, localEpById, preferRemoteRelation: preferRemoteRelation);
      if (_variantChanged(matched, merged)) {
        if (!matched.isDeleted && merged.isDeleted) {
          deleteCount++;
        } else {
          updateCount++;
        }
        variantsToUpsert.add(merged);
        localVarById[merged.id] = merged;
      } else {
        skippedCount++;
      }
    }

    // 6. 忽略目录合并。
    final localIgnoredByKey = {for (final f in localCatalog.ignoredFolders) _ignoredKey(f): f};
    final ignoredToUpsert = <SyncLibraryIgnoredFolderItem>[];

    final remappedIgnored = <SyncLibraryIgnoredFolderItem>[];
    for (final f in remoteCatalog.ignoredFolders) {
      final targetSourceId = sourceRemap[f.sourceId]!;
      remappedIgnored.add(f.copyWith(id: '$targetSourceId::${f.relativePath}', sourceId: targetSourceId));
    }
    for (final incoming in _effectiveIgnoredFolders(remappedIgnored)) {
      final key = _ignoredKey(incoming);
      final matched = localIgnoredByKey[key];
      if (matched == null) {
        localIgnoredByKey[key] = incoming;
        if (!incoming.isDeleted) {
          insertCount++;
        } else {
          skippedCount++;
        }
        ignoredToUpsert.add(incoming);
        continue;
      }
      final pickIncoming = incoming.effectiveTimestampMs > matched.effectiveTimestampMs;
      if (pickIncoming && matched.deletedAtMs != incoming.deletedAtMs) {
        final next = incoming.copyWith(id: matched.id, sourceId: matched.sourceId);
        if (!matched.isDeleted && next.isDeleted) {
          deleteCount++;
        } else {
          updateCount++;
        }
        ignoredToUpsert.add(next);
        localIgnoredByKey[key] = next;
      } else {
        skippedCount++;
      }
    }

    _validateVariantEpisodeRelations(localVarById.values, localEpById, localWorkById);

    // 用合并后的最终归属计算父墓碑级联；预览与实际写入采用同一批作品。
    final reconcileWorkIds = <String>{};
    // 只有遇到已删除作品下的活跃子项，才需要核对原始状态并修正计数。
    late final activeLocalVariants = <String>{
      for (final v in localCatalog.variants)
        if (!v.isDeleted) v.id,
    };
    late final changedEpisodes = episodesToUpsert.map((e) => e.id).toSet();
    late final changedVariants = variantsToUpsert.map((v) => v.id).toSet();
    for (final ep in localEpById.values) {
      if (ep.isDeleted || localWorkById[ep.workId]?.isDeleted != true) continue;
      reconcileWorkIds.add(ep.workId);
      if (activeLocalEpisodes.contains(ep.id)) {
        if (changedEpisodes.contains(ep.id)) updateCount--;
        deleteCount++;
      }
    }
    for (final v in localVarById.values) {
      if (v.isDeleted || localWorkById[v.workId]?.isDeleted != true) continue;
      reconcileWorkIds.add(v.workId);
      if (activeLocalVariants.contains(v.id)) {
        if (changedVariants.contains(v.id)) updateCount--;
        deleteCount++;
      }
    }
    return SyncMergePlan<LibraryCatalogMergePlan>(
      sliceId: sliceId,
      insertCount: insertCount,
      updateCount: updateCount,
      deleteCount: deleteCount,
      skippedCount: skippedCount,
      planData: LibraryCatalogMergePlan(
        reconcileWorkIds: Set<String>.unmodifiable(reconcileWorkIds),
        sourcesToUpsert: List<SyncLibrarySourceItem>.unmodifiable(sourcesToUpsert),
        seriesToUpsert: List<SyncLibrarySeriesItem>.unmodifiable(seriesToUpsert),
        worksToUpsert: List<SyncLibraryWorkItem>.unmodifiable(worksToUpsert),
        episodesToUpsert: List<SyncLibraryEpisodeItem>.unmodifiable(episodesToUpsert),
        variantsToUpsert: List<SyncLibraryVariantItem>.unmodifiable(variantsToUpsert),
        ignoredFoldersToUpsert: List<SyncLibraryIgnoredFolderItem>.unmodifiable(ignoredToUpsert),
      ),
      summaryLines: <String>['媒体库目录：新增 $insertCount 项，更新 $updateCount 项，删除 $deleteCount 项，跳过 $skippedCount 项'],
    );
  }

  /// 生成覆盖还原计划：以备份快照完整重建媒体库目录，同时按同址规则保留本机媒体源标识与安全凭据。
  SyncMergePlan<LibraryCatalogMergePlan> planOverwrite({
    required SyncSlicePayload local,
    required SyncSlicePayload remote,
  }) {
    final localCatalog = _parseCatalog(local.data);
    final remoteCatalog = _parseCatalog(remote.data, strict: true);
    _validateCatalogRelations(remoteCatalog);

    final localSourceById = <String, SyncLibrarySourceItem>{for (final s in localCatalog.sources) s.id: s};
    final sourceAliases = _sourceAliases(localCatalog, remoteCatalog);

    final sourceRemap = <String, String>{};
    final sourcesToUpsert = <SyncLibrarySourceItem>[];
    for (final src in remoteCatalog.sources) {
      final matched = localSourceById[src.id] ?? sourceAliases[src.id];
      if (matched != null &&
          (matched.kind == MediaSourceKind.cloudDrive || src.kind == MediaSourceKind.cloudDrive) &&
          matched.normalizedLocationKey != src.normalizedLocationKey) {
        throw const FormatException('云盘媒体源身份冲突，拒绝合并');
      }
      final targetId = matched?.id ?? src.id;
      // 安全存储将用户名与完整连接地址绑定，同址还原必须保留本机的原始连接信息。
      final keepConnection =
          matched != null &&
          !matched.isDeleted &&
          (src.kind == MediaSourceKind.webdav || src.kind == MediaSourceKind.smb) &&
          matched.normalizedLocationKey == src.normalizedLocationKey;
      sourceRemap[src.id] = targetId;
      sourcesToUpsert.add(
        SyncLibrarySourceItem(
          id: targetId,
          canonicalKey: src.canonicalKey,
          kind: src.kind,
          label: src.label,
          location: keepConnection ? matched.location : src.location,
          username: keepConnection ? matched.username : src.username,
          createdAtMs: src.createdAtMs,
          updatedAtMs: src.updatedAtMs,
          sourceDeviceId: src.sourceDeviceId,
          deletedAtMs: src.deletedAtMs,
        ),
      );
    }

    _validateSourceRemap(remoteCatalog, sourceRemap);
    _validateActiveVariantPaths(remoteCatalog, sourceRemap, CatalogVariantPaths(sourcesToUpsert));
    final variantsToUpsert = <SyncLibraryVariantItem>[
      for (final v in remoteCatalog.variants) v.copyWith(sourceId: sourceRemap[v.sourceId] ?? v.sourceId),
    ];
    final localIgnoredByKey = {for (final folder in localCatalog.ignoredFolders) _ignoredKey(folder): folder};
    final remappedIgnored = <SyncLibraryIgnoredFolderItem>[];
    for (final folder in remoteCatalog.ignoredFolders) {
      final targetSourceId = sourceRemap[folder.sourceId] ?? folder.sourceId;
      final matched = localIgnoredByKey[(targetSourceId, folder.relativePath)];
      remappedIgnored.add(
        folder.copyWith(id: matched?.id ?? '$targetSourceId::${folder.relativePath}', sourceId: targetSourceId),
      );
    }
    final ignoredToUpsert = _effectiveIgnoredFolders(remappedIgnored);

    final deletedWorks = {
      for (final w in remoteCatalog.works)
        if (w.isDeleted) w.id,
    };
    final localDeletedWorks = {
      for (final w in localCatalog.works)
        if (w.isDeleted) w.id,
    };
    var inserted = 0, updated = 0, removed = 0;
    // 用重映射后的主键分表计算差集，避免同址媒体源、不同表同名主键造成误报。
    void count(Iterable<String> before, Iterable<String> after) {
      final oldIds = before.toSet();
      for (final id in after.toSet()) {
        if (oldIds.remove(id)) {
          updated++;
        } else {
          inserted++;
        }
      }
      removed += oldIds.length;
    }

    count(
      localCatalog.sources.where((s) => !s.isDeleted).map((s) => s.id),
      sourcesToUpsert.where((s) => !s.isDeleted).map((s) => s.id),
    );
    count(
      localCatalog.series.where((s) => !s.isDeleted).map((s) => s.id),
      remoteCatalog.series.where((s) => !s.isDeleted).map((s) => s.id),
    );
    count(
      localCatalog.works.where((w) => !w.isDeleted).map((w) => w.id),
      remoteCatalog.works.where((w) => !w.isDeleted).map((w) => w.id),
    );
    count(
      localCatalog.episodes.where((e) => !e.isDeleted && !localDeletedWorks.contains(e.workId)).map((e) => e.id),
      remoteCatalog.episodes.where((e) => !e.isDeleted && !deletedWorks.contains(e.workId)).map((e) => e.id),
    );
    count(
      localCatalog.variants.where((v) => !v.isDeleted && !localDeletedWorks.contains(v.workId)).map((v) => v.id),
      variantsToUpsert.where((v) => !v.isDeleted && !deletedWorks.contains(v.workId)).map((v) => v.id),
    );
    count(
      localCatalog.ignoredFolders.where((f) => !f.isDeleted).map((f) => f.id),
      ignoredToUpsert.where((f) => !f.isDeleted).map((f) => f.id),
    );

    return SyncMergePlan<LibraryCatalogMergePlan>(
      sliceId: sliceId,
      insertCount: inserted,
      updateCount: updated,
      deleteCount: removed,
      skippedCount: 0,
      planData: LibraryCatalogMergePlan(
        sourcesToUpsert: List<SyncLibrarySourceItem>.unmodifiable(sourcesToUpsert),
        seriesToUpsert: List<SyncLibrarySeriesItem>.unmodifiable(remoteCatalog.series),
        worksToUpsert: List<SyncLibraryWorkItem>.unmodifiable(remoteCatalog.works),
        episodesToUpsert: List<SyncLibraryEpisodeItem>.unmodifiable(remoteCatalog.episodes),
        variantsToUpsert: List<SyncLibraryVariantItem>.unmodifiable(variantsToUpsert),
        ignoredFoldersToUpsert: List<SyncLibraryIgnoredFolderItem>.unmodifiable(ignoredToUpsert),
        clearExistingBeforeApply: true,
        reconcileWorkIds: Set<String>.unmodifiable(deletedWorks),
      ),
      summaryLines: <String>['媒体库目录（覆盖还原）：恢复 ${inserted + updated} 条有效记录，移除 $removed 条'],
    );
  }

  @override
  SyncApplyCompletion applyMergePlan(SyncTransactionContext tx, SyncMergePlan<LibraryCatalogMergePlan> plan) {
    final data = plan.planData;
    final hasAnyWork =
        plan.hasChanges ||
        data.sourcesToUpsert.isNotEmpty ||
        data.seriesToUpsert.isNotEmpty ||
        data.worksToUpsert.isNotEmpty ||
        data.episodesToUpsert.isNotEmpty ||
        data.variantsToUpsert.isNotEmpty ||
        data.ignoredFoldersToUpsert.isNotEmpty ||
        data.reconcileWorkIds.isNotEmpty ||
        data.clearExistingBeforeApply;
    if (!hasAnyWork) {
      return SyncApplyCompletion.completed;
    }
    final db = _libraryDb;
    if (db == null) {
      throw StateError('LibraryCatalogSyncSlice 未绑定 LibraryDatabase，无法应用合并计划');
    }

    final handle = tx.rawHandleFor('library');
    if (handle is! SqliteTransaction) {
      throw StateError('目录同步缺少宿主写事务');
    }
    applyLibraryCatalogTransaction(db, handle, tx, data);
    return SyncApplyCompletion.completed;
  }

  static void _validateCatalogRelations(_ParsedCatalog catalog) {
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

  static void _validateVariantEpisodeRelations(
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

  static Map<String, SyncLibrarySourceItem> _sourceAliases(_ParsedCatalog local, _ParsedCatalog remote) {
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
  static void _validateSourceRemap(_ParsedCatalog catalog, Map<String, String> sourceRemap) {
    final locations = <String, String>{};
    for (final source in catalog.sources) {
      final target = sourceRemap[source.id]!;
      final location = source.normalizedLocationKey;
      if (locations.putIfAbsent(target, () => location) != location) {
        throw const FormatException('不同地址的媒体源映射到同一本机源，请核对媒体源地址后重试');
      }
    }
  }

  static Set<(String, String)> _validateActiveVariantPaths(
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
  static Map<String, (String, String)> _extraPaths(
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

  static _ParsedCatalog _parseCatalog(Map<String, Object?> data, {bool strict = false}) {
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

  static (String, String) _ignoredKey(SyncLibraryIgnoredFolderItem folder) => (folder.sourceId, folder.relativePath);

  /// 同一源下的精确目录路径是扫描规则的身份。历史别名只要仍有活跃行，
  /// 该路径就仍被忽略；全部删除后才选择最新墓碑，避免别名墓碑误删有效规则。
  static List<SyncLibraryIgnoredFolderItem> _effectiveIgnoredFolders(Iterable<SyncLibraryIgnoredFolderItem> folders) {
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

  static SyncLibrarySourceItem _mergeSource(SyncLibrarySourceItem local, SyncLibrarySourceItem remote) {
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

  static SyncLibrarySeriesItem _mergeSeries(SyncLibrarySeriesItem local, SyncLibrarySeriesItem remote) {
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

  static SyncLibraryWorkItem _mergeWork(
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

  static SyncLibraryEpisodeItem _mergeEpisode(SyncLibraryEpisodeItem local, SyncLibraryEpisodeItem remote) {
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

  static SyncLibraryVariantItem? _matchVariant(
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

  static SyncLibraryVariantItem _mergeVariant(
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
        ? (local.workLocked != remote.workLocked
              ? remote.workLocked
              : _compareVariantRelationVersion(remote, local) > 0)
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
  static int _compareVariantDeletionVersion(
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

  static int _compareSameWorkMapping(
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

  static int _compareVariantRelationVersion(SyncLibraryVariantItem a, SyncLibraryVariantItem b) {
    final timeOrder = a.effectiveTimestampMs.compareTo(b.effectiveTimestampMs);
    if (timeOrder != 0) return timeOrder;
    final deviceOrder = a.sourceDeviceId.compareTo(b.sourceDeviceId);
    if (deviceOrder != 0) return deviceOrder;
    return a.workId.compareTo(b.workId);
  }

  static String _episodeSlotKey(String workId, SyncLibraryEpisodeItem ep) {
    if (ep.category == EpisodeCategory.main && ep.episodeNumber != null) {
      return '$workId::main::s${ep.seasonNumber}::e${ep.episodeNumber}::${ep.episodeNumberEnd ?? ''}';
    }
    if (ep.category == EpisodeCategory.extra) {
      return '$workId::extra::${ep.extraType?.name ?? ''}::${ep.episodeNumber ?? ''}::${SyncSanitizer.normalizeTitleKey(ep.title ?? '')}';
    }
    return '$workId::single::${ep.category.name}::${SyncSanitizer.normalizeTitleKey(ep.title ?? '')}';
  }

  static int _workRichness(SyncLibraryWorkItem w) {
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

  static String _pickPreferredWorkKey(List<String> keys) {
    for (final k in keys) {
      if (k.startsWith('tmdb:')) return k;
    }
    for (final k in keys) {
      if (k.startsWith('bgm:')) return k;
    }
    return keys.isEmpty ? '' : keys.first;
  }

  // 展示内容相同也要保存较新的版本，防止迟到的旧删除记录生效。
  static bool _sourceChanged(SyncLibrarySourceItem a, SyncLibrarySourceItem b) {
    return a.updatedAtMs != b.updatedAtMs ||
        a.label != b.label ||
        a.location != b.location ||
        a.username != b.username ||
        a.deletedAtMs != b.deletedAtMs;
  }

  static bool _seriesChanged(SyncLibrarySeriesItem a, SyncLibrarySeriesItem b) {
    return a.updatedAtMs != b.updatedAtMs ||
        a.title != b.title ||
        a.tmdbCollectionId != b.tmdbCollectionId ||
        a.rootFolderHint != b.rootFolderHint ||
        a.deletedAtMs != b.deletedAtMs;
  }

  static bool _workChanged(SyncLibraryWorkItem a, SyncLibraryWorkItem b) {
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

  static bool _episodeChanged(SyncLibraryEpisodeItem a, SyncLibraryEpisodeItem b) {
    return a.updatedAtMs != b.updatedAtMs ||
        a.episodeNumber != b.episodeNumber ||
        a.episodeNumberEnd != b.episodeNumberEnd ||
        a.extraType != b.extraType ||
        a.title != b.title ||
        a.overview != b.overview ||
        a.stillPath != b.stillPath ||
        a.deletedAtMs != b.deletedAtMs;
  }

  static bool _variantChanged(SyncLibraryVariantItem a, SyncLibraryVariantItem b) {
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
}

final class _ParsedCatalog {
  const _ParsedCatalog({
    required this.sources,
    required this.series,
    required this.works,
    required this.episodes,
    required this.variants,
    required this.ignoredFolders,
  });

  final List<SyncLibrarySourceItem> sources;
  final List<SyncLibrarySeriesItem> series;
  final List<SyncLibraryWorkItem> works;
  final List<SyncLibraryEpisodeItem> episodes;
  final List<SyncLibraryVariantItem> variants;
  final List<SyncLibraryIgnoredFolderItem> ignoredFolders;
}
