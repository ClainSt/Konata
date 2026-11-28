import 'dart:developer' as developer;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_storage/konata_storage.dart';

import 'detail_edit_models.dart';

/// 作品合并、文件拆分归档、双源混合绑定及纯 `Bangumi` 绑定底层执行助手（零 Riverpod）。
abstract final class DetailWorkMergeHelper {
  /// 将整部作品迁移至已有作品。
  static Future<WorkMergeOutcome> mergeWorkIntoExisting({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required String sourceWorkId,
    required String targetWorkId,
    EpisodeCategory? forceCategory,
  }) => _transferVariantsToTarget(
    repository: repository,
    photosStorage: photosStorage,
    sourceWorkId: sourceWorkId,
    targetWorkId: targetWorkId,
    forceCategory: forceCategory,
    avoidExtraSlotCollision: true,
  );

  /// 将勾选的物理文件迁移至库内其他作品。
  static Future<WorkMergeOutcome> moveVariantsToExistingWork({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required String sourceWorkId,
    required List<String> variantIds,
    required String targetWorkId,
    required EpisodeCategory targetCategory,
  }) => _transferVariantsToTarget(
    repository: repository,
    photosStorage: photosStorage,
    sourceWorkId: sourceWorkId,
    targetWorkId: targetWorkId,
    selectedVariantIds: variantIds.toSet(),
    forceCategory: targetCategory,
    avoidExtraSlotCollision: targetCategory == EpisodeCategory.extra,
  );

  /// 绑定作品为纯 `Bangumi` 独立条目（无需 `TMDB`）并加锁。
  static Future<Work> bindWorkBangumiOnly({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required BangumiService bangumiService,
    required String workId,
    required BangumiSubjectCandidate bangumiSubject,
  }) async {
    final existing = await repository.findWorkById(workId);
    if (existing == null) {
      throw StateError('作品不存在: $workId');
    }
    var subject = bangumiSubject;
    if (subject.score == null ||
        (subject.summary == null || subject.summary!.trim().isEmpty) ||
        subject.posterUrl == null) {
      try {
        final full = await bangumiService.getSubjectDetail(
          subject.id,
          priority: RequestPriority.interactive,
        );
        if (full != null) subject = full;
      } catch (error) {
        developer.log(
          '补充 Bangumi 详情失败，继续使用既有摘要',
          name: 'konata.detail_work_merge_actions',
          error: error,
        );
      }
    }

    var bgmEpisodes = const <BangumiEpisodeEntry>[];
    try {
      bgmEpisodes = await bangumiService.getSubjectEpisodes(
        subject.id,
        type: null,
        priority: RequestPriority.interactive,
      );
    } catch (error) {
      developer.log(
        '拉取 Bangumi 剧集失败，继续本地映射',
        name: 'konata.detail_work_merge_actions',
        error: error,
      );
    }

    final updated = existing.copyWith(
      bangumiId: subject.id,
      title: subject.displayTitle,
      originalTitle: subject.name.isNotEmpty
          ? subject.name
          : existing.originalTitle,
      year: subject.year ?? existing.year,
      overview: (subject.summary != null && subject.summary!.trim().isNotEmpty)
          ? subject.summary!.trim()
          : existing.overview,
      posterPath: subject.posterUrl ?? existing.posterPath,
      bangumiPosterPath: subject.posterUrl ?? existing.bangumiPosterPath,
      bangumiScore: subject.score ?? existing.bangumiScore,
      isManualLocked: true,
      metadataLocked: true,
      clearReviewReason: true,
      scrapeStatus: ScrapeStatus.matched,
    );
    await repository.upsertWork(updated);
    await repository.clearScrapeCandidates(workId);
    await _syncBangumiOnlyEpisodes(
      repository: repository,
      work: updated,
      bgmEpisodes: bgmEpisodes,
    );
    await SeriesAutoLinker.reconcileAll(
      repository: repository,
      bangumiService: bangumiService,
      focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
      focusWorkIds: {updated.id},
    );
    await photosStorage.renameWorkFolderIfNeeded(updated.id, updated.title);
    return (await repository.findWorkById(workId)) ?? updated;
  }

