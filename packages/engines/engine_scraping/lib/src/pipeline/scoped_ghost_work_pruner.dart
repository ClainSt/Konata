import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';

import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/work.dart';
import 'library_repository.dart';

/// 仅针对与本次新扫入作品同身份（相同 TMDB/Bangumi 或同名同文件）的同源旧作品核实源目录存活性，自动清理因目录改名产生的幽灵重复卡片。
Future<void> pruneMovedOutOfScopeGhostWorks({
  required LibraryRepository repository,
  required MediaSourceGateway gateway,
  required MediaSource source,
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

  final allSourceVariants = await repository.getVariantsBySource(source.id);
  final variantsByWork = <String, List<MediaVariant>>{};
  for (final v in allSourceVariants) {
    variantsByWork.putIfAbsent(v.workId, () => <MediaVariant>[]).add(v);
  }

  final videoNames = <String, Set<String>>{};
  Set<String> names(String workId) => videoNames.putIfAbsent(
    workId,
    () => {
      for (final v in variantsByWork[workId] ?? const <MediaVariant>[])
        if (v.assetKind == AssetKind.video) v.fileName.toLowerCase(),
    },
  );

  bool matches(Work old, Work next) {
    if (old.id == next.id || !variantsByWork.containsKey(next.id)) return false;
    final bothBangumi = (old.bangumiId ?? 0) > 0 && (next.bangumiId ?? 0) > 0;
    if (bothBangumi && old.bangumiId != next.bangumiId) return false;
    if (old.tmdbId != null && next.tmdbId != null) {
      if (old.tmdbId != next.tmdbId ||
          old.tmdbMediaType != next.tmdbMediaType ||
          old.matchedSeason != next.matchedSeason) {
        return false;
      }
      // 同一母剧的季零可挂载多部独立作品，不能单凭母剧编号判定目录改名。
      if (old.tmdbMediaType == TmdbMediaType.tv && old.matchedSeason == 0) {
        return bothBangumi;
      }
      return true;
    }
    if (bothBangumi) return true;
    final oldNames = names(old.id);
    final nextNames = names(next.id);
    if (oldNames.isEmpty ||
        oldNames.length != nextNames.length ||
        !oldNames.containsAll(nextNames)) {
      return false;
    }
    return (old.title.trim().isNotEmpty &&
            old.title.trim().toLowerCase() ==
                next.title.trim().toLowerCase()) ||
        oldNames.every((name) => name.length >= 16);
  }

  bool sameFiles(List<MediaVariant> expected, List<MediaVariant> current) {
    if (expected.length != current.length) return false;
    final byId = {for (final v in current) v.id: v};
    return expected.every((v) => v.hasSameScanIdentity(byId[v.id]));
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
        // 父目录返回路径错误时继续向上确认，至少要有一次成功列举才能证明缺失。
        if (parent.isNotEmpty &&
            SourceAccessErrorClassifier.classify(err, source.kind).kind ==
                SourceAccessProblemKind.path &&
            !(isCancelled?.call() ?? false) &&
            await isDirDefinitelyMissing(parent)) {
          siblings = const <String>{};
        } else {
          siblings = null;
        }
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
    if (w.isManualLocked ||
        oldVars.any((v) => v.workLocked || v.scopeLocked || v.mappingLocked)) {
      continue;
    }

    // 先在内存中过滤同身份与扫描范围外目录，仅对真正疑似幽灵重复项查全库变体与源端目录存活性。
    final matchesBefore = newWorks.where((nw) => matches(w, nw)).toList();
    if (matchesBefore.isEmpty) continue;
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
      // 根目录散放文件没有可核实的旧目录，不能跟随其他子目录整卡清理。
      if (segs.length <= 1) {
        anyInScope = true;
        break;
      }
      final depth = segs.length >= 3 ? 2 : 1;
      outOfScopeDirs.add(segs.sublist(0, depth).join('/'));
    }
    if (anyInScope || outOfScopeDirs.isEmpty) continue;

    final fullWorkVars = await repository.getVariantsByWork(w.id);
    if (!sameFiles(oldVars, fullWorkVars)) continue;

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
    if (!allMissing) continue;
    await repository.runInTransaction(() async {
      final current = await repository.findWorkById(w.id);
      if (current == null ||
          current.isManualLocked ||
          !sameFiles(oldVars, await repository.getVariantsByWork(w.id))) {
        return;
      }
      for (final candidate in matchesBefore) {
        final next = await repository.findWorkById(candidate.id);
        if (next == null) continue;
        final files = (await repository.getVariantsByWork(
          next.id,
        )).where((v) => v.sourceId == source.id).toList();
        if (!sameFiles(variantsByWork[next.id]!, files) ||
            !matches(current, next)) {
          continue;
        }
        // 只修剪资料库索引，自动清理不能连带删除独立用户库内的播放历史。
        await repository.pruneStaleSourceEntries(
          source: source,
          variantsBeforeScan: oldVars,
          activeWorkIds: const {},
          activeVariantIds: const {},
          isCancelled: isCancelled,
        );
        return;
      }
    });
  }
}
