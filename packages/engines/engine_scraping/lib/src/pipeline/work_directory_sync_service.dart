import 'dart:developer' as developer;

import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import '../matching/directory_grouper.dart';
import '../matching/episode_remapper.dart';
import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import '../network/tmdb_service.dart';
import '../parsing/bdrip_parser.dart';
import '../parsing/release_groups.dart';
import '../scraping/bangumi_models.dart';
import '../scraping/cloud_media_file_classifier.dart';
import '../scraping/scrape_rules.dart' as rules;
import 'ignored_source_paths.dart';
import 'library_repository.dart';
import 'retained_episode_mapping.dart';
import 'scrape_candidate_fetcher.dart';
import 'scrape_compute_worker.dart';
import 'scrape_source_scanner.dart';
import 'scrape_transfer.dart';
import 'scrape_work_persister.dart';
import 'video_edition_update.dart';
import 'work_artwork_storage.dart';

/// 单作品目录自动同步结果。
class SingleWorkSyncResult {
  /// 创建同步结果。
  const SingleWorkSyncResult({
    required this.changed,
    this.addedFileCount = 0,
    this.removedFileCount = 0,
    this.workRemoved = false,
    this.skippedDueToError = false,
    this.work,
  });

  /// 目录无任何变更（零写库、零外部元数据请求）。
  static const SingleWorkSyncResult unchanged = SingleWorkSyncResult(changed: false);

  /// 媒体源离线、限流或网络异常时安全跳过（绝不误删库内已有剧集）。
  static const SingleWorkSyncResult errorSkipped = SingleWorkSyncResult(changed: false, skippedDueToError: true);

  /// 本次同步是否产生了数据库增删改。
  final bool changed;

  /// 本次新增或发生变更的物理文件数量（含新增集数、特典或外挂字幕变更）。
  final int addedFileCount;

  /// 本次从媒体库清理掉的已删除物理文件数量。
  final int removedFileCount;

  /// 该作品全部物理文件均已移除且已从媒体库清理。
  final bool workRemoved;

  /// 本次是否因网络/权限/限流等访问异常安全跳过。
  final bool skippedDueToError;

  /// 同步后的作品实体（作品被清理时为 `null`）。
  final Work? work;
}

class _WorkRootScope {
  const _WorkRootScope({required this.rootDir, required this.sharedWithOtherWorks, required this.existingVariants});

  final String rootDir;
  final bool sharedWithOtherWorks;
  final List<MediaVariant> existingVariants;
}

/// 单作品目录增量同步与已匹配作品快通道服务。
///
/// 职责边界：
/// 1. 追番增量加集/换字幕时走零搜索快通道，仅按需拉取目标季单集标题与剧照，不重跑搜索与艺术图；
/// 2. 默认保留缺项，仅在明确允许清理后移除失效记录和孤儿剧集；
/// 3. 仅在确认媒体源可达且目标文件/目录真实缺失时才执行清理，断网、CD2 未启动或 429 限流时严格保护库记录。
class WorkDirectorySyncService {
  /// 创建单作品目录同步服务。
  WorkDirectorySyncService({
    required this._repository,
    required this._tmdbService,
    required this._candidateFetcher,
    required this._persister,
    required this._gatewayBuilder,
    this._scanner = const ScrapeDirectoryScanner(),
    this._computeWorker = const ScrapeComputeWorker(),
    this._photosStorage,
  });

  static final RegExp _trimSlashes = RegExp(r'^/+|/+$');
  static final RegExp _discOrBdSegment = RegExp(
    r'^(?:bdmv|stream|video_ts|disc[\s._-]*\d+|disk[\s._-]*\d+|vol(?:ume)?[\s._-]*\d+|subs?|subtitles?)$',
    caseSensitive: false,
  );
  static final RegExp _nonAlnumCjk = RegExp(r'[^a-z0-9\u4e00-\u9fff\u3040-\u30ff]+', caseSensitive: false);
  final LibraryRepository _repository;
  final TmdbService _tmdbService;
  final ScrapeCandidateFetcher _candidateFetcher;
  final ScrapeWorkPersister _persister;
  final Future<MediaSourceGateway> Function(MediaSource source) _gatewayBuilder;
  final DirectoryScanner _scanner;
  final ScrapeComputeWorker _computeWorker;
  final WorkArtworkStoragePort? _photosStorage;