  /// 执行 `Bangumi` 独立条目与 `TMDB` 指定季/集的双源混合绑定。
  static Future<Work> bindWorkHybrid({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required TmdbService tmdbService,
    required BangumiService bangumiService,
    required String workId,
    required HybridMatchRequest request,
  }) async {
    final existing = await repository.findWorkById(workId);
    if (existing == null) {
      throw StateError('作品不存在: $workId');
    }
    var subject = request.bangumiSubject;
    if (subject.score == null ||
        (subject.summary == null || subject.summary!.trim().isEmpty) ||
        subject.posterUrl == null) {
      try {
        final full = await bangumiService.getSubjectDetail(
          subject.id,
          priority: RequestPriority.interactive,
        );
        if (full != null) subject = full;
      } catch (error) {
        developer.log(
          '补充 Bangumi 详情失败，继续混合绑定',
          name: 'konata.detail_work_merge_actions',
          error: error,
        );
      }
    }

    final tmdbDetail = request.tmdbDetail;
    TmdbSeasonDetail? seasonDetail;
    if (tmdbDetail.mediaType == TmdbMediaType.tv) {
      try {
        seasonDetail = await tmdbService.getSeasonDetail(
          tmdbDetail.tmdbId,
          request.tmdbSeasonNumber,
          priority: RequestPriority.interactive,
        );
      } catch (error) {
        developer.log(
          '拉取 TMDB 目标季详情失败，按纯信息降级绑定',
          name: 'konata.detail_work_merge_actions',
          error: error,
        );
      }
    }

    var bgmEpisodes = const <BangumiEpisodeEntry>[];
    try {
      bgmEpisodes = await bangumiService.getSubjectEpisodes(
        subject.id,
        type: null,
        priority: RequestPriority.interactive,
      );
    } catch (error) {
      developer.log(
        '拉取 Bangumi 剧集失败，继续 TMDB 单集标题匹配',
        name: 'konata.detail_work_merge_actions',
        error: error,
      );
    }

    final updated = existing.copyWith(
      tmdbId: tmdbDetail.tmdbId,
      tmdbMediaType: tmdbDetail.mediaType,
      bangumiId: subject.id,
      tvdbId: tmdbDetail.tvdbId ?? existing.tvdbId,
      matchedSeason: tmdbDetail.mediaType == TmdbMediaType.tv
          ? request.tmdbSeasonNumber
          : null,
      title: subject.displayTitle,
      originalTitle: subject.name.isNotEmpty
          ? subject.name
          : (tmdbDetail.originalTitle ?? existing.originalTitle),
      year: subject.year ?? tmdbDetail.year ?? existing.year,
      overview: (subject.summary != null && subject.summary!.trim().isNotEmpty)
          ? subject.summary!.trim()
          : (tmdbDetail.overview ?? existing.overview),
      posterPath:
          subject.posterUrl ?? tmdbDetail.posterPath ?? existing.posterPath,
      bangumiPosterPath: subject.posterUrl ?? existing.bangumiPosterPath,
      backdropPath: tmdbDetail.backdropPath ?? existing.backdropPath,
      logoPath: tmdbDetail.logoPath ?? existing.logoPath,
      voteAverage: tmdbDetail.voteAverage ?? existing.voteAverage,
      bangumiScore: subject.score ?? existing.bangumiScore,
      isManualLocked: true,
      metadataLocked: true,
      clearReviewReason: true,
      scrapeStatus: ScrapeStatus.matched,
    );
    await repository.upsertWork(updated);
    await repository.clearScrapeCandidates(workId);
    await _syncHybridEpisodesAndVariants(
      repository: repository,
      work: updated,
      seasonDetail: seasonDetail,
      bgmEpisodes: bgmEpisodes,
      tmdbSeasonNumber: request.tmdbSeasonNumber,
      startEpisodeNumber: request.startEpisodeNumber,
      customSlotsByVariantId: request.customSlotsByVariantId,
    );
    await SeriesAutoLinker.reconcileAll(
      repository: repository,
      bangumiService: bangumiService,
      tmdbCollectionIdByTmdbId: {
        if (tmdbDetail.collectionId != null && tmdbDetail.collectionId! > 0)
          tmdbDetail.tmdbId: tmdbDetail.collectionId!,
      },
      focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
      focusWorkIds: {updated.id},
    );
    await photosStorage.renameWorkFolderIfNeeded(updated.id, updated.title);
    return (await repository.findWorkById(workId)) ?? updated;
  }

