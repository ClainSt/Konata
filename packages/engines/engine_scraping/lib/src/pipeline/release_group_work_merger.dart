import 'package:konata_contracts/konata_contracts.dart';

import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/work.dart';
import 'ignored_source_paths.dart';
import 'library_repository.dart';
import 'scrape_work_persister.dart';
import 'work_artwork_storage.dart';
import 'work_transfer_completion.dart';

/// 本次自动归并的实际归属。已提交的作品即使遇到图片或历史故障也会返回。
final class AutomaticWorkMergeResult {
  AutomaticWorkMergeResult._([
    Map<String, String> moved = const {},
    Map<String, Set<WorkMergeFollowUp>> issues = const {},
    Set<String> stale = const {},
  ]) : targets = Map.unmodifiable(moved),
       followUpFailures = Map.unmodifiable(issues),
       skippedConflicts = Set.unmodifiable(stale);

  /// 原作品标识与实际保留下来的目标作品标识。
  final Map<String, String> targets;

  /// 已完成归并但独立步骤未完全成功的原作品。
  final Map<String, Set<WorkMergeFollowUp>> followUpFailures;

  /// 候选生成后发生变更，本轮未迁移的作品。
  final Set<String> skippedConflicts;

  /// 已从媒体库移出的原作品。
  late final Set<String> absorbedIds = Set.unmodifiable(targets.keys);

  /// 本轮实际接收过文件的目标作品。
  late final Set<String> survivingTargetIds = Set.unmodifiable(targets.values);

  /// 无需暴露路径、标题或底层异常的完成提示。
  String? get warning {
    final parts = <String>[];
    if (skippedConflicts.isNotEmpty) {
      parts.add('${skippedConflicts.length} 部归属已变，跳过合并');
    }
    if (followUpFailures.isNotEmpty) {
      final labels = {
        for (final steps in followUpFailures.values)
          for (final step in steps) step.label,
      };
      parts.add('${followUpFailures.length} 部已合并，${labels.join('、')}未完整迁移');
    }
    return parts.isEmpty ? null : parts.join('。');
  }
}