  /// 已匹配作品增量加集/同步快通道（全量重扫与单作品自动同步共用）。
  ///
  /// 跳过全部 TMDB/Bangumi 候选搜索、打分、Fanart 与 ClearLogo，仅当新增了尚未缓存标题的剧集时
  /// 才按需请求目标季单集清单，实现追番加集亚秒级入库。
  Future<void> syncMatchedWorkEpisodesOnly({
    required Work work,
    required GroupedWorkFolder folder,
    Map<String, MediaVariant>? preloadedSourceVariantsById,
    ScanVariantIndex? scanIndex,
    Future<void> Function(Future<void> Function() action)? runPersist,
    Future<void> Function(Future<void> Function(ScrapeTransfer? batch) write)? commitFiles,
    bool Function()? isCancelled,
  }) async {
    final pendingStills = <String>[];
    if (isCancelled?.call() ?? false) return;
    await ReleaseGroups.prepare();

    final existingEpisodes = await _repository.getEpisodesByWork(work.id);
    Future<void> persist(Future<void> Function(ScrapeTransfer?) action) async {
      Future<void> write() async {
        if (commitFiles != null) {
          await commitFiles(action);
        } else {
          await _writeChanges(work, {for (final ep in existingEpisodes) ep.id: ep}, isCancelled, action);
        }
      }

      if (runPersist == null) {
        await write();
      } else {
        await runPersist(write);
      }
      if (pendingStills.isNotEmpty) {
        await _persister.deleteSupersededStills(work.id, pendingStills);
      }
    }

    final existingMainNumbers = <int>{};
    final season = work.matchedSeason ?? folder.seasonHint;
    for (final ep in existingEpisodes) {
      final first = ep.episodeNumber;
      if (ep.category != EpisodeCategory.main ||
          first == null ||
          (season != null && ep.seasonNumber != season) ||
          EpisodeTitleFormatter.isGenericEpisodePlaceholder(ep.title ?? '')) {
        continue;
      }
      existingMainNumbers.add(first);
      final last = ep.episodeNumberEnd;
      if (last == null || last <= first) continue;
      // 已有合并集覆盖中间集号。历史导入的超长区间仅核对本次目录出现的集号。
      if (last - first > folder.mainEpisodeNumbers.length) {
        existingMainNumbers.addAll(folder.mainEpisodeNumbers.where((n) => n > first && n <= last));
      } else {
        for (var delta = 1; delta <= last - first; delta++) {
          existingMainNumbers.add(first + delta);
        }
      }
    }

    final existingVariants = await _repository.getVariantsByWork(work.id);
    final retained = retainedEpisodeMapping(
      work: work,
      folder: folder,
      episodes: existingEpisodes,
      variants: existingVariants,
    );
    if (retained != null) existingMainNumbers.addAll(retained.titled);
    final existingVariantPaths = <(String, String)>{
      for (final v in existingVariants) (v.sourceId, _normalizePath(v.relativePath)),
    };
    final needTmdbFetch =
        work.tmdbId != null &&
        work.tmdbMediaType != null &&
        _needsRemoteEpisodeMetadata(
          work: work,
          folder: folder,
          existingTitledMainNumbers: existingMainNumbers,
          existingVariantPaths: existingVariantPaths,
        );

    TmdbWorkDetail? liteDetail;
    List<TmdbEpisodeDetail> tmdbEpisodes = const [];
    String? seasonName;
    EpisodeRemapPlan? remapPlan = retained?.plan;

    if (needTmdbFetch) {
      final seasons = <int>{
        ...rules.referencedSeasonsToFetch(folder, matchedSeason: work.matchedSeason),
        if (work.matchedSeason != null && work.matchedSeason! > 0) work.matchedSeason!,
      };
      if (work.tmdbMediaType == TmdbMediaType.tv) {
        try {
          liteDetail = await _tmdbService.getWorkDetail(
            work.tmdbId!,
            work.tmdbMediaType!,
            priority: RequestPriority.background,
            includeImages: false,
          );
        } catch (error) {
          developer.log('追番增量快通道预拉基础剧季结构失败，继续同步单集文件', name: 'konata.work_directory_sync', error: error);
        }
      }

      final preRemap = (liteDetail != null && liteDetail.mediaType == TmdbMediaType.tv && liteDetail.seasons.isNotEmpty)
          ? EpisodeRemapper.buildPlan(
              folder: folder,
              tmdbSeasons: liteDetail.seasons,
              matchedSeason: work.matchedSeason,
            )
          : null;
      if (preRemap != null) {
        seasons.addAll(preRemap.referencedSeasons);
      }

      if (seasons.isNotEmpty) {
        final bundle = await _candidateFetcher.fetchSeasonBundle(work.tmdbId!, work.tmdbMediaType!, seasons);
        tmdbEpisodes = bundle.episodes;
        if (work.matchedSeason != null) {
          seasonName = bundle.seasonDetails[work.matchedSeason!]?.name;
        }
      }

      final needBgmEpisodes =
          work.bangumiId != null &&
          EpisodeRemapper.shouldFetchBangumiEpisodes(
            matchedSeason: work.matchedSeason,
            tmdbEpisodes: tmdbEpisodes,
            preRemap: preRemap,
          );
      final expectedMainCount = folder.mainEpisodeNumbers.toSet().length;
      final bgmEpisodes = needBgmEpisodes
          ? (work.matchedSeason == 0
                ? await _candidateFetcher.fetchBangumiEpisodesForSeasonZero(
                    work.bangumiId!,
                    expectedMainCount: expectedMainCount > 0 ? expectedMainCount : 1,
                  )
                : await _candidateFetcher.fetchBangumiEpisodes(work.bangumiId!, type: null))
          : const <BangumiEpisodeEntry>[];

      remapPlan = (liteDetail != null && liteDetail.mediaType == TmdbMediaType.tv && liteDetail.seasons.isNotEmpty)
          ? EpisodeRemapper.buildPlan(
              folder: folder,
              tmdbSeasons: liteDetail.seasons,
              matchedSeason: work.matchedSeason,
              tmdbEpisodes: tmdbEpisodes,
              bangumiEpisodes: bgmEpisodes,
            )
          : null;
      remapPlan = reconcileSeasonMapping(remapPlan, retained?.plan, liteDetail?.seasons ?? const []);

      if (isCancelled?.call() ?? false) return;
      await persist((batch) async {
        await _persister.syncEpisodesAndVariants(
          work: work,
          folder: folder,
          tmdbEpisodes: tmdbEpisodes,
          bangumiEpisodes: bgmEpisodes,
          remapPlan: remapPlan,
          seasonName: seasonName,
          preloadedSourceVariantsById: preloadedSourceVariantsById,
          scanIndex: scanIndex,
          deferredStillCleanup: pendingStills,
          transfer: batch,
        );
      });
      return;
    }

    // 仅 Bangumi 绑定（无 TMDB）且新增了正片集数时，直接拉取 Bangumi 分集标题。
    final needBgmOnly =
        work.tmdbId == null &&
        work.bangumiId != null &&
        _needsRemoteEpisodeMetadata(work: work, folder: folder, existingTitledMainNumbers: existingMainNumbers);
    final bgmEpisodes = needBgmOnly
        ? await _candidateFetcher.fetchBangumiEpisodes(work.bangumiId!, type: null)
        : const <BangumiEpisodeEntry>[];

    if (isCancelled?.call() ?? false) return;
    await persist((batch) async {
      await _persister.syncEpisodesAndVariants(
        work: work,
        folder: folder,
        tmdbEpisodes: const [],
        bangumiEpisodes: bgmEpisodes,
        remapPlan: remapPlan,
        preloadedSourceVariantsById: preloadedSourceVariantsById,
        scanIndex: scanIndex,
        deferredStillCleanup: pendingStills,
        transfer: batch,
      );
    });
  }

