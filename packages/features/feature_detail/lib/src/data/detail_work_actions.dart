import 'dart:developer' as developer;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'artwork_crop_math.dart';
import 'detail_artwork_edits.dart';
import 'detail_edit_models.dart';
import 'detail_manual_edits.dart';
import 'detail_work_merge_actions.dart';
import 'detail_work_series_actions.dart';
import 'local_artwork_cropper.dart';

/// 将 [PhotosStorage] 适配为 `engine_scraping` 所需的 [WorkArtworkStoragePort] 端口。
final class PhotosStorageArtworkPortAdapter implements WorkArtworkStoragePort {
  /// 创建图片目录管理适配器。
  const PhotosStorageArtworkPortAdapter(this._photosStorage);

  final PhotosStorage _photosStorage;

  @override
  Future<void> renameWorkFolderIfNeeded(String workId, String newTitle) =>
      _photosStorage.renameWorkFolderIfNeeded(workId, newTitle);

  @override
  Future<void> mergeWorkPhotos({
    required String sourceWorkId,
    required String targetWorkId,
    String? targetTitle,
  }) => _photosStorage.mergeWorkPhotos(
    sourceWorkId: sourceWorkId,
    targetWorkId: targetWorkId,
    targetTitle: targetTitle,
  );

  @override
  Future<bool> deleteManagedStill(String workId, String path) =>
      _photosStorage.deleteManagedArtworkFile(
        workId: workId,
        subfolder: PhotoSubfolder.thumbnails,
        path: path,
      );

  @override
  Future<void> deleteWorkPhotos(String workId) =>
      _photosStorage.deleteWorkPhotos(workId);
}

/// 作品详情页全部元数据、映射、艺术图、系列与合拆持久化业务执行器（零 Riverpod）。
final class DetailWorkActionsService {
  /// 创建详情页写操作协调服务。
  DetailWorkActionsService({
    required this._repository,
    required this._photosStorage,
    required this._domainEventBus,
    required this._tmdbService,
    required this._bangumiService,
    required this._scrapePipeline,
    this.mappingIndexProvider,
  });

  final LibraryRepository _repository;
  final PhotosStorage _photosStorage;
  final DomainEventBus _domainEventBus;
  final TmdbService _tmdbService;
  final BangumiService _bangumiService;
  final ScrapePipeline _scrapePipeline;

  /// 可选离线映射索引提供器。
  final Future<BangumiTmdbIndex?> Function()? mappingIndexProvider;