  /// 在一致快照内规划独立作品的初始分集及物理文件归属。
  static WorkRelationMergePlan planIndependentSplit({
    required Work target,
    required List<Episode> sourceEpisodes,
    required List<MediaVariant> sourceVariants,
    required List<MediaVariant> selected,
  }) {
    final sourceEpisodeById = {for (final e in sourceEpisodes) e.id: e};
    final movedEpisodes = <String, Episode>{};
    final movedVariants = <MediaVariant>[];
    for (final variant in selected) {
      final original = sourceEpisodeById[variant.episodeId];
      final episode = original == null
          ? null
          : movedEpisodes.putIfAbsent(
              original.id,
              () => Episode(
                id: ScrapeWorkPersister.deterministicId(
                  '${target.id}::split::${original.id}',
                ),
                workId: target.id,
                seasonNumber: original.seasonNumber,
                episodeNumber: original.episodeNumber,
                episodeNumberEnd: original.episodeNumberEnd,
                category: original.category,
                extraType: original.extraType,
                title: original.title,
                overview: original.overview,
              ),
            );
      movedVariants.add(
        variant.copyWith(
          workId: target.id,
          episodeId: episode?.id,
          clearEpisodeId: episode == null,
          // 新目标的分集是临时映射，精确绑定仍按原有规则重新映射。
          mappingLocked: false,
          workLocked: true,
        ),
      );
    }
    final selectedIds = selected.map((v) => v.id).toSet();
    final remaining = sourceVariants
        .where((v) => !selectedIds.contains(v.id))
        .toList();
    final keptEpisodeIds = remaining.map((v) => v.episodeId).toSet();
    return (
      target: target,
      episodes: movedEpisodes.values.toList(),
      variants: movedVariants,
      retiredEpisodeIds: [
        for (final e in sourceEpisodes)
          if (!keptEpisodeIds.contains(e.id)) e.id,
      ],
      retireSource: remaining.isEmpty,
    );
  }

  static Future<void> _syncBangumiOnlyEpisodes({
    required LibraryRepository repository,
    required Work work,
    required List<BangumiEpisodeEntry> bgmEpisodes,
  }) async {
    await ReleaseGroups.prepare();
    final variants = await repository.getVariantsByWork(work.id);
    final videoVariants =
        variants.where((v) => v.assetKind == AssetKind.video).toList()
          ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
    if (videoVariants.isEmpty) return;

    final mainBgmBySort = <int, BangumiEpisodeEntry>{
      for (final e in bgmEpisodes)
        if (e.type == 0 && e.sort != null) e.sort!.round(): e,
    };
    final episodeByKey = <String, Episode>{};
    var fallbackMainNum = 1;
    for (final v in videoVariants) {
      final parsed = BdripParser.parseFileName(v.fileName);
      final isExtra = parsed.extraType != null;
      final category = isExtra ? EpisodeCategory.extra : EpisodeCategory.main;
      final season = isExtra ? 0 : 1;
      final epNum = parsed.episode ?? (isExtra ? null : fallbackMainNum++);
      final key =
          '${category.name}:$season:${epNum ?? 'none'}:${parsed.extraType?.name ?? ''}';
      var ep = episodeByKey[key];
      if (ep == null) {
        final bgmEp = !isExtra && epNum != null ? mainBgmBySort[epNum] : null;
        final title = isExtra
            ? '${(parsed.extraType?.name ?? 'SP').toUpperCase()} ${epNum?.toString().padLeft(2, '0') ?? ''}'
                  .trim()
            : (bgmEp?.displayName ?? '第 ${epNum ?? 1} 话');
        ep = Episode(
          id: ScrapeWorkPersister.deterministicId('${work.id}::$key'),
          workId: work.id,
          seasonNumber: season,
          episodeNumber: epNum,
          category: category,
          extraType: parsed.extraType,
          title: title,
        );
        await repository.upsertEpisode(ep);
        episodeByKey[key] = ep;
      }
      await repository.upsertMediaVariant(
        v.copyWith(episodeId: ep.id, mappingLocked: true, workLocked: true),
      );
    }
    await repository.deleteOrphanEpisodes(work.id);
  }