  // 先在写队列内复核元数据请求前的状态。进度迁移和目录变更共用同一提交边界。
  Future<void> _writeChanges(
    Work work,
    Map<String, Episode> initialEpisodes,
    bool Function()? isCancelled,
    Future<void> Function(ScrapeTransfer?) action, {
    bool pruningOnly = false,
  }) async {
    void checkCancelled() {
      if (isCancelled?.call() ?? false) throw ScrapeWorkConflict(work.id);
    }

    Future<void> prepare(ScrapeTransfer? batch) async {
      checkCancelled();
      final latest = await _repository.findWorkById(work.id);
      if (latest == null || !work.hasSameScrapeState(latest)) {
        throw ScrapeWorkConflict(work.id);
      }
      final episodes = await _repository.getEpisodesByWork(work.id);
      if (episodes.length != initialEpisodes.length ||
          episodes.any((ep) => !ep.hasSameScrapeState(initialEpisodes[ep.id]))) {
        throw ScrapeWorkConflict(work.id);
      }
      await action(batch);
      checkCancelled();
    }

    if ((pruningOnly ? null : _repository) case final ScrapeTransferStore store) {
      await store.commitScrapeTransfer(work.id, prepare, checkCancelled);
    } else {
      await _repository.runInTransaction(() => prepare(null));
    }
  }

  /// 追加新集、特典或字幕。默认保留缺项及对应的分集记录。
  Future<SingleWorkSyncResult> syncSingleWork(
    String workId, {
    bool allowRemoval = false,
    bool Function()? isCancelled,
  }) async {
    final work = await _repository.findWorkById(workId);
    if (work == null) return SingleWorkSyncResult.unchanged;

    final catalogToken = _repository is ScanCatalogReader ? (_repository as ScanCatalogReader).scanCatalogToken : null;
    final workVariants = await _repository.getVariantsByWork(workId);
    if (workVariants.isEmpty) return SingleWorkSyncResult.unchanged;
    await ReleaseGroups.prepare();

    final variantsBySource = <String, List<MediaVariant>>{};
    for (final v in workVariants) {
      variantsBySource.putIfAbsent(v.sourceId, () => <MediaVariant>[]).add(v);
    }

    var totalAdded = 0;
    var totalRemoved = 0;
    var anyErrorSkipped = false;
    var anyChanged = false;

    for (final entry in variantsBySource.entries) {
      if (isCancelled?.call() ?? false) break;
      final sourceId = entry.key;
      final sourceWorkVariants = entry.value;
      final source = await _repository.findSourceById(sourceId);
      if (source == null) continue;
      final ignored = IgnoredSourcePaths(source, await _repository.getIgnoredFolders(sourceId));
      if (!ignored.isEmpty && sourceWorkVariants.every((v) => ignored.contains(v.relativePath))) {
        continue;
      }

      // 每个逻辑根下的文件在分隔符规范化前后都保留根目录名。多根合并预筛，不能只查首个目录。
      final rootsByLeaf = <String, String>{};
      for (final variant in sourceWorkVariants) {
        final leaf = _parentDirOf(_normalizePath(variant.relativePath));
        rootsByLeaf.putIfAbsent(leaf, () => _climbPastSubfolders(leaf));
      }
      final segments = {for (final root in rootsByLeaf.values) root.split('/').last};
      final pathFilter = segments.contains('') ? const <String>{} : segments;
      final otherWorkPaths = <String>{};
      final otherWorkDirs = <String>{};
      await _collectOccupiedPaths(
        await _repository.getOtherWorkPaths(sourceId, workId, containingAny: pathFilter),
        otherWorkPaths,
        directories: otherWorkDirs,
      );
      final scopes = _resolveWorkRootScopes(
        workVariants: sourceWorkVariants,
        rootsByLeaf: rootsByLeaf,
        otherWorkDirs: otherWorkDirs,
      );
      if (scopes.isEmpty) continue;

      final episodes = await _repository.getEpisodesByWork(workId);
      MediaSourceGateway? gateway;
      try {
        gateway = await _gatewayBuilder(source);
        final outcome = await _syncSourceScopes(
          catalogToken: catalogToken,
          allowRemoval: allowRemoval,
          initialEpisodes: {for (final ep in episodes) ep.id: ep},
          ignored: ignored,
          work: work,
          source: source,
          gateway: gateway,
          scopes: scopes,
          otherWorkPaths: otherWorkPaths,
          pathFilter: pathFilter,
          isCancelled: isCancelled,
        );
        totalAdded += outcome.added;
        totalRemoved += outcome.removed;
        if (outcome.changed) anyChanged = true;
        if (outcome.errorSkipped) anyErrorSkipped = true;
      } catch (error) {
        anyErrorSkipped = true;
        developer.log('单作品目录自动同步遇到访问异常，已安全跳过保护库记录（workId=$workId）', name: 'konata.work_directory_sync', error: error);
      } finally {
        if (gateway != null) {
          try {
            await gateway.close();
          } catch (closeError) {
            developer.log('关闭单作品同步网关异常忽略', name: 'konata.work_directory_sync', error: closeError);
          }
        }
      }
    }

    if (!anyChanged) {
      return anyErrorSkipped ? SingleWorkSyncResult.errorSkipped : SingleWorkSyncResult.unchanged;
    }

    // 若本作品全部物理文件均已被确认删除（且无访问异常），清理空作品及本地图片缓存目录。
    final remainingVariants = await _repository.getVariantsByWork(workId);
    if (remainingVariants.isEmpty && !anyErrorSkipped && await _repository.findWorkById(workId) == null) {
      try {
        await _photosStorage?.deleteWorkPhotos(workId);
      } catch (photoErr) {
        developer.log('清理已移除作品图片目录失败，忽略不影响主流程', name: 'konata.work_directory_sync', error: photoErr);
      }
      return SingleWorkSyncResult(
        changed: true,
        addedFileCount: totalAdded,
        removedFileCount: totalRemoved,
        workRemoved: true,
      );
    }

    final refreshedWork = await _repository.findWorkById(workId);
    return SingleWorkSyncResult(
      changed: true,
      addedFileCount: totalAdded,
      removedFileCount: totalRemoved,
      workRemoved: false,
      skippedDueToError: anyErrorSkipped,
      work: refreshedWork ?? work,
    );
  }