  void _publishWorkChanged(String workId, String reason) {
    final cleanId = workId.trim();
    if (cleanId.isEmpty) return;
    _domainEventBus.publish(
      LibraryWorkChangedEvent(
        workId: WorkId.trusted(cleanId),
        reason: reason,
        occurredAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// 为缺少 Bangumi 评分的作品补充评分与封面，不能改变已经确认的条目。
  Future<void> ensureWorkBangumiScore(
    String workId, {
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => isCancelled?.call() ?? false;
    if (cancelled()) return;
    final work = await _repository.findWorkById(workId);
    if (cancelled() || work == null || work.bangumiScore != null) return;
    var id = work.bangumiId;
    if (id == null) {
      if (work.tmdbId == null ||
          work.tmdbMediaType == null ||
          work.isManualLocked ||
          work.metadataLocked) {
        return;
      }
      try {
        final index = await mappingIndexProvider?.call();
        if (index != null) {
          final matches = index.lookupBangumiIdsByTmdb(
            mediaType: work.tmdbMediaType!,
            tmdbId: work.tmdbId!,
            season: work.matchedSeason,
          );
          final ids = {for (final match in matches) match.bangumiId};
          // 多部独立特别篇经常共用一个 TMDB 季，反查顺序不代表匹配程度。
          if (ids.length > 1) return;
          id = ids.singleOrNull;
          if (id == null &&
              index
                  .lookupBangumiIdsByTmdb(
                    mediaType: work.tmdbMediaType!,
                    tmdbId: work.tmdbId!,
                  )
                  .isNotEmpty) {
            return;
          }
        }
      } catch (error) {
        developer.log(
          '反查 Bangumi 映射失败',
          name: 'konata.detail_work_actions',
          error: error,
        );
      }
    }
    if (cancelled()) return;
    BangumiSubjectCandidate? subject;
    if (id != null) {
      try {
        subject = await _bangumiService.getSubjectDetail(
          id,
          priority: RequestPriority.interactive,
        );
      } catch (error) {
        developer.log(
          '读取 Bangumi 评分失败',
          name: 'konata.detail_work_actions',
          error: error,
        );
      }
    }
    if (cancelled()) return;
    if (subject == null && work.title.trim().isNotEmpty) {
      if (id == null &&
          (work.year == null ||
              (work.matchedSeason != null && work.matchedSeason != 1))) {
        return;
      }
      try {
        final candidates = await _bangumiService.searchSubjectsProgressive(
          work.title,
          priority: RequestPriority.interactive,
        );
        subject = candidates
            .where(
              (item) =>
                  id != null ? item.id == id : _sameTitleAndYear(work, item),
            )
            .singleOrNull;
      } catch (error) {
        developer.log(
          '按标题查找 Bangumi 评分失败',
          name: 'konata.detail_work_actions',
          error: error,
        );
      }
    }
    if (cancelled() || subject == null || (id != null && subject.id != id)) {
      return;
    }
    final poster =
        work.bangumiPosterPath ??
        (work.posterLocked ? null : subject.posterUrl);
    if (subject.score == null &&
        (id == null || poster == work.bangumiPosterPath)) {
      return;
    }
    try {
      // 详情可能在后台请求期间切季、解绑或被移除。校验与更新共用同一写事务。
      await _repository.upsertWork(
        work.copyWith(
          bangumiId: subject.id,
          bangumiScore: subject.score,
          bangumiPosterPath: poster,
        ),
        expected: work,
      );
    } on ScrapeWorkConflict {
      return;
    }
    _publishWorkChanged(workId, 'edited');
  }

  // 无编号时只采用标题、发行年份和载体一致的唯一候选，保留季号和副标题用于区分。
  static bool _sameTitleAndYear(Work work, BangumiSubjectCandidate candidate) {
    if (candidate.year == null || candidate.year != work.year) return false;
    final movie = const {
      '剧场版',
      '劇場版',
      '电影',
      '映画',
      'movie',
    }.contains(candidate.platform?.trim().toLowerCase());
    if (movie != (work.tmdbMediaType == TmdbMediaType.movie) ||
        candidate.isSpecialFormat) {
      return false;
    }
    String key(String? text) =>
        (text ?? '').trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final titles = {key(work.title), key(work.originalTitle)}..remove('');
    return titles.contains(key(candidate.name)) ||
        titles.contains(key(candidate.nameCn));
  }

  /// 详情页的三个编辑分区共用事务，仅在全部写入成功后刷新图片目录并通知受影响作品。
  Future<void> saveManualEdits({
    required String workId,
    WorkEditSnapshot? expected,
    WorkMetadataEdit? metadata,
    List<EpisodeFileMappingEdit> mappings = const [],
    List<SupplementaryScopeEdit> scopes = const [],
  }) async {
    if (metadata == null && mappings.isEmpty && scopes.isEmpty) return;
    final files = List<EpisodeFileMappingEdit>.of(mappings);
    final items = List<SupplementaryScopeEdit>.of(scopes);
    final affected = <String>{};
    String? rename;
    await _repository.applyManualEdit(workId, (plan) async {
      final existing = await _repository.findWorkById(workId);
      if (existing == null) throw StateError('作品已移除，请关闭编辑窗口');
      if (expected != null) {
        DetailManualEdits.checkWork(
          expected.work,
          existing,
          metadata: metadata != null,
          series: items.isNotEmpty,
        );
      }
      final lockFiles = await DetailManualEdits.planMappings(
        plan: plan,
        repository: _repository,
        workId: workId,
        mappings: files,
        expected: expected,
      );
      var next = existing;
      if (metadata != null) {
        next = _applyMetadata(existing, metadata);
        if (next.title != existing.title) rename = next.title;
      }
      if (lockFiles && !next.isManualLocked) {
        next = next.copyWith(isManualLocked: true);
      }
      if (!identical(next, existing)) {
        plan.work = (work: next, expected: existing);
      }
      if (metadata != null || files.isNotEmpty) affected.add(workId);
      if (items.isNotEmpty) {
        affected.addAll(
          await DetailWorkSeriesActionsHelper.planSupplementaryScopes(
            plan: plan,
            repository: _repository,
            edits: items,
            expected: expected,
            anchor: next,
          ),
        );
      }
    });
    for (final id in affected) {
      _publishWorkChanged(id, 'edited');
    }
    if (rename case final title?) {
      await renameCommittedWorkPhotos(
        _photosStorage.renameWorkFolderIfNeeded,
        workId,
        title,
      );
    }
  }

  static Work _applyMetadata(Work existing, WorkMetadataEdit edit) {
    final (:title, :originalTitle, :year, :overview, :lockMetadata) = edit;
    final nextLocked = lockMetadata || existing.metadataLocked;
    return Work(
      id: existing.id,
      tmdbId: existing.tmdbId,
      tmdbMediaType: existing.tmdbMediaType,
      bangumiId: existing.bangumiId,
      tvdbId: existing.tvdbId,
      matchedSeason: existing.matchedSeason,
      title: title.trim().isEmpty ? existing.title : title.trim(),
      originalTitle: (originalTitle ?? '').trim().isEmpty
          ? null
          : originalTitle!.trim(),
      year: year,
      overview: (overview ?? '').trim().isEmpty ? null : overview!.trim(),
      posterPath: existing.posterPath,
      posterFallback: existing.posterFallback,
      bangumiPosterPath: existing.bangumiPosterPath,
      backdropPath: existing.backdropPath,
      portraitBackdropPath: existing.portraitBackdropPath,
      logoPath: existing.logoPath,
      voteAverage: existing.voteAverage,
      bangumiScore: existing.bangumiScore,
      folderTmdbHint: existing.folderTmdbHint,
      isManualLocked: existing.isManualLocked || nextLocked,
      metadataLocked: nextLocked,
      posterLocked: existing.posterLocked,
      backdropLocked: existing.backdropLocked,
      portraitBackdropLocked: existing.portraitBackdropLocked,
      logoLocked: existing.logoLocked,
      logoNegativeUntil: existing.logoNegativeUntil,
      logoNegativeMask: existing.logoNegativeMask,
      scrapeStatus: existing.scrapeStatus,
      reviewReason: existing.reviewReason,
      seriesId: existing.seriesId,
      seriesOrder: existing.seriesOrder,
      seriesLabel: existing.seriesLabel,
      seriesLocked: existing.seriesLocked,
    );
  }

  /// 从磁盘读取本地图片原画句柄以供比例裁切框使用。
  Future<LoadedLocalArtwork> loadLocalArtworkForCrop(String filePath) {
    return LocalArtworkCropper.loadFromFilePath(filePath);
  }

  /// 裁切本地自定义图片并原子保存至受管图库目录，同时更新作品封面、背景或竖版原画与锁定状态。
  Future<String> cropAndSaveLocalArtwork({
    required Work work,
    required bool isPoster,
    bool isPortraitBackdrop = false,
    required LoadedLocalArtwork source,
    required ArtworkNormalizedCropRect cropRect,
  }) async {
    final saved = await DetailArtworkEdits.saveLocal(
      repository: _repository,
      photos: _photosStorage,
      expected: work,
      field: isPortraitBackdrop
          ? WorkResetField.portraitBackdrop
          : isPoster
          ? WorkResetField.poster
          : WorkResetField.backdrop,
      save: () => LocalArtworkCropper.cropAndSave(
        photosStorage: _photosStorage,
        workId: work.id,
        workTitle: work.title,
        isPoster: isPoster || isPortraitBackdrop,
        subfolder: (isPoster || isPortraitBackdrop)
            ? PhotoSubfolder.posters
            : PhotoSubfolder.backdrops,
        source: source,
        cropRect: cropRect,
      ),
    );
    _publishWorkChanged(work.id, 'edited');
    return saved;
  }

  /// 直接导入本地透明徽标保存至 `logos/` 并锁定。
  Future<String> saveLocalLogoArtwork({
    required Work work,
    required String sourceFilePath,
  }) async {
    final saved = await DetailArtworkEdits.saveLocal(
      repository: _repository,
      photos: _photosStorage,
      expected: work,
      field: WorkResetField.logo,
      save: () => LocalArtworkCropper.saveRawLocalArtwork(
        photosStorage: _photosStorage,
        workId: work.id,
        workTitle: work.title,
        subfolder: PhotoSubfolder.logos,
        sourceFilePath: sourceFilePath,
      ),
    );
    _publishWorkChanged(work.id, 'edited');
    return saved;
  }

  /// 规范化存储艺术图路径（自动还原 `Fanart.tv` 预览链接为原图地址）。
  static String? normalizeArtworkPathForPersist(String? rawPath) {
    final trimmed = rawPath?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    if (trimmed.toLowerCase().contains('fanart.tv')) {
      return FanartUrlHelper.toOriginalUrl(trimmed);
    }
    return trimmed;
  }

  /// 替换作品海报、背景图、竖版原画或透明标题徽标路径并持久化锁定。
  Future<void> updateWorkArtwork({
    required String workId,
    Work? expected,
    String? posterPath,
    String? backdropPath,
    String? portraitBackdropPath,
    String? logoPath,
  }) async {
    final poster = normalizeArtworkPathForPersist(posterPath);
    final backdrop = normalizeArtworkPathForPersist(backdropPath);
    final portrait = normalizeArtworkPathForPersist(portraitBackdropPath);
    final logo = normalizeArtworkPathForPersist(logoPath);
    if (poster == null &&
        backdrop == null &&
        portrait == null &&
        logo == null) {
      return;
    }
    final work = expected ?? await _repository.findWorkById(workId);
    if (work == null || work.id != workId) throw ScrapeWorkConflict(workId);
    await DetailArtworkEdits.commit(
      repository: _repository,
      expected: work,
      poster: poster,
      backdrop: backdrop,
      portrait: portrait,
      logo: logo,
    );
    _publishWorkChanged(workId, 'edited');
  }

  /// 解除作品基础元数据锁定并恢复已绑定条目的默认值。
  Future<Work?> resetMetadataLockToAuto(String workId) =>
      _resetToAuto(workId, const {WorkResetField.metadata});

  /// 仅替换选中的艺术图，不重绑整部作品。
  Future<Work?> resetArtworkLockToAuto({
    required String workId,
    Work? expected,
    bool resetPoster = false,
    bool resetBackdrop = false,
    bool resetPortraitBackdrop = false,
    bool resetLogo = false,
  }) => _resetToAuto(workId, {
    if (resetPoster) WorkResetField.poster,
    if (resetBackdrop) WorkResetField.backdrop,
    if (resetPortraitBackdrop) WorkResetField.portraitBackdrop,
    if (resetLogo) WorkResetField.logo,
  }, expectedArtwork: expected);

  /// 解除分集映射锁并按既有绑定恢复分集，不解除文件归属锁。
  Future<Work?> resetFileMappingsToAuto(String workId) =>
      _resetToAuto(workId, const {WorkResetField.mappings});

  Future<Work?> _resetToAuto(
    String workId,
    Set<WorkResetField> fields, {
    Work? expectedArtwork,
  }) async {
    final result = await _scrapePipeline.resetWorkFieldsToAuto(
      workId,
      fields,
      expectedArtwork: expectedArtwork,
    );
    if (result != null && fields.isNotEmpty) {
      _publishWorkChanged(
        workId,
        fields.contains(WorkResetField.mappings) || result.tmdbId == null
            ? 'edited'
            : 'scraped',
      );
    }
    return result;
  }

  /// 仅从媒体库数据库移除作品记录，可选写入忽略目录名单，绝不删除物理源文件。
  Future<WorkRemovalResult> deleteWorkFromLibrary(
    String workId, {
    bool addToIgnoreList = false,
    WorkRemovalTarget? expected,
  }) => WorkRemovalService.remove(
    expected: expected,
    repository: _repository,
    deleteWorkPhotos: _photosStorage.deleteWorkPhotos,
    eventBus: _domainEventBus,
    workId: workId,
    ignoreFolderOnRescan: addToIgnoreList,
    occurredAtMs: DateTime.now().millisecondsSinceEpoch,
  );

  /// 标记单个真实视频分集，保留已有版本与播放时长，不创建虚构媒体记录。
  Future<PlaybackRecord> markEpisodeWatched(
    String workId,
    String episodeId, {
    EpisodeWatchTarget? expected,
  }) async {
    final result = (await _repository.markEpisodesWatched(
      workId,
      episodeId: episodeId,
      expected: expected,
    )).single;
    if (result.changed) {
      _publishCompletion(result.record);
      _publishWorkChanged(workId, 'edited');
    }
    return result.record;
  }

  void _publishCompletion(PlaybackRecord record) {
    _domainEventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: WorkId.trusted(record.workId),
        episodeId: EpisodeId.trusted(record.episodeId),
        completed: true,
        occurredAtMs: record.playedAt.millisecondsSinceEpoch,
      ),
    );
  }

  /// 批量写入成功后再发布完播事件，避免失败的操作被自动同步。
  Future<void> markAllMainEpisodesWatched(String workId) async {
    final results = await _repository.markEpisodesWatched(workId);
    var changed = false;
    for (final entry in results) {
      if (!entry.changed) continue;
      _publishCompletion(entry.record);
      changed = true;
    }
    if (changed) _publishWorkChanged(workId, 'edited');
  }

  /// 清空作品下所有观看历史记录，恢复为未观看状态。
  Future<void> clearWorkPlaybackHistory(String workId) async {
    await _repository.clearPlaybackHistory(workId: workId);
    _publishWorkChanged(workId, 'edited');
  }

  /// 确认保留当前本地原名或既有元数据，解除待复核状态并加锁。
  Future<void> dismissWorkReview(String workId, {Work? expectedWork}) async {
    await ManualWorkBinding.acceptReview(
      _repository,
      workId,
      expected: expectedWork,
    );
    _publishWorkChanged(workId, 'edited');
  }

  /// 读取作品首个关联变体所在的相对目录路径。
  Future<String?> resolveWorkFolderPath(String workId) async {
    final variants = await _repository.getVariantsByWork(workId);
    if (variants.isEmpty) return null;
    final folder = deriveFolderPath(variants.first.relativePath);
    return folder.isEmpty ? variants.first.relativePath : folder;
  }

  /// 交互重绑作品到指定 `TMDB` 条目。
  Future<Work> rebindWorkToTmdb({
    Work? expectedWork,
    bool requireReviewCandidate = false,
    required String workId,
    required int tmdbId,
    required TmdbMediaType mediaType,
  }) async {
    final updated = await _scrapePipeline.rebindWorkToTmdb(
      workId,
      tmdbId,
      mediaType,
      expectedWork: expectedWork,
      requireReviewCandidate: requireReviewCandidate,
      resetManualLocks: !requireReviewCandidate,
      markManualLocked: true,
    );
    _publishWorkChanged(updated.id, 'scraped');
    return updated;
  }

  /// 绑定作品为纯 `Bangumi` 独立条目并加锁。
  Future<Work> bindWorkBangumiOnly({
    required String workId,
    required BangumiSubjectCandidate bangumiSubject,
  }) async {
    final updated = await DetailWorkMergeHelper.bindWorkBangumiOnly(
      repository: _repository,
      photosStorage: _photosStorage,
      bangumiService: _bangumiService,
      workId: workId,
      bangumiSubject: bangumiSubject,
    );
    _publishWorkChanged(updated.id, 'scraped');
    return updated;
  }

  /// 执行 `Bangumi` 与 `TMDB` 双源混合绑定。
  Future<Work> bindWorkHybrid({
    required String workId,
    required HybridMatchRequest request,
  }) async {
    final updated = await DetailWorkMergeHelper.bindWorkHybrid(
      repository: _repository,
      photosStorage: _photosStorage,
      tmdbService: _tmdbService,
      bangumiService: _bangumiService,
      workId: workId,
      request: request,
    );
    _publishWorkChanged(updated.id, 'scraped');
    return updated;
  }

  /// 将整部作品直接并入库内已有作品。
  Future<WorkMergeOutcome> mergeWorkIntoExisting({
    required String sourceWorkId,
    required String targetWorkId,
    EpisodeCategory? forceCategory,
  }) async {
    final outcome = await DetailWorkMergeHelper.mergeWorkIntoExisting(
      repository: _repository,
      photosStorage: _photosStorage,
      sourceWorkId: sourceWorkId,
      targetWorkId: targetWorkId,
      forceCategory: forceCategory,
    );
    _publishWorkChanged(outcome.targetWork.id, 'merged');
    _publishWorkChanged(sourceWorkId, 'deleted');
    return outcome;
  }

  /// 将勾选物理文件迁移至其他库内作品。
  Future<WorkMergeOutcome> moveVariantsToExistingWork({
    required String sourceWorkId,
    required List<String> variantIds,
    required String targetWorkId,
    required EpisodeCategory targetCategory,
  }) async {
    final outcome = await DetailWorkMergeHelper.moveVariantsToExistingWork(
      repository: _repository,
      photosStorage: _photosStorage,
      sourceWorkId: sourceWorkId,
      variantIds: variantIds,
      targetWorkId: targetWorkId,
      targetCategory: targetCategory,
    );
    _publishWorkChanged(outcome.targetWork.id, 'merged');
    _publishWorkChanged(
      sourceWorkId,
      outcome.sourceWorkDeleted ? 'deleted' : 'edited',
    );
    return outcome;
  }

  /// 从原作品拆出选中物理文件，归属提交后才执行独立绑定和历史迁移。
  Future<WorkSplitOutcome> splitVariantsToIndependentWork({
    required String sourceWorkId,
    required List<String> variantIds,
    HybridMatchRequest? hybridRequest,
    ({int tmdbId, TmdbMediaType mediaType})? tmdbTarget,
    BangumiSubjectCandidate? bangumiOnlySubject,
  }) async {
    if ([
          hybridRequest != null,
          tmdbTarget != null,
          bangumiOnlySubject != null,
        ].where((specified) => specified).length !=
        1) {
      throw ArgumentError('必须指定一种目标绑定方式');
    }
    final idSet = variantIds.toSet();
    if (idSet.isEmpty || idSet.length != variantIds.length) {
      throw ArgumentError('必须选择不重复的有效源文件');
    }
    final applied = _repository.applyWorkSplit(
      sourceWorkId: sourceWorkId,
      plan: (_, sourceEpisodes, sourceVariants) {
        final selected =
            sourceVariants.where((v) => idSet.contains(v.id)).toList()..sort(
              (a, b) => a.relativePath.toLowerCase().compareTo(
                b.relativePath.toLowerCase(),
              ),
            );
        if (selected.length != idSet.length) {
          throw StateError('所选文件归属已变化，请重新选择');
        }
        final newWorkId = ScrapeWorkPersister.deterministicId(
          'split::$sourceWorkId::${DateTime.now().microsecondsSinceEpoch}::${selected.first.relativePath}',
        );
        return ManualWorkTransfer.planIndependentSplit(
          target: Work(
            id: newWorkId,
            title:
                hybridRequest?.bangumiSubject.displayTitle ??
                bangumiOnlySubject?.displayTitle ??
                selected.first.fileName,
            tmdbId: tmdbTarget?.tmdbId ?? hybridRequest?.tmdbDetail.tmdbId,
            tmdbMediaType:
                tmdbTarget?.mediaType ?? hybridRequest?.tmdbDetail.mediaType,
            bangumiId:
                hybridRequest?.bangumiSubject.id ?? bangumiOnlySubject?.id,
            matchedSeason:
                hybridRequest?.tmdbDetail.mediaType == TmdbMediaType.tv
                ? hybridRequest?.tmdbSeasonNumber
                : null,
            isManualLocked: true,
            scrapeStatus: ScrapeStatus.needsReview,
          ),
          sourceEpisodes: sourceEpisodes,
          sourceVariants: sourceVariants,
          selected: selected,
        );
      },
    );

    final newWorkId = applied.target.id;
    var targetWork = applied.target;
    final failures = <WorkSplitFollowUp>{};
    Future<void> followUp(
      WorkSplitFollowUp step,
      Future<void> Function() action,
    ) async {
      try {
        await action();
      } catch (error) {
        failures.add(step);
        developer.log(
          '独立拆包归属已提交，后置步骤 ${step.name} 未完成：${error.runtimeType}',
          name: 'konata.detail_work_actions',
        );
      }
    }

    await followUp(WorkSplitFollowUp.binding, () async {
      if (hybridRequest != null) {
        targetWork = await DetailWorkMergeHelper.bindWorkHybrid(
          repository: _repository,
          photosStorage: _photosStorage,
          tmdbService: _tmdbService,
          bangumiService: _bangumiService,
          workId: newWorkId,
          request: hybridRequest,
        );
      } else if (tmdbTarget != null) {
        targetWork = await _scrapePipeline.rebindWorkToTmdb(
          newWorkId,
          tmdbTarget.tmdbId,
          tmdbTarget.mediaType,
          resetManualLocks: false,
        );
      } else {
        targetWork = await DetailWorkMergeHelper.bindWorkBangumiOnly(
          repository: _repository,
          photosStorage: _photosStorage,
          bangumiService: _bangumiService,
          workId: newWorkId,
          bangumiSubject: bangumiOnlySubject!,
        );
      }
    });

    // 绑定可改变分集，特别篇识别还可能产生多个归属作品；必须按实际版本重新取证。
    final actualVariants = <String, MediaVariant>{};
    final actualTargetIds = <String>{newWorkId};
    await followUp(WorkSplitFollowUp.targetResolution, () async {
      final primary = await _repository.getVariantsByWork(newWorkId);
      for (final variant in primary) {
        if (idSet.contains(variant.id)) actualVariants[variant.id] = variant;
      }
      if (actualVariants.length != idSet.length) {
        final unresolvedSources = {
          for (final variant in applied.variants)
            if (!actualVariants.containsKey(variant.id)) variant.sourceId,
        };
        for (final sourceId in unresolvedSources) {
          final variants = await _repository.getVariantsBySource(sourceId);
          for (final variant in variants) {
            if (idSet.contains(variant.id)) {
              actualVariants[variant.id] = variant;
            }
          }
        }
      }
      if (actualVariants.length != idSet.length ||
          actualVariants.values.any((v) => v.workId == sourceWorkId)) {
        throw StateError('绑定后的实际文件归属不完整');
      }
      actualTargetIds
        ..clear()
        ..addAll(actualVariants.values.map((v) => v.workId));
      final actualPrimaryId = actualTargetIds.contains(newWorkId)
          ? newWorkId
          : actualVariants[applied.variants.first.id]!.workId;
      final resolved = await _repository.findWorkById(actualPrimaryId);
      if (resolved == null) throw StateError('拆包目标作品无法读取');
      targetWork = resolved;
    });

    if (!failures.contains(WorkSplitFollowUp.targetResolution)) {
      await followUp(WorkSplitFollowUp.binding, () async {
        final unlocked = [
          for (final variant in actualVariants.values)
            if (!variant.workLocked) variant.copyWith(workLocked: true),
        ];
        if (unlocked.isNotEmpty) {
          await _repository.upsertMediaVariantsBatch(unlocked);
        }
      });
      await followUp(WorkSplitFollowUp.playbackHistory, () async {
        final episodes = await _repository.getEpisodesByWorkIds(
          actualTargetIds.toList(),
        );
        final byId = {for (final episode in episodes) episode.id: episode};
        final destinations = <String, Map<String, Episode?>>{};
        for (final variant in actualVariants.values) {
          destinations.putIfAbsent(variant.workId, () => {})[variant.id] =
              byId[variant.episodeId];
        }
        if (!_repository.migrateWorkPlaybackHistory(
          sourceWorkId: sourceWorkId,
          movedVariantEpisodesByTarget: destinations,
          sourceRetired: applied.retireSource,
        )) {
          failures.add(WorkSplitFollowUp.playbackHistory);
        }
      });
    } else {
      failures.add(WorkSplitFollowUp.playbackHistory);
    }
    if (applied.retireSource) {
      await followUp(
        WorkSplitFollowUp.scrapeCandidates,
        () => _repository.clearScrapeCandidates(sourceWorkId),
      );
    }
    await followUp(WorkSplitFollowUp.series, () async {
      await SeriesAutoLinker.reconcileAll(
        repository: _repository,
        bangumiService: _bangumiService,
        focusBangumiIds: {
          if (!failures.contains(WorkSplitFollowUp.binding) &&
              (targetWork.bangumiId ?? 0) > 0)
            targetWork.bangumiId!,
        },
        focusWorkIds: {sourceWorkId, ...actualTargetIds},
      );
      targetWork =
          (await _repository.findWorkById(targetWork.id)) ?? targetWork;
    });
    for (final targetId in actualTargetIds) {
      await followUp(WorkSplitFollowUp.notification, () async {
        _publishWorkChanged(targetId, 'edited');
      });
    }
    await followUp(WorkSplitFollowUp.notification, () async {
      _publishWorkChanged(
        sourceWorkId,
        applied.retireSource ? 'deleted' : 'edited',
      );
    });
    return WorkSplitOutcome(
      targetWork: targetWork,
      targetWorkIds: Set.unmodifiable(actualTargetIds),
      movedVariantCount: applied.variants.length,
      sourceWorkDeleted: applied.retireSource,
      followUpFailures: Set.unmodifiable(failures),
    );
  }

  /// 创建或更新系列编组、调整成员顺序/角色标签并人工锁定。
  Future<Set<String>> saveSeriesGroupConfig({
    String? seriesId,
    required String title,
    required List<SeriesMemberEdit> members,
    int? tmdbCollectionId,
    SeriesEditSnapshot? expected,
  }) async {
    final affected = await _repository.runInTransaction(
      () => DetailWorkSeriesActionsHelper.saveSeriesGroupConfig(
        repository: _repository,
        seriesId: seriesId,
        title: title,
        members: members,
        tmdbCollectionId: tmdbCollectionId,
        expected: expected,
      ),
    );
    for (final id in affected) {
      _publishWorkChanged(id, 'edited');
    }
    return affected;
  }

  /// 提取文件相对路径的父级目录。
  static String deriveFolderPath(String relativePath) {
    final norm = relativePath.replaceAll('\\', '/');
    final idx = norm.lastIndexOf('/');
    if (idx <= 0) return '';
    return norm.substring(0, idx);
  }
}