  static Future<void> _syncHybridEpisodesAndVariants({
    required LibraryRepository repository,
    required Work work,
    required TmdbSeasonDetail? seasonDetail,
    required List<BangumiEpisodeEntry> bgmEpisodes,
    required int tmdbSeasonNumber,
    required int startEpisodeNumber,
    Map<String, ({int season, int episode})>? customSlotsByVariantId,
  }) async {
    await ReleaseGroups.prepare();
    final variants = await repository.getVariantsByWork(work.id);
    final videoVariants =
        variants.where((v) => v.assetKind == AssetKind.video).toList()
          ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
    if (videoVariants.isEmpty) return;

    final tmdbEpByNum = <int, TmdbEpisodeDetail>{
      for (final e in seasonDetail?.episodes ?? const <TmdbEpisodeDetail>[])
        e.episodeNumber: e,
    };
    final bgmEpByNum = <int, BangumiEpisodeEntry>{
      for (final e in bgmEpisodes)
        if (e.type == 0 && e.sort != null) e.sort!.round(): e,
    };
    final episodeByKey = <String, Episode>{};
    var nextSeqEp = startEpisodeNumber <= 0 ? 1 : startEpisodeNumber;
    for (final v in videoVariants) {
      final override = customSlotsByVariantId?[v.id];
      final targetSeason = override?.season ?? tmdbSeasonNumber;
      final targetEp = override?.episode ?? nextSeqEp++;
      final key = '${EpisodeCategory.main.name}:$targetSeason:$targetEp:';
      var ep = episodeByKey[key];
      if (ep == null) {
        final tmdbEp = targetSeason == tmdbSeasonNumber
            ? tmdbEpByNum[targetEp]
            : null;
        final bgmEp = bgmEpByNum[targetEp];
        final title = (tmdbEp != null && tmdbEp.title.trim().isNotEmpty)
            ? tmdbEp.title.trim()
            : (bgmEp?.displayName ?? '第 $targetEp 话');
        ep = Episode(
          id: ScrapeWorkPersister.deterministicId('${work.id}::$key'),
          workId: work.id,
          seasonNumber: targetSeason,
          episodeNumber: targetEp,
          category: EpisodeCategory.main,
          title: title,
          overview: tmdbEp?.overview,
          stillPath: tmdbEp?.stillPath,
        );
        await repository.upsertEpisode(ep);
        episodeByKey[key] = ep;
      }
      await repository.upsertMediaVariant(
        v.copyWith(episodeId: ep.id, mappingLocked: true, workLocked: true),
      );
    }
    await repository.deleteOrphanEpisodes(work.id);
  }