  // 源根目录和网关越界补查可能包含整个媒体源。分批规范化，避免数万条路径连续阻塞界面。
  static Future<void> _collectOccupiedPaths(
    List<String> paths,
    Set<String> occupied, {
    Set<String>? directories,
  }) async {
    final budget = Stopwatch()..start();
    for (var i = 0; i < paths.length; i++) {
      if (i % 256 == 0 && budget.elapsedMilliseconds >= 4) {
        await Future<void>.delayed(Duration.zero);
        budget.reset();
      }
      final normalized = _normalizePath(paths[i]);
      occupied.add(normalized);
      if (directories != null) {
        final dir = _parentDirOf(normalized);
        if (dir.isNotEmpty) directories.add(dir);
      }
    }
  }

  Future<({bool changed, int added, int removed, bool errorSkipped})> _syncSourceScopes({
    required Object? catalogToken,
    required bool allowRemoval,
    required Map<String, Episode> initialEpisodes,
    required Work work,
    required MediaSource source,
    required MediaSourceGateway gateway,
    required IgnoredSourcePaths ignored,
    required List<_WorkRootScope> scopes,
    required Set<String> otherWorkPaths,
    required Set<String> pathFilter,
    bool Function()? isCancelled,
  }) async {
    final removedVariants = <String, MediaVariant>{};
    var replacements = const <String, MediaVariant>{};
    final survivingAndNewFiles = <ScannedFileInput>[];
    var addedOrChangedCount = 0;
    var errorSkipped = false;

    for (final scope in scopes) {
      if (isCancelled?.call() ?? false) break;

      if (ignored.contains(scope.rootDir)) continue;
      final scanOutcome = await _scanSingleScopeSafely(
        ignored: ignored,
        gateway: gateway,
        sourceKind: source.kind,
        rootDir: scope.rootDir,
        existingVariants: scope.existingVariants,
        isCancelled: isCancelled,
      );
      if (scanOutcome.errorSkipped) {
        errorSkipped = true;
        continue;
      }

      final liveFiles = scanOutcome.files;
      // 网关返回根目录以外的文件时，先补齐占用路径，再按原有拆簇规则判定归属。
      if (pathFilter.isNotEmpty && liveFiles.any((f) => !pathFilter.any(f.relativePath.contains))) {
        final paths = await _repository.getOtherWorkPaths(source.id, work.id);
        await _collectOccupiedPaths(paths, otherWorkPaths);
        pathFilter = const {};
      }
      final liveByNormPath = <String, ScannedFileInput>{for (final f in liveFiles) _normalizePath(f.relativePath): f};
      final coveredCopies = MediaVariant.coveredCopyIds(
        MediaVariant.copyPairs(scope.existingVariants),
        (path) => liveByNormPath[_normalizePath(path)]?.fileSize,
      );
      final existingByNormPath = <String, MediaVariant>{
        for (final v in scope.existingVariants)
          // 原件仍在时，旧副本保留原绑定，不阻止其余剧集追更。
          if (!ignored.contains(v.relativePath) &&
              !coveredCopies.contains(v.id) &&
              !scanOutcome.copies.contains(_normalizePath(v.relativePath)))
            _normalizePath(v.relativePath): v,
      };

      final missing = existingByNormPath.keys.where((key) => !liveByNormPath.containsKey(key)).toSet();
      if (missing.isNotEmpty) {
        if (!scope.sharedWithOtherWorks &&
            scopes.length == 1 &&
            liveFiles.any((file) => !existingByNormPath.containsKey(_normalizePath(file.relativePath)))) {
          final plan = await VideoEditionUpdate.prepare(
            coveredCopies: coveredCopies,
            repository: _repository,
            gateway: gateway,
            originals: scope.existingVariants,
            files: scanOutcome.files,
            missing: missing.map((path) => existingByNormPath[path]!),
            cancelled: isCancelled,
          );
          if (plan.replacements.length == missing.length) {
            final newPaths = {for (final v in plan.replacements.values) _normalizePath(v.relativePath)};
            final otherChanges = liveByNormPath.entries.any((entry) {
              final old = existingByNormPath[entry.key];
              return old == null ? !newPaths.contains(entry.key) : _hasVariantChanged(old, entry.value);
            });
            if (!otherChanges) {
              if (!await plan.apply(_repository, source, isCancelled, catalogToken: catalogToken)) {
                return (changed: false, added: 0, removed: 0, errorSkipped: true);
              }
              return (changed: true, added: plan.replacements.length, removed: 0, errorSkipped: false);
            }
            // 同次新增剧集、特典或字幕时，换版和新增共同提交，任一失败都保留原绑定。
            replacements = plan.replacements;
            missing.clear();
          }
        }
        SourceListingLoss.check(existingByNormPath.length, missing.length, '文件');
        final videos = existingByNormPath.entries.where((entry) => entry.value.assetKind == AssetKind.video);
        SourceListingLoss.check(videos.length, videos.where((entry) => missing.contains(entry.key)).length, '视频');
      }
      // 目录清单只漏报一部分文件时，按父目录核对。整目录为空的情况已在上一步复查。
      if (source.kind != MediaSourceKind.local &&
          liveFiles.isNotEmpty &&
          missing.isNotEmpty &&
          !await confirmMissingFiles(gateway, source.kind, missing, isCancelled)) {
        errorSkipped = true;
        continue;
      }
      final survivingNormPaths = <String>{};
      for (final entry in existingByNormPath.entries) {
        if (missing.contains(entry.key)) {
          removedVariants[entry.value.id] = entry.value;
        } else {
          survivingNormPaths.add(entry.key);
        }
      }

      // 2) 识别新增或发生大小/字幕变更的文件。
      final candidateFiles = <ScannedFileInput>[];
      if (!scope.sharedWithOtherWorks) {
        for (final f in liveFiles) {
          final norm = _normalizePath(f.relativePath);
          if (otherWorkPaths.contains(norm)) continue;
          candidateFiles.add(f);
        }
      } else {
        // 共享混放目录：绝不窃取其他作品或兄弟拆簇的文件，优先按完整目录实时拆簇边界筛选本作品归属文件。
        final unownedFiles = [
          for (final f in liveFiles)
            if (!otherWorkPaths.contains(_normalizePath(f.relativePath))) f,
        ];
        final picked = await _pickOwnedFilesInSharedScope(
          work: work,
          sourceId: source.id,
          liveFiles: liveFiles,
          unownedFiles: unownedFiles,
          survivingNormPaths: survivingNormPaths,
          otherWorkPaths: otherWorkPaths,
        );
        candidateFiles.addAll(picked);
      }

      for (final f in candidateFiles) {
        final norm = _normalizePath(f.relativePath);
        final prev = existingByNormPath[norm];
        final missingEpisode =
            prev != null &&
            work.scrapeStatus == ScrapeStatus.matched &&
            prev.assetKind == AssetKind.video &&
            !prev.mappingLocked &&
            !prev.workLocked &&
            !prev.scopeLocked &&
            !initialEpisodes.containsKey(prev.episodeId);
        if (prev == null || missingEpisode || _hasVariantChanged(prev, f)) {
          addedOrChangedCount++;
        }
        survivingAndNewFiles.add(f);
      }
    }

    if (removedVariants.isEmpty && addedOrChangedCount == 0) {
      return (changed: false, added: 0, removed: 0, errorSkipped: errorSkipped);
    }

    const skipped = (changed: false, added: 0, removed: 0, errorSkipped: true);
    // 后台巡检无法区分临时漏报和真实删除，缺项时保留整个来源的原记录。
    if (!allowRemoval && removedVariants.isNotEmpty) return skipped;
    if (isCancelled?.call() ?? false) return skipped;
    final original = {
      for (final scope in scopes)
        for (final v in scope.existingVariants) v.id: v,
    };
    final targetPaths = {for (final file in survivingAndNewFiles) _normalizePath(file.relativePath)};
    final sourceVariantsById = <String, MediaVariant>{};
    var committed = false;
    // 网络请求与分组在事务外完成。写入前复核本作品归属，新增和失效清理必须同成同败。
    Future<void> commit([Future<void> Function(ScrapeTransfer?)? persist]) async {
      await _writeChanges(work, initialEpisodes, isCancelled, (batch) async {
        if (!source.hasSameConnection(await _repository.findSourceById(source.id))) {
          return;
        }
        final currentIgnored = IgnoredSourcePaths(source, await _repository.getIgnoredFolders(source.id));
        if (!currentIgnored.isEmpty &&
            (survivingAndNewFiles.any((file) => currentIgnored.contains(file.relativePath)) ||
                removedVariants.values.any((file) => currentIgnored.contains(file.relativePath)) ||
                (replacements.isNotEmpty && original.values.any((v) => currentIgnored.contains(v.relativePath))))) {
          return;
        }
        final current = (await _repository.getVariantsByWork(work.id)).where((v) => v.sourceId == source.id).toList();
        final currentById = {for (final v in current) v.id: v};
        if (original.length != currentById.length ||
            original.values.any((v) => !v.hasSameScanIdentity(currentById[v.id])) ||
            (isCancelled?.call() ?? false)) {
          return;
        }
        if (persist != null) {
          final owned = {for (final v in current) _normalizePath(v.relativePath)};
          final incoming = targetPaths.difference(owned);
          if (incoming.isNotEmpty) {
            final covered = incoming.every((path) => pathFilter.any(path.contains));
            final other = await _repository.getOtherWorkPaths(
              source.id,
              work.id,
              containingAny: covered ? pathFilter : const {},
            );
            if (other.any((path) => incoming.contains(_normalizePath(path)))) {
              return;
            }
            final newIds = [
              for (final file in survivingAndNewFiles)
                if (incoming.contains(_normalizePath(file.relativePath)))
                  ScrapeWorkPersister.deterministicId('${source.id}::${file.relativePath}'),
            ];
            final collisions = await _repository.getVariantsByIds(newIds);
            if (collisions.any((v) => !currentById.containsKey(v.id))) return;
          }
        }
        if (persist != null) {
          // 只索引已复核的本作文件，排除本轮待移除项。
          for (final variant in current) {
            if (!removedVariants.containsKey(variant.id)) {
              sourceVariantsById[variant.id] = replacements[variant.id] ?? variant;
            }
          }
          await persist(batch);
          if (replacements.isNotEmpty) {
            final planned = batch?.variants ?? await _repository.getVariantsByWork(work.id);
            final pending = replacements.keys.toSet();
            for (final v in planned) {
              final expected = replacements[v.id];
              if (expected == null) continue;
              if (!pending.remove(v.id) ||
                  expected.workId != v.workId ||
                  expected.episodeId != v.episodeId ||
                  !expected.hasSamePhysicalFile(v)) {
                throw ScrapeWorkConflict(work.id);
              }
            }
            if (pending.isNotEmpty) throw ScrapeWorkConflict(work.id);
          }
        }
        if (removedVariants.isNotEmpty && batch != null) {
          if (batch.variants.isEmpty) throw ScrapeWorkConflict(work.id);
          batch.removedVariants.addAll(removedVariants.values);
        } else if (removedVariants.isNotEmpty) {
          await _repository.pruneStaleSourceEntries(
            source: source,
            variantsBeforeScan: removedVariants.values.toList(growable: false),
            activeWorkIds: const {},
            activeVariantIds: const {},
          );
        }
        committed = true;
      }, pruningOnly: persist == null);
    }

    if (addedOrChangedCount > 0) {
      final folder = await _buildMergedFolderForWork(
        work: work,
        sourceId: source.id,
        files: survivingAndNewFiles,
        primaryRootDir: scopes.first.rootDir,
      );
      if (folder == null) return skipped;
      await syncMatchedWorkEpisodesOnly(
        work: work,
        folder: folder,
        preloadedSourceVariantsById: sourceVariantsById,
        commitFiles: commit,
        isCancelled: isCancelled,
      );
    } else {
      await commit();
    }
    if (!committed) return skipped;

    return (changed: true, added: addedOrChangedCount, removed: removedVariants.length, errorSkipped: errorSkipped);
  }

