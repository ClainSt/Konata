import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';

import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/work.dart';
import 'ignored_source_paths.dart';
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
  final pathKeys = MediaSourcePathKeys([
    (source.id, source.kind, source.location),
  ]);
  String normalized(String path) =>
      pathKeys.key(source.id, IgnoredSourcePaths.normalize(path)).$2;
  final normScoped = scopedRoots
      .map(normalized)
      .where((path) => path.isNotEmpty)
      .toSet();
  if (normScoped.isEmpty || newlyActiveWorkIds.isEmpty) return;
  bool inScoped(String input) {
    var path = normalized(input);
    while (path.isNotEmpty) {
      if (normScoped.contains(path)) return true;
      final slash = path.lastIndexOf('/');
      if (slash < 0) break;
      path = path.substring(0, slash);
    }
    return false;
  }

  final allWorks = await repository.getAllWorks();
  final newWorks = allWorks
      .where((w) => newlyActiveWorkIds.contains(w.id))
      .toList(growable: false);
  if (newWorks.isEmpty) return;

  final ignored = IgnoredSourcePaths(
    source,
    await repository.getIgnoredFolders(source.id),
  );
  final allSourceVariants = await repository.getVariantsBySource(source.id);
  final variantsByWork = <String, List<MediaVariant>>{};
  for (final v in allSourceVariants) {
    variantsByWork.putIfAbsent(v.workId, () => <MediaVariant>[]).add(v);
  }

  // 长文件名本身不能证明是同一份媒体，比较文件时同时核对大小和版本数量。
  final identities = <String, List<(String, int)>>{};
  List<(String, int)> videos(String id) => identities.putIfAbsent(id, () {
    final files = [
      for (final v in variantsByWork[id] ?? const <MediaVariant>[])
        if (v.assetKind == AssetKind.video)
          (v.fileName.toLowerCase(), v.fileSize),
    ];
    if (files.length > 1) {
      files.sort((a, b) {
        final c = a.$1.compareTo(b.$1);
        return c != 0 ? c : a.$2.compareTo(b.$2);
      });
    }
    return files;
  });

  // 先按外部条目或文件集合缩小范围，命中后仍逐项复核真实身份。
  final byTmdb = <int, List<Work>>{};
  final byBangumi = <int, List<Work>>{};
  final byFiles = <int, List<Work>>{};
  bool relevant(List<MediaVariant> files, IgnoredSourcePaths rules) =>
      files.any(
        (v) =>
            v.assetKind == AssetKind.video &&
            inScoped(v.relativePath) &&
            !rules.contains(v.relativePath),
      );
  for (final work in newWorks) {
    final files = variantsByWork[work.id];
    if (files == null || !relevant(files, ignored)) continue;
    if ((work.tmdbId ?? 0) > 0) {
      byTmdb.putIfAbsent(work.tmdbId!, () => []).add(work);
    }
    if ((work.bangumiId ?? 0) > 0) {
      byBangumi.putIfAbsent(work.bangumiId!, () => []).add(work);
    }
    byFiles.putIfAbsent(Object.hashAll(videos(work.id)), () => []).add(work);
  }
  if (byFiles.isEmpty) return;
  Iterable<Work> candidates(Work work) {
    final exact = byTmdb[work.tmdbId];
    final series = byBangumi[work.bangumiId];
    final files = byFiles[Object.hashAll(videos(work.id))];
    if (exact == null && series == null) return files ?? const [];
    return {...?exact, ...?series, ...?files};
  }

  bool matches(Work old, Work next) {
    if (old.id == next.id || !variantsByWork.containsKey(next.id)) return false;
    if ((old.matchedSeason != null &&
            next.matchedSeason != null &&
            old.matchedSeason != next.matchedSeason) ||
        (old.tmdbMediaType != null &&
            next.tmdbMediaType != null &&
            old.tmdbMediaType != next.tmdbMediaType)) {
      return false;
    }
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
    if (old.year != null && next.year != null && old.year != next.year) {
      return false;
    }
    final left = videos(old.id);
    final right = videos(next.id);
    if (left.isEmpty || left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return (old.title.trim().isNotEmpty &&
            old.title.trim().toLowerCase() ==
                next.title.trim().toLowerCase()) ||
        left.every((file) => file.$1.length >= 16 && file.$2 > 0);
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

  // 上级偶发漏列时旧目录仍能打开。只有直接读取也明确返回路径不存在，才允许移除库记录。
  final absentByPath = <String, bool>{};
  Future<bool> verifyAbsent(String path) async {
    if (absentByPath.containsKey(path)) return absentByPath[path]!;
    if (!await isDirDefinitelyMissing(path) || (isCancelled?.call() ?? false)) {
      return false;
    }
    var absent = false;
    try {
      await gateway.listDirectory(path);
    } catch (error) {
      absent =
          SourceAccessErrorClassifier.classify(error, source.kind).kind ==
          SourceAccessProblemKind.path;
    }
    return absentByPath[path] = absent;
  }

  for (final w in allWorks) {
    if (isCancelled?.call() ?? false) return;
    if (newlyActiveWorkIds.contains(w.id)) continue;
    final oldVars = variantsByWork[w.id];
    if (oldVars == null || oldVars.isEmpty) continue;
    if (oldVars.any((v) => ignored.contains(v.relativePath))) continue;
    if (w.isManualLocked ||
        w.metadataLocked ||
        w.posterLocked ||
        w.backdropLocked ||
        w.portraitBackdropLocked ||
        w.logoLocked ||
        w.seriesLocked ||
        oldVars.any((v) => v.workLocked || v.scopeLocked || v.mappingLocked)) {
      continue;
    }

    // 先在内存中过滤同身份与扫描范围外目录，仅对真正疑似幽灵重复项查全库变体与源端目录存活性。
    final matchesBefore = candidates(w).where((nw) => matches(w, nw)).toList();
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
      if (segs.length <= 1 || segs.any((part) => part == '.' || part == '..')) {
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
      if (!await verifyAbsent(d)) {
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
          !current.hasSameScrapeState(w) ||
          !sameFiles(oldVars, await repository.getVariantsByWork(w.id))) {
        return;
      }
      final currentIgnored = ignored.recheck(
        source,
        await repository.getIgnoredFolders(source.id),
      );
      if (oldVars.any((v) => currentIgnored.contains(v.relativePath))) return;
      for (final candidate in matchesBefore) {
        final next = await repository.findWorkById(candidate.id);
        if (next == null || !next.hasSameScrapeState(candidate)) continue;
        final files = (await repository.getVariantsByWork(
          next.id,
        )).where((v) => v.sourceId == source.id).toList();
        if (!sameFiles(variantsByWork[next.id]!, files) ||
            !relevant(files, currentIgnored) ||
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
