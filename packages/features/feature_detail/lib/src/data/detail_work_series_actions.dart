import 'package:engine_scraping/engine_scraping.dart';

import 'detail_edit_models.dart';
import 'detail_manual_edits.dart';

/// 系列编组配置与附属资源（特典 / CD / Scan）作用域持久化执行助手（零 Riverpod）。
abstract final class DetailWorkSeriesActionsHelper {
  /// 创建或更新系列编组、调整成员顺序/角色标签并人工锁定；返回受影响的全部作品 ID。
  static Future<Set<String>> saveSeriesGroupConfig({
    required LibraryRepository repository,
    String? seriesId,
    required String title,
    required List<SeriesMemberEdit> members,
    int? tmdbCollectionId,
    SeriesEditSnapshot? expected,
  }) async {
    final allWorks = await repository.getAllWorks();
    final workById = <String, Work>{for (final w in allWorks) w.id: w};
    final affected = <String>{};
    final normalizedTitle = title.trim().isEmpty ? '未命名系列' : title.trim();

    final targetIds = <String>{};
    for (final member in members) {
      if (!targetIds.add(member.workId)) throw StateError('系列成员不能重复');
      if (!workById.containsKey(member.workId)) {
        throw StateError('系列成员已移除，请重新打开后再编辑');
      }
    }
    var resolvedSeriesId = seriesId?.trim() ?? '';
    if (resolvedSeriesId.isEmpty) {
      if (members.isEmpty) return affected;
      final seed = 'manual_series::${members.first.workId}';
      final usedIds = allWorks.map((w) => w.seriesId).toSet();
      var suffix = 0;
      do {
        resolvedSeriesId = ScrapeWorkPersister.deterministicId(
          suffix == 0 ? seed : '$seed::$suffix',
        );
        suffix++;
      } while (usedIds.contains(resolvedSeriesId) ||
          await repository.findSeriesGroupById(resolvedSeriesId) != null);
    }
    final existingGroup = await repository.findSeriesGroupById(
      resolvedSeriesId,
    );
    if (expected != null) {
      _validateSeriesSnapshot(expected, existingGroup, workById);
    }
    for (final w in allWorks) {
      if (w.seriesId == resolvedSeriesId && !targetIds.contains(w.id)) {
        await repository.upsertWork(
          w.copyWith(clearSeries: true, seriesLocked: true),
        );
        affected.add(w.id);
      }
    }

    if (members.isEmpty) {
      if (existingGroup != null) {
        await repository.deleteSeriesGroup(resolvedSeriesId);
      }
      return affected;
    }

    final now = DateTime.now();
    await repository.upsertSeriesGroup(
      SeriesGroup(
        id: resolvedSeriesId,
        title: normalizedTitle,
        tmdbCollectionId: tmdbCollectionId ?? existingGroup?.tmdbCollectionId,
        rootFolderHint: existingGroup?.rootFolderHint,
        createdAt: existingGroup?.createdAt ?? now,
        updatedAt: now,
      ),
    );

    final previousIds = <String>{};
    for (var i = 0; i < members.length; i++) {
      final edit = members[i];
      final current = workById[edit.workId]!;
      final previousSeriesId = current.seriesId;
      final cleanLabel = edit.label.trim().isEmpty
          ? current.title
          : edit.label.trim();
      await repository.upsertWork(
        current.copyWith(
          seriesId: resolvedSeriesId,
          seriesOrder: edit.order > 0 ? edit.order : (i + 1),
          seriesLabel: cleanLabel,
          seriesLocked: true,
        ),
      );
      affected.add(current.id);
      if (previousSeriesId != null &&
          previousSeriesId != resolvedSeriesId &&
          previousSeriesId.isNotEmpty) {
        previousIds.add(previousSeriesId);
      }
    }

    // 所有成员移动完毕后统一判断原系列是否已空，避免互相把已移走的成员计作留存。
    final emptyIds = previousIds.toSet();
    for (final w in allWorks) {
      if (!targetIds.contains(w.id) && previousIds.contains(w.seriesId)) {
        affected.add(w.id);
        emptyIds.remove(w.seriesId);
      }
    }
    for (final id in emptyIds) {
      await repository.deleteSeriesGroup(id);
    }
    return affected;
  }

  static void _validateSeriesSnapshot(
    SeriesEditSnapshot expected,
    SeriesGroup? group,
    Map<String, Work> byId,
  ) {
    final original = expected.group;
    const message = '系列或成员已发生变化，请重新打开后再编辑';
    if (original?.id != group?.id ||
        original?.title != group?.title ||
        original?.tmdbCollectionId != group?.tmdbCollectionId ||
        original?.rootFolderHint != group?.rootFolderHint ||
        original?.updatedAt != group?.updatedAt) {
      throw StateError(message);
    }
    final originalIds = <String>{};
    for (final before in expected.members) {
      final now = byId[before.id];
      if (now == null ||
          now.seriesId != before.seriesId ||
          now.seriesLocked != before.seriesLocked ||
          now.seriesOrder != before.seriesOrder ||
          now.seriesLabel != before.seriesLabel) {
        throw StateError(message);
      }
      originalIds.add(before.id);
    }
    if (group != null &&
        byId.values.any(
          (w) => w.seriesId == group.id && !originalIds.contains(w.id),
        )) {
      throw StateError(message);
    }
  }