  /// 复核远端目录中缺失的记录，每个受影响的父目录仅列举一次，不展开未受影响的子树。
  Future<bool> confirmMissingFiles(
    MediaSourceGateway gateway,
    MediaSourceKind kind,
    Set<String> missing,
    bool Function()? isCancelled, {
    bool requireOtherVideo = true,
    Set<String>? verified,
  }) async {
    final grouped = <String, Set<String>>{};
    for (final path in missing) {
      if (path.isEmpty || path.split('/').contains('..')) return false;
      (grouped[_parentDirOf(path)] ??= {}).add(path);
    }
    var complete = true;
    for (final group in grouped.entries) {
      if (isCancelled?.call() ?? false) return false;
      final parent = group.key;
      final absent = group.value;
      try {
        final entries = await gateway.listDirectory(parent);
        if (requireOtherVideo &&
            kind != MediaSourceKind.local &&
            absent.any(KonataMediaExtensions.isVideoFile) &&
            !entries.any((entry) => !entry.isDirectory && KonataMediaExtensions.isVideoFile(entry.name))) {
          return false;
        }
        for (final entry in entries) {
          if (entry.isDirectory) continue;
          final byName = parent.isEmpty ? entry.name : '$parent/${entry.name}';
          final present = absent.remove(_normalizePath(entry.relativePath));
          if (absent.remove(_normalizePath(byName)) || present) complete = false;
        }
      } catch (error) {
        if (parent.isEmpty ||
            SourceAccessErrorClassifier.classify(error, kind).kind != SourceAccessProblemKind.path ||
            !await _confirmDirectoryRemovedOnReachableSource(gateway, parent, kind)) {
          // 不能证明缺失的目录不得进入可移除列表。
          return false;
        }
      }
      if (!complete && verified == null) return false;
      verified?.addAll(absent);
    }
    return complete && !(isCancelled?.call() ?? false);
  }