/// 同媒体源强身份多版本作品自动归并器（方案 A）。
///
/// 当同一媒体源下存在多个目录或合集拆簇（如 `剧场版 窈窕淑女` 的猫萌版与
/// `窈窕淑女 (1978)` 内附带的 CoolFansSub 剧场版，或同目录下多压制组洗版目录）
/// 均已高置信匹配至**完全相同的强元数据身份**——即相同 `(tmdbMediaType, tmdbId, matchedSeason)`
/// （排除 `Season 0`）或相同 `bangumiId` 且双源 ID 无冲突时，自动原子归并为唯一多版本作品卡：
/// - 同集 TV 正片与单部剧场版正片（`episodeNumber == null`）汇聚至同一逻辑正片供播放器实时切版；
/// - 两方特典、CD、Scan、播放进度与本地图片缓存全量保留互不覆盖；
/// - 目标主卡优先保留人工锁定主卡与元数据更完整者并按未锁定字段自动补全缺失标识与艺术图；
/// - 严格隔离不同媒体源，绝不合并 `Season 0` 独立特别篇、绝不吞并删除人工锁定源作品与锁文件变体、绝不合并跨源冲突条目。
abstract final class ReleaseGroupWorkMerger {
  /// 合并归并结果：包含被吸收删除的源作品 ID 与已保留并可能被补全元数据的目标作品 ID。
  static Future<AutomaticWorkMergeResult> mergeSameSourceIdentityWorks({
    MediaSource? expectedSource,
    DiagnosticLogPort? diagnosticLog,
    required LibraryRepository repository,
    required String sourceId,
    Set<String>? focusWorkIds,
    WorkArtworkStoragePort? photosStorage,
    bool Function()? isCancelled,
  }) async {
    final candidateIds = await repository.mergeCandidateIds(focusWorkIds);
    if (candidateIds.length < 2) {
      return AutomaticWorkMergeResult._();
    }
    final mediaSource = await repository.findSourceById(sourceId);
    if (mediaSource == null ||
        (expectedSource != null &&
            !expectedSource.hasSameConnection(mediaSource))) {
      return AutomaticWorkMergeResult._();
    }
    final ignored = IgnoredSourcePaths(
      mediaSource,
      await repository.getIgnoredFolders(sourceId),
    );

    final eligible = <({Work work, List<MediaVariant> variants})>[];
    for (final id in candidateIds) {
      if (isCancelled?.call() ?? false) {
        return AutomaticWorkMergeResult._();
      }
      final work = await repository.findWorkById(id);
      if (work == null || !_isEligibleForAutoMerge(work)) continue;
      // 严禁自动跨源归并：若目标作品本身包含其他媒体源变体，跳过以免破坏多源隔离。
      final allWorkVariants = await repository.getVariantsByWork(work.id);
      if (allWorkVariants.isEmpty ||
          allWorkVariants.any(
            (v) => v.sourceId != sourceId || ignored.contains(v.relativePath),
          )) {
        continue;
      }
      eligible.add((work: work, variants: allWorkVariants));
    }
    if (eligible.length < 2) {
      return AutomaticWorkMergeResult._();
    }

    // 先按元数据完备度、艺术图完整度、变体数量与确定性 ID 降序排列，
    // 随后贪心聚合无冲突的同强身份簇，防止传递合并把不同 Bangumi/TMDB 条目误并到一起。
    eligible.sort((a, b) => _compareTargetPriority(a, b));

    final clusters = <List<({Work work, List<MediaVariant> variants})>>[];
    for (final item in eligible) {
      List<({Work work, List<MediaVariant> variants})>? matchedCluster;
      for (final cluster in clusters) {
        final hasStrongIdentityMatch = cluster.any(
          (member) => _sharesStrongIdentity(member.work, item.work),
        );
        if (!hasStrongIdentityMatch) continue;
        final conflictsWithAny = cluster.any(
          (member) => _hasIdentityConflict(member.work, item.work),
        );
        if (!conflictsWithAny) {
          matchedCluster = cluster;
          break;
        }
      }
      if (matchedCluster != null) {
        matchedCluster.add(item);
      } else {
        clusters.add([item]);
      }
    }

    final targets = <String, String>{};
    final issues = <String, Set<WorkMergeFollowUp>>{};
    final conflicts = <String>{};
    for (final cluster in clusters) {
      if (isCancelled?.call() ?? false) break;
      if (cluster.length < 2) continue;
      if (focusWorkIds != null &&
          !cluster.any((entry) => focusWorkIds.contains(entry.work.id))) {
        continue;
      }

      var target = cluster.first.work;
      for (final sourceEntry in cluster.skip(1)) {
        // 单次迁移及后续历史处理必须收尾，取消后不再开始下一次迁移。
        if (isCancelled?.call() ?? false) break;
        final source = sourceEntry.work;
        if (source.id == target.id || targets.containsKey(source.id)) continue;
        // 严禁自动吞并或删除用户已人工锁定的作品；仅允许锁定主卡作为保留目标吸收未锁定重复副本。
        if (_protected(source)) continue;
        // 连接两个身份的中间作品可能因锁定而跳过，必须以实际保留的主卡为准。
        if (!_sharesStrongIdentity(target, source) ||
            _hasIdentityConflict(target, source)) {
          continue;
        }
        // 源作品包含人工锁定变体时尊重用户显式归属，不自动迁移。
        if (sourceEntry.variants.any(_locked)) continue;

        try {
          final moved = await _mergeSingleIntoTarget(
            repository: repository,
            mediaSource: mediaSource,
            sourceWork: source,
            sourceVariants: sourceEntry.variants,
            targetWork: target,
            photosStorage: photosStorage,
            diagnosticLog: diagnosticLog,
          );
          target = moved.target;
          targets[source.id] = target.id;
          if (moved.failures.isNotEmpty) issues[source.id] = moved.failures;
        } on ScrapeWorkConflict {
          conflicts.add(source.id);
        }
      }
    }
    return AutomaticWorkMergeResult._(targets, issues, conflicts);
  }

  static bool _protected(Work work) =>
      work.isManualLocked || work.hasFieldLock || work.seriesLocked;

  static bool _locked(MediaVariant variant) =>
      variant.workLocked || variant.mappingLocked || variant.scopeLocked;