  /// 保存附属资源（特典 / CD / Scan）的共享或单作独享作用域，并永久写入 `scopeLocked`。
  static Future<Set<String>> planSupplementaryScopes({
    required ManualLibraryEdit plan,
    required LibraryRepository repository,
    required List<SupplementaryScopeEdit> edits,
    required Work anchor,
    WorkEditSnapshot? expected,
  }) async {
    if (edits.isEmpty) return {};
    final ids = {for (final edit in edits) edit.variantId};
    if (ids.length != edits.length) throw StateError('同一文件不能同时设置多个作用域');
    final variants = {
      for (final v in await repository.getVariantsByIds(ids.toList()))
        v.id: plan.files[v.id]?.next ?? v,
    };
    if (variants.length != ids.length) throw StateError('附属文件已删除，请重新打开编辑窗口');

    final seriesId = anchor.seriesId;
    if (seriesId == null || seriesId.isEmpty) {
      throw StateError('附属文件所属系列已更改，请重新核对');
    }
    final members = {
      for (final m in await repository.getWorksBySeries(seriesId)) m.id: m,
    };
    final originalEpisodes = {
      for (final ep in await repository.getEpisodesByIds([
        for (final v in variants.values) ?v.episodeId,
      ]))
        ep.id: ep,
    };

    final newEpisodes = <String, Episode>{};
    final sourceByTarget = <String, String>{};
    for (final edit in edits) {
      final v = variants[edit.variantId]!;
      final dest = edit.scope == SupplementaryAssetScope.workExclusive
          ? edit.targetWorkId
          : v.workId;
      for (final id in {v.workId, dest}) {
        final member = members[id];
        if (member == null) throw StateError('文件归属已改变，请选择同一系列中的有效作品');
        if (expected != null) {
          DetailManualEdits.checkWork(
            expected.members[id],
            member,
            series: true,
          );
        }
      }
      final old = plan.episodes[v.episodeId] ?? originalEpisodes[v.episodeId];
      if (expected != null &&
          !plan.files.containsKey(v.id) &&
          (!v.hasSameScanIdentity(expected.variants[v.id]) ||
              (v.assetKind == AssetKind.video &&
                  !DetailManualEdits.sameMapping(
                    expected.episodes[v.episodeId],
                    old,
                  )))) {
        throw StateError('附属资源已更改，请重新打开编辑窗口');
      }
      var episodeId = v.episodeId;
      if (v.assetKind == AssetKind.video) {
        if (old == null ||
            old.workId != v.workId ||
            old.category != EpisodeCategory.extra) {
          throw StateError('仅特典可以调整共享范围，请核对分集映射');
        }
        if (dest != v.workId) {
          // 同一特典的不同版本无论分几次移入，都使用原分集派生的稳定编号。
          final targetId = ScrapeWorkPersister.deterministicId(
            '$dest::scope_extra_episode:${old.id}',
          );
          if (sourceByTarget.putIfAbsent(targetId, () => old.id) != old.id) {
            throw StateError('目标特典编号冲突，请核对文件');
          }
          newEpisodes[targetId] = Episode(
            id: targetId,
            workId: dest,
            seasonNumber: old.seasonNumber,
            episodeNumber: old.episodeNumber,
            episodeNumberEnd: old.episodeNumberEnd,
            category: old.category,
            extraType: old.extraType,
            title: old.title,
            overview: old.overview,
            stillPath: old.stillPath,
          );
          episodeId = targetId;
        }
      } else if (v.assetKind != AssetKind.cdAlbum &&
          v.assetKind != AssetKind.scanGallery) {
        throw StateError('当前文件不能调整共享范围');
      }
      plan.assign(
        v,
        v.copyWith(
          workId: dest,
          episodeId: episodeId,
          assetScope: edit.scope,
          scopeLocked: true,
        ),
      );
    }
    if (newEpisodes.isNotEmpty) {
      for (final ep in await repository.getEpisodesByIds(
        newEpisodes.keys.toList(),
      )) {
        // 分批转移时保留目标侧已经补充的简介或剧照，拒绝覆盖其他分集。
        if (!DetailManualEdits.sameMapping(newEpisodes.remove(ep.id), ep)) {
          throw StateError('目标特典已更改，请重新核对分集');
        }
      }
      if (newEpisodes.keys.any(plan.episodes.containsKey)) {
        throw StateError('目标特典与手工分集编号冲突');
      }
      plan.episodes.addAll(newEpisodes);
    }
    return members.keys.toSet();
  }
}