  /// 安全扫描单个作品子目录：遇到路径 404/不存在时二次校验父目录可达性，严防断网/盘符未挂载误删库记录。
  Future<({List<ScannedFileInput> files, Set<String> copies, bool errorSkipped})> _scanSingleScopeSafely({
    required IgnoredSourcePaths ignored,
    required MediaSourceGateway gateway,
    required MediaSourceKind sourceKind,
    required String rootDir,
    required List<MediaVariant> existingVariants,
    bool Function()? isCancelled,
  }) async {
    try {
      Future<DirectoryScanResult> scan() => _scanner.scan(
        gateway,
        shouldIgnore: ignored.isEmpty ? null : ignored.contains,
        scanRoots: rootDir.isEmpty ? const [] : [rootDir],
        directFilesOnly: rootDir.isEmpty,
        profileOverride: DirectoryScanProfile.forSourceKind(sourceKind),
        detectLocalCovers: false,
        isCancelled: isCancelled,
      );
      final res = await scan();
      if (res.cancelled || (isCancelled?.call() ?? false)) {
        return (files: const <ScannedFileInput>[], copies: const <String>{}, errorSkipped: true);
      }
      // 空清单没有明确的路径不存在证据，延后到下次刷新，保留现有文件关联。
      if (res.files.isEmpty && existingVariants.isNotEmpty && sourceKind != MediaSourceKind.local) {
        return (files: const <ScannedFileInput>[], copies: const <String>{}, errorSkipped: true);
      }
      return (
        files: ScrapeDirectoryScanner.retainRemoteSubtitles(res, sourceKind, existingVariants, ignored),
        copies: {for (final file in res.ignoredCopies) _normalizePath(file.relativePath)},
        errorSkipped: false,
      );
    } catch (error) {
      final kind = SourceAccessErrorClassifier.classify(error, sourceKind).kind;
      if (kind == SourceAccessProblemKind.path && rootDir.isNotEmpty) {
        final confirmedMissing = await _confirmDirectoryRemovedOnReachableSource(gateway, rootDir, sourceKind);
        if (confirmedMissing && !(isCancelled?.call() ?? false)) {
          return (files: const <ScannedFileInput>[], copies: const <String>{}, errorSkipped: false);
        }
      }
      developer.log('扫描单作品目录失败，保守跳过避免误删（dir=$rootDir）', name: 'konata.work_directory_sync', error: error);
      return (files: const <ScannedFileInput>[], copies: const <String>{}, errorSkipped: true);
    }
  }

  /// 二次校验目标目录是否确实已从可达媒体源中删除（要求父目录或源根目录本身可正常列出且不再包含该目录）。
  Future<bool> _confirmDirectoryRemovedOnReachableSource(
    MediaSourceGateway gateway,
    String missingDir,
    MediaSourceKind sourceKind,
  ) async {
    final norm = _normalizePath(missingDir);
    if (norm.isEmpty) return false;
    final parent = _parentDirOf(norm);
    final leaf = norm.split('/').last.toLowerCase();
    try {
      final siblings = await gateway.listDirectory(parent);
      final stillExists = siblings.any((e) => e.isDirectory && e.name.trim().toLowerCase() == leaf);
      return !stillExists;
    } catch (parentError) {
      // 若直接父目录也消失（例如连同系列父目录一起删了），再向上核验源根目录是否仍在线。
      if (parent.isEmpty ||
          SourceAccessErrorClassifier.classify(parentError, sourceKind).kind != SourceAccessProblemKind.path) {
        developer.log('上级目录不可达，拒绝判定目录删除（dir=$norm）', name: 'konata.work_directory_sync', error: parentError);
        return false;
      }
      try {
        final rootEntries = await gateway.listDirectory('');
        final topSegment = norm.split('/').first.toLowerCase();
        final topExists = rootEntries.any((e) => e.isDirectory && e.name.trim().toLowerCase() == topSegment);
        return !topExists;
      } catch (rootError) {
        developer.log('媒体源根目录不可达，中止删除判定（dir=$norm）', name: 'konata.work_directory_sync', error: rootError);
        return false;
      }
    }
  }

