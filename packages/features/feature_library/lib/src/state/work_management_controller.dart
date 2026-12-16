import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../data/library_models.dart';

/// 作品管理与纠偏动作控制器（零 `Riverpod` 纯构造注入业务逻辑层）。
///
/// 职责边界：
/// - 软删除作品索引与清理本机 `photos/` 艺术图缓存（严格只读，绝不触碰或删除媒体源物理文件）；
/// - 作品跨源/同源手动合并、目标锁定与残余空壳软删除清理；
/// - 待复核作品重新匹配、人工跳过确认、TMDB 绑定、Bangumi 独立绑定与双源混合绑定；
/// - 任意库内写操作完成后通过 `DomainEventBus` 广播 `LibraryWorkChangedEvent`。
class WorkManagementController {
  /// 创建作品管理与纠偏控制器。
  WorkManagementController({
    required this.databases,
    required this.storageRoot,
    required this.scopedPrefs,
    required this.eventBus,
    required this.httpClient,
    required this.photosStorage,
    this.diagnosticLog,
    this.sourceDeviceId = '',
    this.pipelineOverride,
    this.tmdbServiceOverride,
    this.bangumiServiceOverride,
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       _repository = StorageScrapeRepository(databases, sourceDeviceId: sourceDeviceId, nowMs: nowMs);

  /// 三库合一存储句柄。
  final KonataDatabaseBundle databases;

  /// 应用便携存储根目录端口。
  final StorageRootPort storageRoot;

  /// 分作用域配置存储。
  final ScopedPrefsStore scopedPrefs;

  /// 跨模块领域事件总线。
  final DomainEventBus eventBus;

  /// 受控 HTTP 客户端端口。
  final KonataHttpClientPort httpClient;

  /// 本机艺术图管理存储（仅清理缓存，不涉及源文件）。
  final PhotosStorage photosStorage;

  /// 可选诊断日志端口。
  final DiagnosticLogPort? diagnosticLog;

  /// 当前设备标识。
  final String sourceDeviceId;

  /// 可选测试替换用刮削管线。
  final ScrapePipeline? pipelineOverride;

  /// 可选测试替换用 TMDB 客户端。
  final TmdbService? tmdbServiceOverride;

  /// 可选测试替换用 Bangumi 客户端。
  final BangumiService? bangumiServiceOverride;

  final int Function() _nowMs;
  final StorageScrapeRepository _repository;

  /// 软删除作品记录及本机 `photos/` 艺术图缓存（严禁删除媒体源物理视频或文件）。
  ///
  /// 若 [ignoreFolderOnRescan] 为 `true`，同步将其所有版本所在目录加入媒体源忽略目录清单，
  /// 防止后续增量扫描再次将已删除目录自动刮入库。
  Future<WorkRemovalResult> deleteWork(
    String workId, {
    bool ignoreFolderOnRescan = false,
    WorkRemovalTarget? expected,
  }) => WorkRemovalService.remove(
    expected: expected,
    repository: _repository,
    deleteWorkPhotos: photosStorage.deleteWorkPhotos,
    eventBus: eventBus,
    workId: workId,
    ignoreFolderOnRescan: ignoreFolderOnRescan,
    occurredAtMs: _nowMs(),
  );

  /// 将源作品 [sourceWorkId] 下全部物理文件与分集合并至 [targetWorkId] 并写入归属锁。
  ///
  /// 合并完成后若源作品无剩余文件则以软删除墓碑移出媒体库，绝不删除任何物理文件。
  Future<WorkMergeOutcome> mergeWorkIntoTarget({
    required String sourceWorkId,
    required String targetWorkId,
    MergeVideoCategoryMode categoryMode = MergeVideoCategoryMode.preserve,
    List<String>? onlyVariantIds,
  }) async {
    if (sourceWorkId == targetWorkId) {
      throw ArgumentError('源作品与目标作品不能相同');
    }
    final chosenIds = onlyVariantIds?.toList(growable: false);
    await ReleaseGroups.prepare();
    late final List<Episode> existingEpisodes;
    final applied = _repository.applyWorkMerge(
      sourceWorkId: sourceWorkId,
      targetWorkId: targetWorkId,
      plan: (snapshot) {
        final sourceWork = snapshot.source;
        final targetWork = snapshot.target;
        existingEpisodes = snapshot.targetEpisodes;
        final category = switch (categoryMode) {
          MergeVideoCategoryMode.preserve => null,
          MergeVideoCategoryMode.asMain => EpisodeCategory.main,
          MergeVideoCategoryMode.asExtra => EpisodeCategory.extra,
        };
        // 只迁移部分文件或两侧已有不同条目标识时，原作资料不能作为目标作品的缺省值。
        final inherit =
            (chosenIds == null || chosenIds.length == snapshot.sourceVariants.length) &&
            (targetWork.bangumiId == null ||
                sourceWork.bangumiId == null ||
                targetWork.bangumiId == sourceWork.bangumiId) &&
            (targetWork.tmdbId == null ||
                sourceWork.tmdbId == null ||
                (targetWork.tmdbId == sourceWork.tmdbId &&
                    targetWork.tmdbMediaType == sourceWork.tmdbMediaType &&
                    targetWork.matchedSeason == sourceWork.matchedSeason));
        String? fill(String? value, String? fallback, bool locked) =>
            inherit && !locked && (value?.trim().isEmpty ?? true) ? fallback : value;
        final useBangumi =
            inherit &&
            !targetWork.metadataLocked &&
            (targetWork.bangumiId == null || targetWork.bangumiId == sourceWork.bangumiId);
        final adoptBangumi = useBangumi && targetWork.bangumiId == null && sourceWork.bangumiId != null;
        final target = targetWork.copyWith(
          originalTitle: fill(targetWork.originalTitle, sourceWork.originalTitle, targetWork.metadataLocked),
          overview: fill(targetWork.overview, sourceWork.overview, targetWork.metadataLocked),
          posterPath: fill(targetWork.posterPath, sourceWork.posterPath, targetWork.posterLocked),
          backdropPath: fill(targetWork.backdropPath, sourceWork.backdropPath, targetWork.backdropLocked),
          bangumiId: adoptBangumi ? sourceWork.bangumiId : null,
          bangumiScore: adoptBangumi
              ? sourceWork.bangumiScore
              : targetWork.bangumiScore ?? (useBangumi ? sourceWork.bangumiScore : null),
          clearBangumiScore: adoptBangumi && sourceWork.bangumiScore == null,
          isManualLocked: true,
          scrapeStatus: ScrapeStatus.matched,
          clearReviewReason: true,
        );
        return ManualWorkTransfer.planMerge(
          snapshot: snapshot,
          selectedIds: chosenIds,
          updatedTarget: target,
          forceCategory: category,
        );
      },
    );
    final enrichedTarget = applied.target;
    final movedVariants = applied.variants.length;
    final movedEpisodes = applied.episodes.length;
    final moveAllSource = applied.retireSource;
    final failures = await WorkTransferCompletion.finish(
      repository: _repository,
      sourceWorkId: sourceWorkId,
      applied: applied,
      existingEpisodes: existingEpisodes,
      mergePhotos: photosStorage.mergeWorkPhotos,
      diagnosticLog: diagnosticLog,
    );

    var seriesReconciliationFailed = false;
    try {
      await SeriesAutoLinker.reconcileAll(
        repository: _repository,
        focusBangumiIds: {if ((enrichedTarget.bangumiId ?? 0) > 0) enrichedTarget.bangumiId!},
        focusWorkIds: {targetWorkId},
      );
    } catch (error, stack) {
      // 文件归属和墓碑已提交，后置编组失败不能被误报为整个合并失败。
      seriesReconciliationFailed = true;
      diagnosticLog?.logError(
        subsystem: DiagnosticSubsystem.ui,
        code: 'work_merge_series_reconcile_failed',
        message: '作品已合并，系列编组更新失败',
        severity: DiagnosticSeverity.warn,
        error: error,
        stackTrace: stack,
      );
    }

    _publishWorkChanged(targetWorkId, 'merged_target');
    _publishWorkChanged(sourceWorkId, moveAllSource ? 'merged_source_deleted' : 'merged_source_split');

    final latestTarget = (await _repository.findWorkById(targetWorkId)) ?? enrichedTarget;
    return WorkMergeOutcome(
      targetWork: latestTarget,
      movedVariantCount: movedVariants,
      movedEpisodeCount: movedEpisodes,
      sourceDeleted: moveAllSource,
      seriesReconciliationFailed: seriesReconciliationFailed,
      followUpFailures: failures,
    );
  }

  /// 将指定的部分视频文件从原作品拆分出来，创建待绑定独立作品并返回新作品主键。
  Future<String> splitVariantsToIndependentWork({
    required String sourceWorkId,
    required List<String> variantIds,
    String? initialTitle,
  }) async {
    final applied = _repository.applyWorkSplit(
      sourceWorkId: sourceWorkId,
      plan: (sourceWork, sourceEpisodes, allVariants) {
        final selectedVariants = ManualWorkTransfer.selectVariants(allVariants, variantIds);
        final now = _nowMs();
        final derivedDir = MediaDisplayFormatter.extractParentDirectory(selectedVariants.first.relativePath);
        final folderTail = derivedDir.contains('/') ? derivedDir.split('/').last : derivedDir;
        final cleanTitle = (initialTitle != null && initialTitle.trim().isNotEmpty)
            ? initialTitle.trim()
            : (folderTail.isNotEmpty ? folderTail : sourceWork.title);
        final newWorkId = ScrapeWorkPersister.deterministicId('$sourceWorkId::split::$now::${variantIds.join(",")}');
        final splitWork = Work(
          id: newWorkId,
          title: cleanTitle,
          year: sourceWork.year,
          scrapeStatus: ScrapeStatus.needsReview,
        );
        return ManualWorkTransfer.planIndependentSplit(
          target: splitWork,
          sourceEpisodes: sourceEpisodes,
          sourceVariants: allVariants,
          selected: selectedVariants,
        );
      },
    );
    final newWorkId = applied.target.id;
    await WorkTransferCompletion.finish(
      repository: _repository,
      sourceWorkId: sourceWorkId,
      applied: applied,
      diagnosticLog: diagnosticLog,
    );

    _publishWorkChanged(sourceWorkId, 'split_source');
    _publishWorkChanged(newWorkId, 'split_created');
    return newWorkId;
  }

  /// 将待复核条目人工确认放行（转为已匹配并锁定人工标记）。
  Future<Work> dismissWorkReview(String workId, {Work? expectedWork}) async {
    final updated = await ManualWorkBinding.acceptReview(_repository, workId, expected: expectedWork);
    _publishWorkChanged(workId, 'review_dismissed');
    return updated;
  }

  /// 为指定作品执行纯 TMDB 重新绑定并可选写入人工锁定。
  Future<Work> bindWorkToTmdb({
    Work? expectedWork,
    bool requireReviewCandidate = false,
    required String workId,
    required int tmdbId,
    required TmdbMediaType mediaType,
    bool markManualLocked = true,
    bool resetManualLocks = false,
  }) async {
    final pipeline = await _createPipeline();
    final rebound = await pipeline.rebindWorkToTmdb(
      workId,
      tmdbId,
      mediaType,
      expectedWork: expectedWork,
      requireReviewCandidate: requireReviewCandidate,
      markManualLocked: markManualLocked,
      resetManualLocks: resetManualLocks,
    );
    _publishWorkChanged(workId, 'manual_tmdb_bound');
    return rebound;
  }

  /// 对待复核作品发起交互式重新自动匹配。
  Future<RematchWorkResult> rematchReviewWork(String workId, {Work? expectedWork}) async {
    final pipeline = await _createPipeline();
    final result = await pipeline.rematchReviewWork(workId, expectedWork: expectedWork);
    _publishWorkChanged(workId, 'rematched');
    return result;
  }

  /// 执行 Bangumi 独立条目 × TMDB 母系列双源混合绑定并写入永久人工锁。
  Future<Work> bindWorkHybrid({required String workId, required HybridMatchRequest request}) =>
      _bindBangumi(workId, request);

  /// 将作品绑定到纯 Bangumi 条目，并在没有锁定背景图时尝试补齐。
  Future<Work> bindWorkBangumiOnly({required String workId, required BangumiSubjectCandidate bangumiSubject}) =>
      _bindBangumi(workId, BangumiMatchRequest(bangumiSubject: bangumiSubject));

  Future<Work> _bindBangumi(String workId, BangumiMatchRequest request) async {
    final binding = await ManualWorkBinding.begin(_repository, workId);
    final tmdb = tmdbServiceOverride ?? TmdbService(httpClient: httpClient);
    final updated = await binding.bindBangumi(
      request,
      bangumi: bangumiServiceOverride ?? BangumiService(httpClient: httpClient),
      tmdb: tmdb,
      lockSelectedPoster: true,
      tolerateSeriesFailure: true,
      lookupBackdrop: (subject) => _lookupHighConfidenceTmdbBackdrop(
        tmdb: tmdb,
        subject: subject,
        preferTv: binding.original.tmdbMediaType != TmdbMediaType.movie,
      ),
    );
    final stored = await _repository.findWorkById(workId) ?? updated;
    _publishWorkChanged(workId, request is HybridMatchRequest ? 'hybrid_bound' : 'bangumi_only_bound');
    return stored;
  }

  Future<String?> _lookupHighConfidenceTmdbBackdrop({
    required TmdbService tmdb,
    required BangumiSubjectCandidate subject,
    required bool preferTv,
  }) async {
    try {
      final names = <String>[
        if (subject.nameCn.trim().isNotEmpty) subject.nameCn.trim(),
        if (subject.name.trim().isNotEmpty) subject.name.trim(),
      ];
      final queries = <String>[];
      final seen = <String>{};
      for (final raw in names) {
        for (final q in SearchQuerySanitizer.buildBangumiFallbackQueries(raw)) {
          if (seen.add(q.toLowerCase())) queries.add(q);
        }
      }
      if (queries.isEmpty) return null;

      final normBgm = <String>{
        for (final n in names)
          if (DirectoryAnalyzer.normalize(n).isNotEmpty) DirectoryAnalyzer.normalize(n),
      };
      for (final q in queries.take(3)) {
        final hits = await tmdb.searchAnime(
          q,
          year: subject.year,
          mediaTypeFilter: preferTv ? TmdbMediaType.tv : null,
          priority: RequestPriority.background,
        );
        for (final hit in hits) {
          final bd = hit.backdropPath?.trim();
          if (bd == null || bd.isEmpty) continue;
          if (hit.genreIds.isNotEmpty && !hit.genreIds.contains(16)) continue;
          if (subject.year != null && hit.year != null && (subject.year! - hit.year!).abs() > 1) {
            continue;
          }
          final hitNorms = <String>[
            DirectoryAnalyzer.normalize(hit.title),
            if (hit.originalTitle != null) DirectoryAnalyzer.normalize(hit.originalTitle!),
          ].where((e) => e.isNotEmpty);
          var bestSim = 0.0;
          for (final bn in normBgm) {
            for (final hn in hitNorms) {
              final sim = WorkMatcher.similarity(bn, hn);
              if (sim > bestSim) bestSim = sim;
            }
          }
          if (bestSim >= 0.72) return bd;
        }
      }
    } catch (_) {}
    return null;
  }

  /// 批量读取折叠卡片的候选数量，未返回的作品当前没有候选。
  Future<Map<String, int>> loadReviewCandidateCounts(List<String> ids) => _repository.getReviewCandidateCounts(ids);

  /// 查询指定待复核作品已落盘的推荐候选摘要列表。
  Future<List<ScrapeCandidateSummary>> getScrapeCandidates(String workId) async {
    try {
      return await _repository.getScrapeCandidates(workId);
    } catch (error, stack) {
      diagnosticLog?.logError(
        subsystem: DiagnosticSubsystem.ui,
        code: 'review_candidates_load_failed',
        message: '复核候选读取失败',
        error: error,
        stackTrace: stack,
      );
      rethrow;
    }
  }

  /// 查询当前一批待复核作品的版本路径，未收录物理文件的作品不返回条目。
  Future<Map<String, List<ReviewVariantPath>>> loadReviewPaths(List<String> ids) =>
      _repository.readCommitted(() => _repository.getReviewPathsByWorkIds(ids));

  /// 根据媒体源 ID 查找媒体源显示信息，供源文件与待复核弹窗展示来源标签。
  Future<Map<String, MediaSource>> loadSourcesById() async {
    final sources = await _repository.getMediaSources();
    return <String, MediaSource>{for (final s in sources) s.id: s};
  }

  /// 交互式检索 TMDB 作品候选（供手动匹配弹窗搜索使用）。
  Future<List<TmdbSearchResult>> searchTmdb(String query, {int? year, TmdbMediaType? mediaType}) {
    final tmdb = tmdbServiceOverride ?? TmdbService(httpClient: httpClient);
    return tmdb.searchAnime(query, year: year, mediaTypeFilter: mediaType, priority: RequestPriority.interactive);
  }

  /// 获取 TMDB 作品完整季集详情。
  Future<TmdbWorkDetail?> fetchTmdbDetail(int tmdbId, TmdbMediaType mediaType) {
    final tmdb = tmdbServiceOverride ?? TmdbService(httpClient: httpClient);
    return tmdb.getWorkDetail(tmdbId, mediaType, priority: RequestPriority.interactive);
  }

  /// 获取 TMDB 指定季的分集列表与单季详情（供混合匹配选季拉取）。
  Future<TmdbSeasonDetail?> fetchTmdbSeasonDetail(int tmdbId, int seasonNumber) {
    final tmdb = tmdbServiceOverride ?? TmdbService(httpClient: httpClient);
    return tmdb.getSeasonDetail(tmdbId, seasonNumber, priority: RequestPriority.interactive);
  }

  /// 交互式检索 Bangumi 动画条目候选。
  Future<List<BangumiSubjectCandidate>> searchBangumi(String query) {
    final bgm = bangumiServiceOverride ?? BangumiService(httpClient: httpClient);
    return bgm.searchSubjects(query, priority: RequestPriority.interactive);
  }

  Future<ScrapePipeline> _createPipeline() async {
    if (pipelineOverride != null) return pipelineOverride!;
    BangumiTmdbIndex? index;
    try {
      final updater = BangumiTmdbMapUpdater(storageRoot: storageRoot, prefsStore: scopedPrefs);
      index = (await updater.loadActiveSnapshot()).index;
    } catch (_) {
      index = null;
    }
    final tmdb = tmdbServiceOverride ?? TmdbService(httpClient: httpClient);
    final bgm = bangumiServiceOverride ?? BangumiService(httpClient: httpClient);
    final fanart = FanartService(httpClient: httpClient);
    final clearLogo = ClearLogoResolver(
      tmdbService: tmdb,
      fanartService: fanart,
      networkConfig: httpClient.config,
      mappingIndex: index,
    );
    return ScrapePipeline(
      repository: _repository,
      tmdbService: tmdb,
      bangumiService: bgm,
      fanartService: fanart,
      clearLogoResolver: clearLogo,
      gatewayBuilder: (_) => throw StateError('手工绑定与复核流程不打开远程文件读取流'),
      photosStorage: StorageRootWorkArtworkStorage(storageRoot: storageRoot),
      mappingIndex: index,
      diagnosticLog: diagnosticLog,
      eventBus: eventBus,
    );
  }

  void _publishWorkChanged(String workId, String reason) {
    eventBus.publish(LibraryWorkChangedEvent(workId: WorkId.trusted(workId), reason: reason, occurredAtMs: _nowMs()));
  }
}
