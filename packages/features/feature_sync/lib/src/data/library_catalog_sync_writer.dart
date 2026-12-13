import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'library_catalog_sync_models.dart';
import 'sync_models.dart';

/// 只更新墓碑元数据，保留已删除行的版本、原始图片字段、外部字幕和人工锁。
void _markReplacedCatalog(
  SqliteTransaction tx,
  SyncTransactionContext context,
  LibraryCatalogMergePlan plan,
) {
  // 表名来自库内结构常量，六个目录表的主键和墓碑列同名。
  void mark(String table, {String extra = '', List<String> ids = const []}) {
    tx.execute(
      'UPDATE $table SET deleted_at_ms = ?, updated_at_ms = ?, source_device_id = ? '
      'WHERE deleted_at_ms IS NULL$extra',
      [context.appliedAtMs, context.appliedAtMs, context.localDeviceId, ...ids],
    );
    if (tx.rawDatabase.updatedRows > 0) tx.markTablesChanged({table});
  }

  void markExcept(String table, Set<String> keep) {
    if (keep.isEmpty) {
      mark(table);
      return;
    }
    // 先计算完整差集，再对需要清理的主键分批绑定，避免误删下一批保留项。
    final active = tx.select(
      'SELECT id FROM $table WHERE deleted_at_ms IS NULL',
    );
    final removed = [
      for (final row in active)
        if (!keep.contains(row['id'])) row['id'] as String,
    ];
    const limit = 500;
    for (var i = 0; i < removed.length; i += limit) {
      final chunk = removed.sublist(i, (i + limit).clamp(0, removed.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      mark(table, extra: ' AND id IN ($placeholders)', ids: chunk);
    }
  }

  mark(MediaVariantsSchema.table);
  // 分集仅清理归属有效作品的行，须先于作品本身标记。
  mark(
    EpisodesSchema.table,
    extra:
        ' AND ${EpisodesSchema.colWorkId} IN ('
        'SELECT ${WorksSchema.colId} FROM ${WorksSchema.table} '
        'WHERE ${WorksSchema.colDeletedAtMs} IS NULL)',
  );
  mark(WorksSchema.table);
  mark(SeriesGroupsSchema.table);
  markExcept(IgnoredFoldersSchema.table, {
    for (final folder in plan.ignoredFoldersToUpsert) folder.id,
  });
  markExcept(MediaSourcesSchema.table, {
    for (final src in plan.sourcesToUpsert) src.id,
  });
}

/// 在宿主已开启的事务内执行目录合并，不另开事务。
void applyLibraryCatalogTransaction(
  LibraryDatabase db,
  SqliteTransaction libTx,
  SyncTransactionContext txCtx,
  LibraryCatalogMergePlan data,
) {
  if (data.clearExistingBeforeApply) {
    _markReplacedCatalog(libTx, txCtx, data);
  }

  // 严格按外键依赖顺序写入：media_sources -> series_groups -> works -> episodes -> media_variants -> ignored_folders。
  for (final src in data.sourcesToUpsert) {
    db.mediaSources.upsertInTx(libTx, src.toRecord());
  }
  for (final group in data.seriesToUpsert) {
    db.seriesGroups.upsertInTx(libTx, group.toRecord());
  }
  for (final work in data.worksToUpsert) {
    final existing = data.clearExistingBeforeApply
        ? null
        : db.works.findById(WorkId.trusted(work.id), includeDeleted: true);
    final preservePoster =
        work.posterRef == null && existing?.posterRef is LocalCustomArtworkRef
        ? existing!.posterRef
        : null;
    final preserveBackdrop =
        work.backdropRef == null &&
            existing?.backdropRef is LocalCustomArtworkRef
        ? existing!.backdropRef
        : null;
    final preservePortraitBackdrop =
        work.portraitBackdropRef == null &&
            existing?.portraitBackdropRef is LocalCustomArtworkRef
        ? existing!.portraitBackdropRef
        : null;
    final preserveLogo =
        work.logoRef == null && existing?.logoRef is LocalCustomArtworkRef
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
  db.episodes.upsertBatchInTx(
    libTx,
    data.episodesToUpsert.map((ep) => ep.toRecord()),
  );
  db.mediaVariants.upsertBatchInTx(
    libTx,
    data.variantsToUpsert.map((v) => v.toRecord()),
  );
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