  /// 根据作品既有变体与同源其他作品目录，解析待扫描范围及其独占或共享属性。
  static List<_WorkRootScope> _resolveWorkRootScopes({
    required List<MediaVariant> workVariants,
    required Map<String, String> rootsByLeaf,
    required Set<String> otherWorkDirs,
  }) {
    final shared = <String, bool>{};
    bool hasOtherWorkUnder(String candidateRoot) => shared.putIfAbsent(candidateRoot, () {
      if (candidateRoot.isEmpty) return otherWorkDirs.isNotEmpty;
      final prefix = '$candidateRoot/';
      for (final otherDir in otherWorkDirs) {
        if (otherDir == candidateRoot || otherDir.startsWith(prefix)) {
          return true;
        }
      }
      return false;
    });

    // 先把每个变体向上归并到跳过季/特典/BDMV子目录后的候选作品根目录。
    final candidateByVariant = <String, List<MediaVariant>>{};
    for (final v in workVariants) {
      final norm = _normalizePath(v.relativePath);
      final leafDir = _parentDirOf(norm);
      final logicalRoot = rootsByLeaf[leafDir]!;
      // 若向上爬升后意外撞到了包含其他作品的公共父目录，则退回叶目录并标记共享。
      final chosenRoot = (logicalRoot != leafDir && hasOtherWorkUnder(logicalRoot)) ? leafDir : logicalRoot;
      candidateByVariant.putIfAbsent(chosenRoot, () => <MediaVariant>[]).add(v);
    }

    // 合并存在父子包含关系的候选根（仅当父目录不与其他作品冲突时）。
    final sortedRoots = candidateByVariant.keys.toList()..sort((a, b) => a.length.compareTo(b.length));
    final mergedBuckets = <String, List<MediaVariant>>{};
    for (final root in sortedRoots) {
      final variants = candidateByVariant[root]!;
      String? coveredParent;
      for (final existingRoot in mergedBuckets.keys) {
        if (existingRoot.isEmpty) continue;
        if ((root == existingRoot || root.startsWith('$existingRoot/')) && !hasOtherWorkUnder(existingRoot)) {
          coveredParent = existingRoot;
          break;
        }
      }
      if (coveredParent != null) {
        mergedBuckets[coveredParent]!.addAll(variants);
      } else {
        mergedBuckets[root] = [...variants];
      }
    }

    return [
      for (final e in mergedBuckets.entries)
        _WorkRootScope(
          rootDir: e.key,
          sharedWithOtherWorks: e.key.isEmpty || hasOtherWorkUnder(e.key),
          existingVariants: e.value,
        ),
    ];
  }

  /// 跳过 `Season 1` / `SPs` / `CDs` / `Scans` / `BDMV/STREAM` 等作品内部子目录，定位作品根文件夹。
  static String _climbPastSubfolders(String leafDir) {
    final norm = _normalizePath(leafDir);
    if (norm.isEmpty) return '';
    final segments = norm.split('/');
    var end = segments.length;
    while (end > 1) {
      final seg = segments[end - 1].trim();
      if (CloudMediaFileClassifier.isSupplementarySegment(seg) ||
          SourcePathRules.isSeasonOrVolumeSegment(seg) ||
          _discOrBdSegment.hasMatch(seg)) {
        end--;
      } else {
        break;
      }
    }
    return segments.sublist(0, end).join('/');
  }

  Future<List<ScannedFileInput>> _pickOwnedFilesInSharedScope({
    required Work work,
    required String sourceId,
    required List<ScannedFileInput> liveFiles,
    required List<ScannedFileInput> unownedFiles,
    required Set<String> survivingNormPaths,
    required Set<String> otherWorkPaths,
  }) async {
    if (unownedFiles.isEmpty) return const [];

    // 优先使用与全量扫描同源的确定性拆簇引擎划定共享目录内各子作品边界
    // （如 `TV + Movie 1 + Movie 2` 或 `剧场版前篇 + 后篇` 混放目录），
    // 严格只接纳落入当前作品所属子簇的新增文件，彻底杜绝兄弟子簇特典/CD/Scan 串吸。
    if (survivingNormPaths.isNotEmpty && liveFiles.length >= 2) {
      final grouped = await _computeWorker.groupFiles(sourceId: sourceId, files: liveFiles);
      if (grouped.length >= 2) {
        final allowedClusterPaths = <String>{};
        for (final cluster in grouped) {
          final clusterPaths = <String>{for (final v in cluster.variants) _normalizePath(v.relativePath)};
          var ownHits = 0;
          var otherHits = 0;
          for (final path in clusterPaths) {
            if (survivingNormPaths.contains(path)) ownHits++;
            if (otherWorkPaths.contains(path)) otherHits++;
          }
          if (ownHits > 0 && ownHits >= otherHits) {
            allowedClusterPaths.addAll(clusterPaths);
          }
        }
        if (allowedClusterPaths.isNotEmpty) {
          return [
            for (final f in unownedFiles)
              if (survivingNormPaths.contains(_normalizePath(f.relativePath)) ||
                  allowedClusterPaths.contains(_normalizePath(f.relativePath)))
                f,
          ];
        }
      }
    }

    // 非多作拆簇的扁平共享目录回落至片名词干归属核验，同时剔除明显指向兄弟篇章/年份的新文件。
    final workStems = <String>{
      _normalizeTitleKey(work.title),
      if (work.originalTitle != null) _normalizeTitleKey(work.originalTitle!),
      for (final path in survivingNormPaths)
        _normalizeTitleKey(BdripParser.parseFileName(p.posix.basename(path)).cleanTitle),
    }..removeWhere((s) => s.length < 2);

    bool matchesWorkStem(String fileName) {
      if (workStems.isEmpty) return false;
      final candidateStem = _normalizeTitleKey(BdripParser.parseFileName(fileName).cleanTitle);
      if (candidateStem.length < 2) return false;
      for (final stem in workStems) {
        if (candidateStem == stem ||
            (candidateStem.length >= 3 &&
                stem.length >= 3 &&
                (candidateStem.contains(stem) || stem.contains(candidateStem)))) {
          return true;
        }
      }
      return false;
    }

    return [
      for (final f in unownedFiles)
        if (survivingNormPaths.contains(_normalizePath(f.relativePath)) || matchesWorkStem(f.fileName)) f,
    ];
  }