  static bool _isEligibleForAutoMerge(Work work) {
    if (work.scrapeStatus != ScrapeStatus.matched) return false;
    // 严禁自动合并挂载于同一母剧 Season 0 下的不同独立 OVA/SP 目录。
    if (work.tmdbMediaType == TmdbMediaType.tv && work.matchedSeason == 0) {
      return false;
    }
    final hasTmdb =
        work.tmdbId != null && work.tmdbId! > 0 && work.tmdbMediaType != null;
    final hasBangumi = work.bangumiId != null && work.bangumiId! > 0;
    return hasTmdb || hasBangumi;
  }

  static String? _tmdbIdentityKey(Work work) {
    if (work.tmdbId == null ||
        work.tmdbId! <= 0 ||
        work.tmdbMediaType == null) {
      return null;
    }
    if (work.tmdbMediaType == TmdbMediaType.tv) {
      return 'tv:${work.tmdbId}:S${work.matchedSeason ?? 1}';
    }
    return 'movie:${work.tmdbId}';
  }

  static bool _sharesStrongIdentity(Work a, Work b) {
    final tmdbA = _tmdbIdentityKey(a);
    final tmdbB = _tmdbIdentityKey(b);
    if (tmdbA != null && tmdbB != null && tmdbA == tmdbB) {
      return true;
    }
    if (a.bangumiId != null &&
        a.bangumiId! > 0 &&
        b.bangumiId != null &&
        b.bangumiId! > 0 &&
        a.bangumiId == b.bangumiId) {
      return true;
    }
    return false;
  }

  static bool _hasIdentityConflict(Work a, Work b) {
    final tmdbA = _tmdbIdentityKey(a);
    final tmdbB = _tmdbIdentityKey(b);
    if (tmdbA != null && tmdbB != null && tmdbA != tmdbB) {
      return true;
    }
    if (a.bangumiId != null &&
        a.bangumiId! > 0 &&
        b.bangumiId != null &&
        b.bangumiId! > 0 &&
        a.bangumiId != b.bangumiId) {
      return true;
    }
    return false;
  }

  static int _compareTargetPriority(
    ({Work work, List<MediaVariant> variants}) a,
    ({Work work, List<MediaVariant> variants}) b,
  ) {
    int metadataRank(Work w) {
      final hasTmdb =
          w.tmdbId != null && w.tmdbId! > 0 && w.tmdbMediaType != null;
      final hasBgm = w.bangumiId != null && w.bangumiId! > 0;
      if (hasTmdb && hasBgm) return 3;
      if (hasTmdb) return 2;
      if (hasBgm) return 1;
      return 0;
    }

    int artworkRank(Work w) {
      var score = 0;
      if (w.backdropPath != null && w.backdropPath!.trim().isNotEmpty) {
        score += 2;
      }
      if (w.posterPath != null && w.posterPath!.trim().isNotEmpty) score += 1;
      if (w.logoPath != null && w.logoPath!.trim().isNotEmpty) score += 1;
      return score;
    }

    // 人工锁定作品始终优先作为保留主卡（仅允许作为 target 吸收未锁定重复副本，绝不被反向吞并）。
    if (a.work.isManualLocked != b.work.isManualLocked) {
      return a.work.isManualLocked ? -1 : 1;
    }
    final byMeta = metadataRank(b.work).compareTo(metadataRank(a.work));
    if (byMeta != 0) return byMeta;
    final byArt = artworkRank(b.work).compareTo(artworkRank(a.work));
    if (byArt != 0) return byArt;
    final byVariants = b.variants.length.compareTo(a.variants.length);
    if (byVariants != 0) return byVariants;
    return a.work.id.compareTo(b.work.id);
  }

