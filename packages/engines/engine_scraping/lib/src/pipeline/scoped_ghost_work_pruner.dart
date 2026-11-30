import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';

import '../models/media_variant.dart';
import '../models/work.dart';
import 'library_repository.dart';

/// 仅针对与本次新扫入作品同身份（相同 TMDB/Bangumi 或同名同文件）的同源旧作品核实源目录存活性，自动清理因目录改名产生的幽灵重复卡片。
Future<void> pruneMovedOutOfScopeGhostWorks({
  required LibraryRepository repository,
  required MediaSourceGateway gateway,
  required String sourceId,
  required MediaSourceKind sourceKind,
  required Set<String> newlyActiveWorkIds,
  required List<String> scopedRoots,
  bool Function()? isCancelled,
}) async {
  final normScoped = scopedRoots
      .map(
        (r) =>
            r.trim().replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), ''),
      )
      .where((r) => r.isNotEmpty)
      .toList(growable: false);
  if (normScoped.isEmpty) return;

  bool inScoped(String path) {
    return normScoped.any((root) => path == root || path.startsWith('$root/'));
  }

  final allWorks = await repository.getAllWorks();
  final newWorks = allWorks
      .where((w) => newlyActiveWorkIds.contains(w.id))
      .toList(growable: false);
  if (newWorks.isEmpty) return;

  final allSourceVariants = await repository.getVariantsBySource(sourceId);
  final variantsByWork = <String, List<MediaVariant>>{};
  for (final v in allSourceVariants) {
    variantsByWork.putIfAbsent(v.workId, () => <MediaVariant>[]).add(v);
  }

  final newFileSetsByWork = <String, Set<String>>{
    for (final nw in newWorks)
      nw.id: {
        for (final v in (variantsByWork[nw.id] ?? const <MediaVariant>[]))
          if (v.assetKind == AssetKind.video) v.fileName.toLowerCase(),
      },
  };

  bool matchesAnyNewWork(Work oldWork, List<MediaVariant> oldVars) {
    final oldVideoNames = {
      for (final v in oldVars)
        if (v.assetKind == AssetKind.video) v.fileName.toLowerCase(),
    };
    for (final nw in newWorks) {
      if (nw.id == oldWork.id) continue;
      if (oldWork.tmdbId != null &&
          nw.tmdbId == oldWork.tmdbId &&
          nw.tmdbMediaType == oldWork.tmdbMediaType &&
          nw.matchedSeason == oldWork.matchedSeason) {
        return true;
      }
      if (oldWork.bangumiId != null && nw.bangumiId == oldWork.bangumiId) {
        return true;
      }
      if (nw.title.trim().toLowerCase() == oldWork.title.trim().toLowerCase()) {
        return true;
      }
      final nwFiles = newFileSetsByWork[nw.id] ?? const <String>{};
      final hasDistinctiveNames = oldVideoNames.every((n) => n.length >= 16);
      if (hasDistinctiveNames &&
          oldVideoNames.isNotEmpty &&
          oldVideoNames.length == nwFiles.length &&
          oldVideoNames.containsAll(nwFiles)) {
        return true;
      }
    }
    return false;
  }

  final listedChildrenByParent = <String, Set<String>?>{};
  Future<bool> isDirDefinitelyMissing(String relDir) async {
    final slash = relDir.lastIndexOf('/');
    final parent = slash > 0 ? relDir.substring(0, slash) : '';
    final leaf = (slash > 0 ? relDir.substring(slash + 1) : relDir)
        .trim()
        .toLowerCase();
    Set<String>? siblings;
    if (listedChildrenByParent.containsKey(parent)) {
      siblings = listedChildrenByParent[parent];
    } else {
      try {
        final entries = await gateway.listDirectory(parent);
        siblings = {for (final e in entries) e.name.trim().toLowerCase()};
      } catch (err) {
        final classified = SourceAccessErrorClassifier.classify(
          err,
          sourceKind,
        );
        siblings = classified.kind == SourceAccessProblemKind.path
            ? const <String>{}
            : null;
      }
      listedChildrenByParent[parent] = siblings;
    }
    return siblings != null && !siblings.contains(leaf);
  }

  for (final w in allWorks) {
    if (isCancelled?.call() ?? false) return;
    if (newlyActiveWorkIds.contains(w.id)) continue;
    final oldVars = variantsByWork[w.id];
    if (oldVars == null || oldVars.isEmpty) continue;
    if (oldVars.any((v) => v.workLocked || v.scopeLocked)) continue;

    // 先在内存中过滤同身份与扫描范围外目录，仅对真正疑似幽灵重复项查全库变体与源端目录存活性。
    if (!matchesAnyNewWork(w, oldVars)) continue;
    final outOfScopeDirs = <String>{};
    var anyInScope = false;
    for (final v in oldVars) {
      final norm = v.relativePath
          .trim()
          .replaceAll('\\', '/')
          .replaceAll(RegExp(r'^/+|/+$'), '');
      if (inScoped(norm)) {
        anyInScope = true;
        break;
      }
      final segs = norm.split('/').where((s) => s.isNotEmpty).toList();
      if (segs.length > 1) {
        final depth = segs.length >= 3 ? 2 : 1;
        outOfScopeDirs.add(segs.sublist(0, depth).join('/'));
      }
    }
    if (anyInScope || outOfScopeDirs.isEmpty) continue;

    final fullWorkVars = await repository.getVariantsByWork(w.id);
    if (fullWorkVars.any((v) => v.sourceId != sourceId)) continue;

    var allMissing = true;
    for (final d in outOfScopeDirs) {
      if (isCancelled?.call() ?? false) return;
      if (!await isDirDefinitelyMissing(d)) {
        allMissing = false;
        break;
      }
    }
    // 远端存活性查询可能在用户取消后返回，提交删除前必须重新确认。
    if (isCancelled?.call() ?? false) return;
    if (allMissing) {
      await repository.deleteWork(w.id);
    }
  }
}
