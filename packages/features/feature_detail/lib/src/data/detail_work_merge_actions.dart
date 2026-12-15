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
    selectedVariantIds: variantIds,
    forceCategory: targetCategory,
  );

  /// 绑定作品为纯 `Bangumi` 独立条目（无需 `TMDB`）并加锁。
  static Future<Work> bindWorkBangumiOnly({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required BangumiService bangumiService,
    required String workId,
    required BangumiSubjectCandidate bangumiSubject,
  }) async {
    final binding = await ManualWorkBinding.begin(repository, workId);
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

    final updated = binding.build(subject: subject);
    await binding.commitWithEpisodes(updated, bangumiEpisodes: bgmEpisodes);
    await SeriesAutoLinker.reconcileAll(
      repository: repository,
      bangumiService: bangumiService,
      focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
      focusWorkIds: {updated.id},
    );
    await renameCommittedWorkPhotos(
      photosStorage.renameWorkFolderIfNeeded,
      updated.id,
      updated.title,
    );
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
    final binding = await ManualWorkBinding.begin(repository, workId);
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

    final updated = binding.build(
      subject: subject,
      tmdb: tmdbDetail,
      season: seasonDetail,
      seasonNumber: request.tmdbSeasonNumber,
    );
    await binding.commitWithEpisodes(
      updated,
      bangumiEpisodes: bgmEpisodes,
      season: seasonDetail,
      startEpisodeNumber: request.startEpisodeNumber,
      customSlots: request.customSlotsByVariantId,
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
    await renameCommittedWorkPhotos(
      photosStorage.renameWorkFolderIfNeeded,
      updated.id,
      updated.title,
    );
    return (await repository.findWorkById(workId)) ?? updated;
  }

  static Future<WorkMergeOutcome> _transferVariantsToTarget({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required String sourceWorkId,
    required String targetWorkId,
    List<String>? selectedVariantIds,
    EpisodeCategory? forceCategory,
  }) async {
    final chosenIds = selectedVariantIds?.toList(growable: false);
    await ReleaseGroups.prepare();
    late final List<Episode> existingEpisodes;
    final applied = repository.applyWorkMerge(
      sourceWorkId: sourceWorkId,
      targetWorkId: targetWorkId,
      plan: (snapshot) {
        existingEpisodes = snapshot.targetEpisodes;
        return ManualWorkTransfer.planMerge(
          snapshot: snapshot,
          selectedIds: chosenIds,
          forceCategory: forceCategory,
        );
      },
    );

    final failures = await WorkTransferCompletion.finish(
      repository: repository,
      sourceWorkId: sourceWorkId,
      applied: applied,
      existingEpisodes: existingEpisodes,
      mergePhotos: photosStorage.mergeWorkPhotos,
    );
    return WorkMergeOutcome(
      targetWork: applied.target,
      movedVariantCount: applied.variants.length,
      sourceWorkDeleted: applied.retireSource,
      sourceWorkId: sourceWorkId,
      followUpFailures: failures,
    );
  }
}