  static Work _enrichTargetMetadata(Work target, Work source) {
    final nextTmdbId = (target.tmdbId == null || target.tmdbId! <= 0)
        ? source.tmdbId
        : target.tmdbId;
    final nextTmdbType = target.tmdbMediaType ?? source.tmdbMediaType;
    final nextBangumiId = (target.bangumiId == null || target.bangumiId! <= 0)
        ? source.bangumiId
        : target.bangumiId;
    final nextTvdbId = target.tvdbId ?? source.tvdbId;
    final nextSeason = target.matchedSeason ?? source.matchedSeason;
    final nextOriginalTitle =
        (target.metadataLocked ||
            (target.originalTitle?.trim().isNotEmpty ?? false))
        ? target.originalTitle
        : source.originalTitle;
    final nextYear = (target.metadataLocked || target.year != null)
        ? target.year
        : source.year;
    final nextOverview =
        (target.metadataLocked || (target.overview?.trim().isNotEmpty ?? false))
        ? target.overview
        : source.overview;
    final nextPoster =
        (target.posterLocked || (target.posterPath?.trim().isNotEmpty ?? false))
        ? target.posterPath
        : source.posterPath;
    final nextPosterFallback =
        (target.posterLocked ||
            (target.posterFallback?.trim().isNotEmpty ?? false))
        ? target.posterFallback
        : source.posterFallback;
    final nextBgmPoster =
        (target.posterLocked ||
            (target.bangumiPosterPath?.trim().isNotEmpty ?? false))
        ? target.bangumiPosterPath
        : source.bangumiPosterPath;
    final nextBackdrop =
        (target.backdropLocked ||
            (target.backdropPath?.trim().isNotEmpty ?? false))
        ? target.backdropPath
        : source.backdropPath;
    final nextLogo =
        (target.logoLocked || (target.logoPath?.trim().isNotEmpty ?? false))
        ? target.logoPath
        : source.logoPath;
    final nextVote = target.voteAverage ?? source.voteAverage;
    final nextBgmScore = target.bangumiScore ?? source.bangumiScore;

    if (nextTmdbId == target.tmdbId &&
        nextTmdbType == target.tmdbMediaType &&
        nextBangumiId == target.bangumiId &&
        nextTvdbId == target.tvdbId &&
        nextSeason == target.matchedSeason &&
        nextOriginalTitle == target.originalTitle &&
        nextYear == target.year &&
        nextOverview == target.overview &&
        nextPoster == target.posterPath &&
        nextPosterFallback == target.posterFallback &&
        nextBgmPoster == target.bangumiPosterPath &&
        nextBackdrop == target.backdropPath &&
        nextLogo == target.logoPath &&
        nextVote == target.voteAverage &&
        nextBgmScore == target.bangumiScore) {
      return target;
    }

    return target.copyWith(
      tmdbId: nextTmdbId,
      tmdbMediaType: nextTmdbType,
      bangumiId: nextBangumiId,
      tvdbId: nextTvdbId,
      matchedSeason: nextSeason,
      originalTitle: nextOriginalTitle,
      year: nextYear,
      overview: nextOverview,
      posterPath: nextPoster,
      posterFallback: nextPosterFallback,
      bangumiPosterPath: nextBgmPoster,
      backdropPath: nextBackdrop,
      logoPath: nextLogo,
      voteAverage: nextVote,
      bangumiScore: nextBgmScore,
    );
  }

  static Future<({Work target, Set<WorkMergeFollowUp> failures})>
  _mergeSingleIntoTarget({
    required LibraryRepository repository,
    required MediaSource mediaSource,
    required Work sourceWork,
    required List<MediaVariant> sourceVariants,
    required Work targetWork,
    WorkArtworkStoragePort? photosStorage,
    DiagnosticLogPort? diagnosticLog,
  }) async {
    late final List<Episode> existingEpisodes;
    final original = {for (final v in sourceVariants) v.id: v};
    final applied = repository.applyWorkMerge(
      sourceWorkId: sourceWork.id,
      targetWorkId: targetWork.id,
      automaticSource: mediaSource,
      plan: (snapshot) {
        // 前一个归并可能等待了图片整理，重新核对当前身份、来源和人工归属。
        if (!snapshot.source.hasSameScrapeState(sourceWork) ||
            !snapshot.target.hasSameScrapeState(targetWork) ||
            _protected(snapshot.source) ||
            snapshot.sourceVariants.isEmpty ||
            snapshot.targetVariants.isEmpty ||
            snapshot.sourceVariants.length != original.length ||
            snapshot.sourceVariants.any(
              (v) => !v.hasSameScanIdentity(original[v.id]) || _locked(v),
            )) {
          throw ScrapeWorkConflict(sourceWork.id);
        }
        existingEpisodes = snapshot.targetEpisodes;
        return _planMerge(snapshot);
      },
    );
    final failures = await WorkTransferCompletion.finish(
      repository: repository,
      sourceWorkId: sourceWork.id,
      applied: applied,
      existingEpisodes: existingEpisodes,
      mergePhotos: photosStorage?.mergeWorkPhotos,
      diagnosticLog: diagnosticLog,
    );
    return (target: applied.target, failures: failures);
  }