  static Future<WorkMergeOutcome> _transferVariantsToTarget({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required String sourceWorkId,
    required String targetWorkId,
    Set<String>? selectedVariantIds,
    EpisodeCategory? forceCategory,
    required bool avoidExtraSlotCollision,
  }) async {
    await ReleaseGroups.prepare();
    final movedVariantEpisodes = <String, Episode?>{};
    final applied = repository.applyWorkMerge(
      sourceWorkId: sourceWorkId,
      targetWorkId: targetWorkId,
      plan: (snapshot) {
        final sourceEpisodes = snapshot.sourceEpisodes;
        final targetEpisodes = snapshot.targetEpisodes;
        final targetVariants = snapshot.targetVariants;
        final targetWork = snapshot.target;
        final variantsToMove = snapshot.sourceVariants
            .where(
              (v) =>
                  selectedVariantIds == null ||
                  selectedVariantIds.contains(v.id),
            )
            .toList();
        if (selectedVariantIds != null &&
            (variantsToMove.isEmpty ||
                variantsToMove.length != selectedVariantIds.length)) {
          throw StateError('选中的文件归属已经变化，请重新选择');
        }
        final plannedEpisodes = <Episode>[];
        final plannedVariants = <MediaVariant>[];
        final sourceEpById = <String, Episode>{
          for (final ep in sourceEpisodes) ep.id: ep,
        };
        final targetEpByKey = <String, Episode>{
          for (final ep in targetEpisodes)
            _episodeSlotKey(
              ep.category,
              ep.seasonNumber,
              ep.episodeNumber,
              ep.extraType,
            ): ep,
        };
        final occupiedEpIds = <String>{
          for (final v in targetVariants)
            if (v.episodeId != null) v.episodeId!,
        };

        final nextMainEpBySeason = <int, int>{};
        final nextExtraEpByKind = <ExtraKind, int>{};
        for (final ep in targetEpisodes) {
          final epNum = ep.episodeNumber ?? 0;
          if (ep.category == EpisodeCategory.main) {
            final prev = nextMainEpBySeason[ep.seasonNumber] ?? 0;
            if (epNum > prev) nextMainEpBySeason[ep.seasonNumber] = epNum;
          } else {
            final kind = ep.extraType ?? ExtraKind.sp;
            final prev = nextExtraEpByKind[kind] ?? 0;
            if (epNum > prev) nextExtraEpByKind[kind] = epNum;
          }
        }

        final sorted = List<MediaVariant>.of(variantsToMove)
          ..sort(
            (a, b) => a.relativePath.toLowerCase().compareTo(
              b.relativePath.toLowerCase(),
            ),
          );

        for (final variant in sorted) {
          if (variant.assetKind != AssetKind.video) {
            plannedVariants.add(
              variant.copyWith(
                workId: targetWork.id,
                clearEpisodeId: true,
                workLocked: true,
              ),
            );
            movedVariantEpisodes[variant.id] = null;
            continue;
          }

          final oldEp = variant.episodeId != null
              ? sourceEpById[variant.episodeId!]
              : null;
          final destCategory =
              forceCategory ?? (oldEp?.category ?? EpisodeCategory.main);

          late final int destSeason;
          late final int destEpNum;
          int? destEpEnd;
          ExtraKind? destExtraKind;

          if (destCategory == EpisodeCategory.extra) {
            destSeason = 0;
            destExtraKind = _resolveExtraKindForVariant(variant, oldEp);
            final candidateNum = (oldEp?.category == EpisodeCategory.extra
                ? oldEp?.episodeNumber
                : null);
            final candidateKey = candidateNum != null && candidateNum > 0
                ? _episodeSlotKey(
                    EpisodeCategory.extra,
                    0,
                    candidateNum,
                    destExtraKind,
                  )
                : null;
            final collides =
                candidateKey != null &&
                avoidExtraSlotCollision &&
                targetEpByKey[candidateKey] != null &&
                occupiedEpIds.contains(targetEpByKey[candidateKey]!.id);
            if (candidateNum == null || candidateNum <= 0 || collides) {
              final next = (nextExtraEpByKind[destExtraKind] ?? 0) + 1;
              nextExtraEpByKind[destExtraKind] = next;
              destEpNum = next;
            } else {
              destEpNum = candidateNum;
              final prev = nextExtraEpByKind[destExtraKind] ?? 0;
              if (destEpNum > prev) {
                nextExtraEpByKind[destExtraKind] = destEpNum;
              }
            }
          } else {
            final preferredSeason =
                targetWork.matchedSeason ??
                ((oldEp != null && oldEp.seasonNumber > 0)
                    ? oldEp.seasonNumber
                    : 1);
            destSeason = preferredSeason <= 0 ? 1 : preferredSeason;
            final canKeepNum =
                oldEp?.category == EpisodeCategory.main &&
                oldEp?.episodeNumber != null &&
                oldEp!.episodeNumber! > 0;
            if (canKeepNum) {
              destEpNum = oldEp.episodeNumber!;
              destEpEnd = oldEp.episodeNumberEnd;
              final prev = nextMainEpBySeason[destSeason] ?? 0;
              final coveredMax = destEpEnd ?? destEpNum;
              if (coveredMax > prev) {
                nextMainEpBySeason[destSeason] = coveredMax;
              }
            } else {
              final next = (nextMainEpBySeason[destSeason] ?? 0) + 1;
              nextMainEpBySeason[destSeason] = next;
              destEpNum = next;
            }
          }

          final key = _episodeSlotKey(
            destCategory,
            destSeason,
            destEpNum,
            destExtraKind,
          );
          var targetEp = targetEpByKey[key];
          if (targetEp == null) {
            final title =
                (oldEp != null &&
                    oldEp.category == destCategory &&
                    (oldEp.title?.trim().isNotEmpty ?? false))
                ? oldEp.title!.trim()
                : (destCategory == EpisodeCategory.extra
                      ? '${(destExtraKind?.name ?? 'SP').toUpperCase()} ${destEpNum.toString().padLeft(2, '0')}'
                      : (destEpEnd != null
                            ? '第 $destEpNum-$destEpEnd 话'
                            : '第 $destEpNum 话'));
            targetEp = Episode(
              id: ScrapeWorkPersister.deterministicId('${targetWork.id}::$key'),
              workId: targetWork.id,
              seasonNumber: destSeason,
              episodeNumber: destEpNum,
              episodeNumberEnd: destCategory == EpisodeCategory.main
                  ? destEpEnd
                  : null,
              category: destCategory,
              extraType: destExtraKind,
              title: title,
              overview: oldEp?.category == destCategory
                  ? oldEp?.overview
                  : null,
              stillPath: oldEp?.category == destCategory
                  ? oldEp?.stillPath
                  : null,
            );
            plannedEpisodes.add(targetEp);
            targetEpByKey[key] = targetEp;
          }

          occupiedEpIds.add(targetEp.id);
          movedVariantEpisodes[variant.id] = targetEp;
          plannedVariants.add(
            variant.copyWith(
              workId: targetWork.id,
              episodeId: targetEp.id,
              workLocked: true,
              mappingLocked: true,
            ),
          );
        }

        final movedIds = plannedVariants.map((v) => v.id).toSet();
        final remaining = snapshot.sourceVariants
            .where((v) => !movedIds.contains(v.id))
            .toList();
        final keptEpisodeIds = remaining.map((v) => v.episodeId).toSet();
        return (
          target: targetWork,
          episodes: plannedEpisodes,
          variants: plannedVariants,
          retiredEpisodeIds: sourceEpisodes
              .where((episode) => !keptEpisodeIds.contains(episode.id))
              .map((episode) => episode.id)
              .toList(),
          retireSource: remaining.isEmpty,
        );
      },
    );

    // 资料库已提交。后置库或文件操作异常不能伪装成关系回滚。
    final failures = <WorkMergeFollowUp>{};
    Future<void> followUp(
      WorkMergeFollowUp step,
      Future<void> Function() action,
    ) async {
      try {
        await action();
      } catch (error) {
        failures.add(step);
        developer.log(
          '作品归属已提交，后置步骤 ${step.name} 未完成：${error.runtimeType}',
          name: 'konata.detail_work_merge_actions',
        );
      }
    }

    await followUp(WorkMergeFollowUp.playbackHistory, () async {
      if (!repository.migrateWorkPlaybackHistory(
        sourceWorkId: sourceWorkId,
        movedVariantEpisodesByTarget: {targetWorkId: movedVariantEpisodes},
        sourceRetired: applied.retireSource,
      )) {
        failures.add(WorkMergeFollowUp.playbackHistory);
      }
    });
    if (applied.retireSource) {
      await followUp(
        WorkMergeFollowUp.scrapeCandidates,
        () => repository.clearScrapeCandidates(sourceWorkId),
      );
      await followUp(
        WorkMergeFollowUp.photos,
        () => photosStorage.mergeWorkPhotos(
          sourceWorkId: sourceWorkId,
          targetWorkId: targetWorkId,
          targetTitle: applied.target.title,
        ),
      );
    }
    return WorkMergeOutcome(
      targetWork: applied.target,
      movedVariantCount: applied.variants.length,
      sourceWorkDeleted: applied.retireSource,
      sourceWorkId: sourceWorkId,
      followUpFailures: Set.unmodifiable(failures),
    );
  }

  static String _episodeSlotKey(
    EpisodeCategory category,
    int seasonNumber,
    int? episodeNumber,
    ExtraKind? extraType,
  ) =>
      '${category.name}:$seasonNumber:${episodeNumber ?? 'none'}:${extraType?.name ?? ''}';

  static ExtraKind _resolveExtraKindForVariant(
    MediaVariant variant,
    Episode? sourceEp,
  ) {
    return sourceEp?.extraType ??
        CloudMediaClassifier.detectExtraKind(
          fileName: variant.fileName,
          relativePath: variant.relativePath,
        ) ??
        BdripParser.parseFileName(variant.fileName).extraType ??
        ExtraKind.sp;
  }
}
