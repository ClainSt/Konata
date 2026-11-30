import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'library_catalog_sync_models.dart';
import 'sync_models.dart';

/// 在宿主已开启的事务内执行目录合并，不另开事务。
void applyLibraryCatalogTransaction(
  LibraryDatabase db,
  SqliteTransaction libTx,
  SyncTransactionContext txCtx,
  LibraryCatalogMergePlan data,
) {
  if (data.clearExistingBeforeApply) {
    final keepSourceIds = <String>{for (final s in data.sourcesToUpsert) s.id};
    for (final v in db.mediaVariants.listAll()) {
      db.mediaVariants.upsertInTx(
        libTx,
        MediaVariantRecord(
          id: v.id,
          canonicalKey: v.canonicalKey,
          workId: v.workId,
          episodeId: v.episodeId,
          sourceId: v.sourceId,
          relativePath: v.relativePath,
          fileName: v.fileName,
          fileSize: v.fileSize,
          remoteFileId: v.remoteFileId,
          assetKind: v.assetKind,
          releaseGroup: v.releaseGroup,
          subtitleGroup: v.subtitleGroup,
          videoCodec: v.videoCodec,
          bitDepth: v.bitDepth,
          resolution: v.resolution,
          audioCodec: v.audioCodec,
          externalSubtitles: v.externalSubtitles,
          mappingLocked: v.mappingLocked,
          workLocked: v.workLocked,
          assetScope: v.assetScope,
          scopeLocked: v.scopeLocked,
          updatedAtMs: txCtx.appliedAtMs,
          sourceDeviceId: txCtx.localDeviceId,
          deletedAtMs: txCtx.appliedAtMs,
        ),
      );
    }
    for (final w in db.works.listAll()) {
      for (final ep in db.episodes.listByWork(w.id)) {
        db.episodes.upsertInTx(
          libTx,
          EpisodeRecord(
            id: ep.id,
            canonicalKey: ep.canonicalKey,
            workId: ep.workId,
            seasonNumber: ep.seasonNumber,
            episodeNumber: ep.episodeNumber,
            episodeNumberEnd: ep.episodeNumberEnd,
            category: ep.category,
            extraType: ep.extraType,
            title: ep.title,
            overview: ep.overview,
            stillPath: ep.stillPath,
            updatedAtMs: txCtx.appliedAtMs,
            sourceDeviceId: txCtx.localDeviceId,
            deletedAtMs: txCtx.appliedAtMs,
          ),
        );
      }
      db.works.upsertInTx(
        libTx,
        WorkRecord(
          id: w.id,
          canonicalKey: w.canonicalKey,
          tmdbId: w.tmdbId,
          tmdbMediaType: w.tmdbMediaType,
          bangumiId: w.bangumiId,
          tvdbId: w.tvdbId,
          matchedSeason: w.matchedSeason,
          title: w.title,
          originalTitle: w.originalTitle,
          year: w.year,
          overview: w.overview,
          posterRef: w.posterRef,
          posterFallback: w.posterFallback,
          bangumiPosterPath: w.bangumiPosterPath,
          backdropRef: w.backdropRef,
          portraitBackdropRef: w.portraitBackdropRef,
          logoRef: w.logoRef,
          voteAverage: w.voteAverage,
          bangumiScore: w.bangumiScore,
          folderTmdbHint: w.folderTmdbHint,
          isManualLocked: w.isManualLocked,
          metadataLocked: w.metadataLocked,
          scrapeStatus: w.scrapeStatus,
          reviewReason: w.reviewReason,
          seriesId: w.seriesId,
          seriesOrder: w.seriesOrder,
          seriesLabel: w.seriesLabel,
          seriesLocked: w.seriesLocked,
          updatedAtMs: txCtx.appliedAtMs,
          sourceDeviceId: txCtx.localDeviceId,
          deletedAtMs: txCtx.appliedAtMs,
        ),
      );
    }
    for (final g in db.seriesGroups.listAll()) {
      db.seriesGroups.upsertInTx(
        libTx,
        SeriesGroupRecord(
          id: g.id,
          canonicalKey: g.canonicalKey,
          title: g.title,
          tmdbCollectionId: g.tmdbCollectionId,
          rootFolderHint: g.rootFolderHint,
          createdAtMs: g.createdAtMs,
          updatedAtMs: txCtx.appliedAtMs,
          sourceDeviceId: txCtx.localDeviceId,
          deletedAtMs: txCtx.appliedAtMs,
        ),
      );
    }
    final restoredFolderIds = {
      for (final folder in data.ignoredFoldersToUpsert) folder.id,
    };
    for (final folder in db.ignoredFolders.listAll()) {
      if (restoredFolderIds.contains(folder.id)) continue;
      db.ignoredFolders.upsertInTx(
        libTx,
        IgnoredFolderRecord(
          id: folder.id,
          canonicalKey: folder.canonicalKey,
          sourceId: folder.sourceId,
          relativePath: folder.relativePath,
          createdAtMs: folder.createdAtMs,
          updatedAtMs: txCtx.appliedAtMs,
          sourceDeviceId: txCtx.localDeviceId,
          deletedAtMs: txCtx.appliedAtMs,
        ),
      );
    }
    for (final s in db.mediaSources.listAll()) {
      if (!keepSourceIds.contains(s.id.value)) {
        db.mediaSources.upsertInTx(
          libTx,
          MediaSourceRecord(
            id: s.id,
            canonicalKey: s.canonicalKey,
            kind: s.kind,
            label: s.label,
            location: s.location,
            username: s.username,
            createdAtMs: s.createdAtMs,
            updatedAtMs: txCtx.appliedAtMs,
            sourceDeviceId: txCtx.localDeviceId,
            deletedAtMs: txCtx.appliedAtMs,
          ),
        );
      }
    }
  }

  // 严格按外键依赖顺序写入：media_sources -> series_groups -> works -> episodes -> media_variants -> ignored_folders。
  for (final src in data.sourcesToUpsert) {
    db.mediaSources.upsertInTx(libTx, src.toRecord());
  }
  for (final group in data.seriesToUpsert) {
    db.seriesGroups.upsertInTx(libTx, group.toRecord());
  }
  for (final work in data.worksToUpsert) {
    final existing = db.works.findById(
      WorkId.trusted(work.id),
      includeDeleted: true,
    );
    final preservePoster =
        !data.clearExistingBeforeApply &&
            work.posterRef == null &&
            existing?.posterRef is LocalCustomArtworkRef
        ? existing!.posterRef
        : null;
    final preserveBackdrop =
        !data.clearExistingBeforeApply &&
            work.backdropRef == null &&
            existing?.backdropRef is LocalCustomArtworkRef
        ? existing!.backdropRef
        : null;
    final preservePortraitBackdrop =
        !data.clearExistingBeforeApply &&
            work.portraitBackdropRef == null &&
            existing?.portraitBackdropRef is LocalCustomArtworkRef
        ? existing!.portraitBackdropRef
        : null;
    final preserveLogo =
        !data.clearExistingBeforeApply &&
            work.logoRef == null &&
            existing?.logoRef is LocalCustomArtworkRef
        ? existing!.logoRef
        : null;
    db.works.upsertInTx(
      libTx,
      work.toRecord(
        preservePosterRef: preservePoster,
        preserveBackdropRef: preserveBackdrop,
        preservePortraitBackdropRef: preservePortraitBackdrop,
        preserveLogoRef: preserveLogo,
      ),
    );
  }
  for (final ep in data.episodesToUpsert) {
    db.episodes.upsertInTx(libTx, ep.toRecord());
  }
  for (final v in data.variantsToUpsert) {
    db.mediaVariants.upsertInTx(libTx, v.toRecord());
  }
  // 完成归属重映射后再收敛父墓碑，避免删除已合并到其他作品的资源。
  for (final id in data.reconcileWorkIds) {
    db.works.reconcileDeletedRelationsInTx(libTx, WorkId.trusted(id));
  }
  final activeIgnoredByKey = <(String, String), List<IgnoredFolderRecord>>{};
  if (data.ignoredFoldersToUpsert.any((folder) => folder.isDeleted)) {
    for (final row in db.ignoredFolders.listAll()) {
      final key = (
        row.sourceId.value,
        SyncSanitizer.normalizeRelativePath(row.relativePath),
      );
      (activeIgnoredByKey[key] ??= []).add(row);
    }
  }
  for (final folder in data.ignoredFoldersToUpsert) {
    if (folder.isDeleted) {
      for (final alias
          in activeIgnoredByKey[(folder.sourceId, folder.relativePath)] ??
              const <IgnoredFolderRecord>[]) {
        if (alias.id == folder.id) continue;
        db.ignoredFolders.upsertInTx(
          libTx,
          IgnoredFolderRecord(
            id: alias.id,
            canonicalKey: alias.canonicalKey,
            sourceId: alias.sourceId,
            relativePath: alias.relativePath,
            createdAtMs: alias.createdAtMs,
            updatedAtMs: folder.updatedAtMs,
            sourceDeviceId: folder.sourceDeviceId,
            deletedAtMs: folder.deletedAtMs,
          ),
        );
      }
    }
    db.ignoredFolders.upsertInTx(libTx, folder.toRecord());
  }
}