  static WorkRelationMergePlan _planMerge(WorkMergeSnapshot snapshot) {
    final enrichedTarget = _enrichTargetMetadata(
      snapshot.target,
      snapshot.source,
    );
    final sourceEpisodes = snapshot.sourceEpisodes;
    final sourceVariants = snapshot.sourceVariants;
    final targetEpisodes = snapshot.targetEpisodes;

    final sourceEpById = <String, Episode>{
      for (final ep in sourceEpisodes) ep.id: ep,
    };
    final targetMainBySlot = <String, Episode>{};
    Episode? targetFeatureMain;
    for (final ep in targetEpisodes) {
      if (ep.category != EpisodeCategory.main) continue;
      if (ep.episodeNumber != null) {
        final key =
            'ep:${ep.seasonNumber}:${ep.episodeNumber}:${ep.episodeNumberEnd ?? ''}';
        targetMainBySlot[key] = ep;
      } else {
        final key = 'feature:${ep.seasonNumber}';
        targetMainBySlot[key] = ep;
        targetFeatureMain ??= ep;
      }
    }
    final reserved = {for (final e in targetEpisodes) e.id};
    final targetBySource = <String, String>{};
    final episodesToUpsert = <String, Episode>{};
    final variantsToUpsert = <MediaVariant>[];

    for (final variant in sourceVariants) {
      if (variant.assetKind != AssetKind.video || variant.episodeId == null) {
        variantsToUpsert.add(
          variant.copyWith(workId: enrichedTarget.id, clearEpisodeId: true),
        );
        continue;
      }
      final srcEp = sourceEpById[variant.episodeId!];
      if (srcEp == null) {
        variantsToUpsert.add(
          variant.copyWith(workId: enrichedTarget.id, clearEpisodeId: true),
        );
        continue;
      }

      String targetEpisodeId;
      final previous = targetBySource[srcEp.id];
      if (previous != null) {
        targetEpisodeId = previous;
      } else if (srcEp.category == EpisodeCategory.main) {
        if (srcEp.episodeNumber != null) {
          final slotKey =
              'ep:${srcEp.seasonNumber}:${srcEp.episodeNumber}:${srcEp.episodeNumberEnd ?? ''}';
          final existingMain = targetMainBySlot[slotKey];
          if (existingMain != null) {
            targetEpisodeId = existingMain.id;
          } else {
            final epSuffix = srcEp.episodeNumberEnd != null
                ? 'E${srcEp.episodeNumber}-${srcEp.episodeNumberEnd}'
                : 'E${srcEp.episodeNumber}';
            targetEpisodeId = ScrapeWorkPersister.reserveEpisodeId(
              reserved,
              '${enrichedTarget.id}::main::S${srcEp.seasonNumber}::$epSuffix',
            );
            final created = Episode(
              id: targetEpisodeId,
              workId: enrichedTarget.id,
              seasonNumber: srcEp.seasonNumber,
              episodeNumber: srcEp.episodeNumber,
              episodeNumberEnd: srcEp.episodeNumberEnd,
              category: EpisodeCategory.main,
              title: srcEp.title,
              overview: srcEp.overview,
              stillPath: srcEp.stillPath,
            );
            targetMainBySlot[slotKey] = created;
            episodesToUpsert[targetEpisodeId] = created;
          }
        } else {
          // 剧场版 / 单部正片（episodeNumber == null）合并至目标正片单集下作为多版本变体，严禁误归入特典。
          final slotKey = 'feature:${srcEp.seasonNumber}';
          final existingFeature =
              targetMainBySlot[slotKey] ?? targetFeatureMain;
          if (existingFeature != null) {
            targetEpisodeId = existingFeature.id;
          } else {
            targetEpisodeId = ScrapeWorkPersister.reserveEpisodeId(
              reserved,
              '${enrichedTarget.id}::main:${srcEp.seasonNumber}:unnumbered::feature',
            );
            final created = Episode(
              id: targetEpisodeId,
              workId: enrichedTarget.id,
              seasonNumber: srcEp.seasonNumber,
              episodeNumber: null,
              category: EpisodeCategory.main,
              title: srcEp.title,
              overview: srcEp.overview,
              stillPath: srcEp.stillPath,
            );
            targetMainBySlot[slotKey] = created;
            targetFeatureMain ??= created;
            episodesToUpsert[targetEpisodeId] = created;
          }
        }
      } else {
        // 不同原始特典保持独立，同一原始特典的多版本沿用第一次分配的目标标识。
        targetEpisodeId = ScrapeWorkPersister.reserveEpisodeId(
          reserved,
          '${enrichedTarget.id}::extra::${srcEp.extraType?.name ?? 'sp'}::${variant.relativePath}',
        );
        episodesToUpsert[targetEpisodeId] = Episode(
          id: targetEpisodeId,
          workId: enrichedTarget.id,
          seasonNumber: srcEp.seasonNumber,
          episodeNumber: srcEp.episodeNumber,
          category: EpisodeCategory.extra,
          extraType: srcEp.extraType,
          title: srcEp.title,
          overview: srcEp.overview,
          stillPath: srcEp.stillPath,
        );
      }

      targetBySource[srcEp.id] = targetEpisodeId;
      variantsToUpsert.add(
        variant.copyWith(workId: enrichedTarget.id, episodeId: targetEpisodeId),
      );
    }

    return (
      target: enrichedTarget,
      episodes: episodesToUpsert.values.toList(growable: false),
      variants: variantsToUpsert,
      retiredEpisodeIds: [for (final ep in sourceEpisodes) ep.id],
      retireSource: true,
    );
  }
}