  Future<GroupedWorkFolder?> _buildMergedFolderForWork({
    required Work work,
    required String sourceId,
    required List<ScannedFileInput> files,
    required String primaryRootDir,
  }) async {
    final grouped = await _computeWorker.groupFiles(sourceId: sourceId, files: files);
    if (grouped.isEmpty) return null;
    if (grouped.length == 1) return grouped.first;

    // 同一独占作品目录下多压制组子文件夹并存时，将全部变体合并归入本作品同步（不拆裂为多张卡）。
    final first = grouped.first;
    final allVariants = <MediaVariant>[];
    final slots = <String, EpisodeSlotAssignment>{};
    final seenPaths = <String>{};
    final allMainEps = <int>{};
    for (final g in grouped) {
      for (final v in g.variants) {
        final norm = _normalizePath(v.relativePath);
        if (seenPaths.add(norm)) {
          allVariants.add(v);
          final slot = g.slotAssignmentsByPath[v.relativePath];
          if (slot != null) slots[v.relativePath] = slot;
        }
      }
      allMainEps.addAll(g.mainEpisodeNumbers);
    }
    final sortedMainEps = allMainEps.toList()..sort();
    return GroupedWorkFolder(
      folderRelativePath: primaryRootDir.isNotEmpty ? primaryRootDir : first.folderRelativePath,
      folderName: primaryRootDir.isNotEmpty ? primaryRootDir.split('/').last : first.folderName,
      cleanTitle: work.title.trim().isNotEmpty ? work.title : first.cleanTitle,
      explicitTmdbId: work.tmdbId ?? first.explicitTmdbId,
      explicitMediaType: work.tmdbMediaType ?? first.explicitMediaType,
      year: work.year ?? first.year,
      seasonHint: work.matchedSeason ?? first.seasonHint,
      mainEpisodeNumbers: sortedMainEps,
      isMovieHint: work.tmdbMediaType == TmdbMediaType.movie,
      variants: allVariants,
      // 保留各目录单独判定的季、区间与特典，避免首个目录的影片形态覆盖其他目录。
      slotAssignmentsByPath: Map.unmodifiable(slots),
      physicalRootFolder: primaryRootDir.isNotEmpty ? primaryRootDir : first.physicalRootFolder,
      localPosterPath: first.localPosterPath,
    );
  }

  static bool _needsRemoteEpisodeMetadata({
    required Work work,
    required GroupedWorkFolder folder,
    required Set<int> existingTitledMainNumbers,
    Set<(String, String)> existingVariantPaths = const {},
  }) {
    if (work.tmdbMediaType == TmdbMediaType.movie) {
      return false;
    }
    // 若存在任何尚无正式标题的新增正片集号，才需要向 TMDB / Bangumi 请求单季分集列表。
    for (final epNum in folder.mainEpisodeNumbers) {
      if (!existingTitledMainNumbers.contains(epNum)) {
        return true;
      }
    }
    // 新增了未入库的特典/SP 视频文件时，同样需拉取 Season 0 单集清单以完成特别篇标题与剧照对齐。
    if (work.tmdbMediaType == TmdbMediaType.tv && existingVariantPaths.isNotEmpty) {
      for (final v in folder.variants) {
        if (v.assetKind != AssetKind.video) continue;
        if (!existingVariantPaths.contains((v.sourceId, _normalizePath(v.relativePath)))) {
          return true;
        }
      }
    }
    return false;
  }

  static bool _hasVariantChanged(MediaVariant prev, ScannedFileInput live) {
    if (prev.fileSize != live.fileSize || prev.assetKind != live.assetKind || prev.remoteFileId != live.remoteFileId) {
      return true;
    }
    if (prev.externalSubtitles.length != live.externalSubtitles.length) {
      return true;
    }
    if (prev.externalSubtitles.isEmpty) return false;
    final a = List<String>.of(prev.externalSubtitles)..sort();
    final b = List<String>.of(live.externalSubtitles)..sort();
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return true;
    }
    return false;
  }

  static String _normalizePath(String raw) {
    final trimmed = raw.trim();
    final path = trimmed.contains('\\') ? trimmed.replaceAll('\\', '/') : trimmed;
    return path.startsWith('/') || path.endsWith('/') ? path.replaceAll(_trimSlashes, '') : path;
  }

  static String _parentDirOf(String normalizedPath) {
    // 常规相对路径直接截取末段，保留重复分隔符等特殊路径的原有解析语义。
    final slash = normalizedPath.lastIndexOf('/');
    if (slash < 0) return '';
    if (slash > 0 && !normalizedPath.contains('//')) {
      final parent = normalizedPath.substring(0, slash);
      return parent == '.' ? '' : parent;
    }
    final parent = p.posix.dirname(normalizedPath);
    return (parent == '.' || parent == '/') ? '' : parent;
  }

  static String _normalizeTitleKey(String raw) => raw.trim().toLowerCase().replaceAll(_nonAlnumCjk, '');
}