/// 当待复核/待绑定的作品自身无任何正片，且同媒体源内已存在匹配的正片或已入库条目时，
/// 返回应当自动并入的目标作品实体（严格禁止跨不同媒体源自动合并）。
Future<Work?> findAutoMergeTargetInRepo(
  LibraryRepository repo, {
  required String sourceWorkId,
  int? bangumiId,
  int? tmdbId,
  TmdbMediaType? tmdbMediaType,
  int? matchedSeason,
}) async {
  final sourceEps = await repo.getEpisodesByWork(sourceWorkId);
  final hasMainEpisode = sourceEps.any(
    (e) => e.category == EpisodeCategory.main,
  );
  if (hasMainEpisode) return null;

  final sourceVariants = await repo.getVariantsByWork(sourceWorkId);
  final sourceIds = {for (final v in sourceVariants) v.sourceId};

  final allWorks = await repo.getAllWorks();
  final candidates = <Work>[];
  for (final w in allWorks) {
    if (w.id == sourceWorkId) continue;
    final confirmed =
        w.scrapeStatus == ScrapeStatus.matched || w.isManualLocked;
    if (!confirmed) continue;

    final matchesBgm =
        bangumiId != null && bangumiId > 0 && w.bangumiId == bangumiId;
    final matchesTmdb =
        tmdbId != null &&
        tmdbId > 0 &&
        w.tmdbId == tmdbId &&
        (tmdbMediaType == null ||
            w.tmdbMediaType == null ||
            w.tmdbMediaType == tmdbMediaType) &&
        (tmdbMediaType == TmdbMediaType.movie ||
            matchedSeason == null ||
            w.matchedSeason == null ||
            w.matchedSeason == matchedSeason);

    if (matchesBgm || matchesTmdb) {
      if (sourceIds.isNotEmpty) {
        final targetVariants = await repo.getVariantsByWork(w.id);
        final sharesSameSource = targetVariants.any(
          (v) => sourceIds.contains(v.sourceId),
        );
        if (!sharesSameSource) continue;
      }
      candidates.add(w);
    }
  }
  if (candidates.isEmpty) return null;

  for (final c in candidates) {
    final eps = await repo.getEpisodesByWork(c.id);
    if (eps.any((e) => e.category == EpisodeCategory.main)) {
      return c;
    }
  }
  return candidates.first;
}
