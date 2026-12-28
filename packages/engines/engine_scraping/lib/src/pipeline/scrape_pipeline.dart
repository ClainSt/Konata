import 'dart:async';
import 'dart:developer' as developer;

import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import '../matching/directory_grouper.dart';
import '../matching/episode_remapper.dart';
import '../matching/work_matcher.dart';
import '../models/artwork_ref_codec.dart';
import '../models/episode.dart';
import '../models/fanart_models.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import '../network/bangumi_service.dart';
import '../network/fanart_service.dart';
import '../network/tmdb_service.dart';
import '../parsing/release_groups.dart';
import '../scraping/bangumi_models.dart';
import '../scraping/bangumi_tmdb_index.dart';
import '../scraping/directory_analyzer.dart';
import '../scraping/match_difficulty_classifier.dart';
import '../scraping/scrape_rules.dart' as rules;
import '../scraping/work_wall_eligibility.dart';
import 'clear_logo_resolver.dart';
import 'ignored_source_paths.dart';
import 'library_repository.dart';
import 'manual_work_binding.dart';
import 'release_group_work_merger.dart';
import 'retained_episode_mapping.dart';
import 'scoped_ghost_work_pruner.dart';
import 'scrape_artwork_enricher.dart';
import 'scrape_candidate_fetcher.dart';
import 'scrape_compute_worker.dart';
import 'scrape_match_resolver.dart';
import 'scrape_performance.dart';
import 'scrape_progress.dart';
import 'scrape_progress_tracker.dart';
import 'scrape_source_scanner.dart';
import 'scrape_transfer.dart';
import 'scrape_work_persister.dart';
import 'season_zero_rescan.dart';
import 'season_zero_work_splitter.dart';
import 'series_auto_linker.dart';
import 'video_edition_update.dart';
import 'work_artwork_storage.dart';
import 'work_auto_reset.dart';
import 'work_directory_sync_service.dart';

/// 进度状态回调。
typedef ScrapeProgressListener = void Function(ScrapeProgress progress);

/// 单部作品完成落库后的实时通知回调（供媒体库即刻展示已匹配成果）。
typedef ScrapeWorkPersistedListener = void Function(String workId, ScrapeStatus status, String displayTitle);

/// 媒体源网关构建函数。
typedef GatewayBuilder = Future<MediaSourceGateway> Function(MediaSource source);

/// 单条待复核作品手动触发「重新匹配」的结果状态。
enum RematchWorkOutcome {
  /// 已自动匹配并升级为已匹配状态。
  matched,

  /// 匹配成功后检测到同源同身份作品并自动归并。
  autoMerged,

  /// 网络正常但置信度或候选仍需人工核对（已更新候选列表与复核原因）。
  needsReview,

  /// 网络正常但未检索到匹配词条。
  unmatched,

  /// 仍受网络、证书或接口异常影响导致匹配失败。
  networkError,
}

/// 单条待复核作品手动「重新匹配」的强类型执行结果。
class RematchWorkResult {
  /// 创建重新匹配结果。
  const RematchWorkResult({required this.outcome, this.work, this.candidateCount = 0, this.errorMessage});

  /// 执行结果分类。
  final RematchWorkOutcome outcome;

  /// 更新或归并后的作品快照。
  final Work? work;

  /// 本次写回的可展开候选数量。
  final int candidateCount;

  /// 失败或异常时的面向用户中文说明。
  final String? errorMessage;
}

/// 自定义只读目录扫描执行回调（用于集成外部协议扫描器）。
typedef ScrapeSourceScanRunner =
    Future<DirectoryScanResult> Function(
      MediaSource source,
      MediaSourceGateway gateway, {
      required List<String> scanRoots,
      required bool detectLocalCovers,
      required String snapshotKey,
      DirectoryScanSnapshot? previousSnapshot,
      DirectoryScanCheckpointCallback? onCheckpoint,
      bool Function()? isCancelled,
      DirectoryFolderVisitedCallback? onFolderVisited,
      DirectoryScanProgressCallback? onProgress,
    });

/// 向后兼容别名（等价于 [ScrapePipeline]）。
typedef ScrapeOrchestrator = ScrapePipeline;

/// Konata 有序四段漏斗后台刮削流水线（纯 Dart 核心编排引擎）。
class ScrapePipeline {
  final _missing = <String, MediaVariant>{};

  /// 最近一轮扫描中暂不可用的索引，原始文件与记录在人工确认前保持不动。
  List<MediaVariant> get missingFiles => List.unmodifiable(_missing.values);

  /// 只接受本轮候选，提交前重新枚举，避免把已经恢复或被重新归属的文件移除。
  Future<bool> removeConfirmedMissing(MediaSource source, MediaVariant file) async {
    if (!identical(_missing[file.id], file) ||
        source.id != file.sourceId ||
        !source.hasSameConnection(await _repository.findSourceById(source.id))) {
      return false;
    }
    final gateway = await _gatewayBuilder(source);
    try {
      final path = file.relativePath.replaceAll('\\', '/');
      if (!await _workDirectorySync.confirmMissingFiles(gateway, source.kind, {path}, null, requireOtherVideo: false) ||
          !identical(_missing[file.id], file)) {
        return false;
      }
      if (source.kind == MediaSourceKind.webdav) {
        if (gateway is! ByteRangeReadableGateway) return false;
        final issue = await SourceHealthBaseline.probeUnlistedFile(gateway as ByteRangeReadableGateway, path);
        if (issue != SourceVideoIssue.pathUnavailable || !identical(_missing[file.id], file)) return false;
      }
      await _repository.pruneStaleSourceEntries(
        source: source,
        variantsBeforeScan: [file],
        activeWorkIds: const {},
        activeVariantIds: const {},
      );
      if (await _repository.findVariantById(file.id) != null) return false;
      _missing.remove(file.id);
      return true;
    } finally {
      await gateway.close();
    }
  }

  /// 创建有序刮削流水线实例。
  ScrapePipeline({
    required LibraryRepository repository,
    required TmdbService tmdbService,
    BangumiService? bangumiService,
    this._fanartService,
    this._selectTextlessVariant,
    this._clearLogoResolver,
    required this._gatewayBuilder,
    this._scanner = const ScrapeDirectoryScanner(),
    this._scanRunner,
    this._computeWorker = const ScrapeComputeWorker(),
    this._photosStorage,
    this._mappingIndex,
    this._snapshotStore,
    this._diagnosticLog,
    this._eventBus,
    this._maxWorkConcurrency = defaultWorkConcurrency,
    Map<int, List<BangumiRelatedSubject>>? bangumiRelationCache,
  }) : _repository = repository,
       _tmdbService = tmdbService,
       _bangumiService = bangumiService,
       _sharedRelationCache = bangumiRelationCache ?? <int, List<BangumiRelatedSubject>>{},
       _persister = ScrapeWorkPersister(repository, photosStorage: _photosStorage),
       _candidateFetcher = ScrapeCandidateFetcher(tmdbService, bangumiService: bangumiService),
       _interactiveCandidateFetcher = ScrapeCandidateFetcher(
         tmdbService,
         bangumiService: bangumiService,
         requestPriority: RequestPriority.interactive,
       ) {
    _matchResolver = ScrapeMatchResolver(
      fetcher: _candidateFetcher,
      computeWorker: _computeWorker,
      mappingIndex: _mappingIndex,
    );
    _interactiveMatchResolver = ScrapeMatchResolver(
      fetcher: _interactiveCandidateFetcher,
      computeWorker: _computeWorker,
      mappingIndex: _mappingIndex,
    );
    _artworkEnricher = ScrapeArtworkEnricher(fanartService: _fanartService, mappingIndex: _mappingIndex);
    _workDirectorySync = WorkDirectorySyncService(
      repository: _repository,
      tmdbService: _tmdbService,
      candidateFetcher: _candidateFetcher,
      persister: _persister,
      gatewayBuilder: _gatewayBuilder,
      scanner: _scanner,
      computeWorker: _computeWorker,
      photosStorage: _photosStorage,
    );
  }

  /// 阶段 3 跨作品并发刮削默认并发度（仅并发在线元数据请求，写库与进度串行保护）。
  static const int defaultWorkConcurrency = 5;

  final LibraryRepository _repository;
  final TmdbService _tmdbService;
  final BangumiService? _bangumiService;
  final FanartService? _fanartService;
  final TextlessVariantSelector? _selectTextlessVariant;
  final ClearLogoResolver? _clearLogoResolver;
  final WorkArtworkStoragePort? _photosStorage;
  final BangumiTmdbIndex? _mappingIndex;
  final DirectoryScanSnapshotStore? _snapshotStore;
  final int _maxWorkConcurrency;
  final GatewayBuilder _gatewayBuilder;
  final DirectoryScanner _scanner;
  final ScrapeSourceScanRunner? _scanRunner;
  final DiagnosticLogPort? _diagnosticLog;
  final DomainEventBus? _eventBus;
  final ScrapeWorkPersister _persister;
  final ScrapeCandidateFetcher _candidateFetcher;
  final ScrapeCandidateFetcher _interactiveCandidateFetcher;
  final ScrapeComputeWorker _computeWorker;
  late final ScrapeMatchResolver _matchResolver;
  late final ScrapeMatchResolver _interactiveMatchResolver;
  late final ScrapeArtworkEnricher _artworkEnricher;
  late final WorkDirectorySyncService _workDirectorySync;
  final Map<int, int> _tmdbCollectionIdByTmdbId = <int, int>{};
  final Map<int, List<BangumiRelatedSubject>> _sharedRelationCache;
  final _scopedRelations = Expando<Map<int, List<BangumiRelatedSubject>>>();

  // 关联条目也与扫描同寿命，避免一次查询失败导致后续一直缺少特别篇。
  Map<int, List<BangumiRelatedSubject>> get _bangumiRelationCache {
    final scope = ScrapeRequestScope.current;
    if (scope == null) return _sharedRelationCache;
    return _scopedRelations[scope] ??= <int, List<BangumiRelatedSubject>>{};
  }

  /// 刷新单部作品。默认保留缺项，只有明确允许清理时才移除失效记录。
  Future<SingleWorkSyncResult> syncSingleWorkDirectory(
    String workId, {
    bool allowRemoval = false,
    bool Function()? isCancelled,
  }) => _workDirectorySync.syncSingleWork(workId, allowRemoval: allowRemoval, isCancelled: isCancelled);

  /// 对指定媒体源执行完整的扫描 + 四段漏斗刮削流水线。
  ///
  /// 默认启用目录树快照增量复用与中断断点续扫。
  Future<ScrapeProgress> scanAndScrapeSource(
    MediaSource source, {
    List<String>? scanRootsOverride,
    bool Function()? isCancelled,
    ScrapeProgressListener? onProgress,
    ScrapeWorkPersistedListener? onWorkPersisted,
  }) => ScrapeMeter().run(
    () => _scanAndScrapeSource(
      source,
      scanRootsOverride: scanRootsOverride,
      isCancelled: isCancelled,
      onProgress: onProgress,
      onWorkPersisted: onWorkPersisted,
    ),
  );

  Future<ScrapeProgress> _scanAndScrapeSource(
    MediaSource source, {
    List<String>? scanRootsOverride,
    bool Function()? isCancelled,
    ScrapeProgressListener? onProgress,
    ScrapeWorkPersistedListener? onWorkPersisted,
  }) async {
    // 独立包装回调，避免 Dart `?.call(tracker.advance(...))` 在监听器为空时短路跳过状态推进。
    void emit(ScrapeProgress s) => onProgress?.call(s);

    final meter = ScrapeMeter.current!;
    _missing.clear();
    final effectiveRoots = scanRootsOverride ?? const <String>[];
    final tracker = ScrapeProgressTracker(
      sourceId: source.id,
      sourceLabel: source.label,
      selectedRoots: effectiveRoots,
    );
    emit(tracker.snapshot);

    final gateway = await _gatewayBuilder(source);
    final store = source.kind == MediaSourceKind.webdav ? _snapshotStore : null;
    String snapshotKey = '';
    final computeSession = _computeWorker.openSession();
    _tmdbService.beginSessionCache();
    try {
      await ReleaseGroups.prepare();
      final ignored = IgnoredSourcePaths(source, await _repository.getIgnoredFolders(source.id));
      snapshotKey = store == null
          ? ''
          : DirectoryScanSnapshotStore.keyFor(
              MediaSourceView(
                id: SourceId.trusted(source.id),
                kind: source.kind,
                label: source.label,
                location: source.location,
                username: source.username,
              ),
              DirectoryScanner.normalizeScanRoots(effectiveRoots),
              ignoredPaths: ignored.sortedKeys,
            );
      final previousSnapshot = store != null ? await store.load(snapshotKey) : null;

      _logDecision(
        code: 'scraper.scan.start',
        message: '开始扫描媒体源：${source.label}',
        source: 'ScrapePipeline.scanAndScrapeSource',
        context: <String, Object?>{
          'sourceId': source.id,
          'sourceKind': source.kind.name,
          'rootCount': effectiveRoots.length,
        },
      );

      // 断点即刻保存。完整快照等缺失文件复核后再发布，避免错误清单长期命中。
      DirectoryScanSnapshot? completedSnapshot;
      Future<void> checkpoint(DirectoryScanSnapshot snapshot) async {
        if (snapshot.isComplete) {
          completedSnapshot = snapshot;
        } else {
          await store?.save(snapshot);
        }
      }

      final catalog = _repository is ScanCatalogReader ? _repository as ScanCatalogReader : null;
      final token = catalog?.scanCatalogToken;
      final variantsBeforeScan =
          await (catalog?.readScanCatalog(source.id) ?? _repository.getVariantsBySource(source.id));
      final roots = DirectoryScanner.normalizeScanRoots(effectiveRoots);
      final prefixes = roots.toSet();
      bool inScope(String path) {
        if (roots.length == 1) return roots.first.isEmpty || path.startsWith('${roots.first}/');
        for (var i = path.indexOf('/'); i >= 0; i = path.indexOf('/', i + 1)) {
          if (prefixes.contains(path.substring(0, i))) return true;
        }
        return false;
      }

      final scopedVideos = [
        for (final v in variantsBeforeScan)
          if (v.assetKind == AssetKind.video &&
              inScope(v.relativePath.replaceAll('\\', '/')) &&
              !ignored.contains(v.relativePath))
            v,
      ];
      final copyPairs = MediaVariant.copyPairs(scopedVideos);
      final baseline = SourceHealthBaseline(
        scopedVideos.where((v) => !copyPairs.containsKey(v)).map((v) => v.relativePath),
      );
      var coveredCopies = const <String>{};

      Future<DirectoryScanResult> scan(DirectoryScanSnapshot? previous) {
        completedSnapshot = null;
        meter.startScan();
        void handleProgress(String dir, int dirCount, int fileCount) {
          emit(
            tracker.updateScanProgress(
              currentDir: dir,
              scannedDirectories: dirCount,
              foundFiles: fileCount,
              cancelRequested: isCancelled?.call() ?? false,
            ),
          );
        }

        final runner = _scanRunner;
        if (runner != null) {
          return runner(
            source,
            gateway,
            scanRoots: effectiveRoots,
            detectLocalCovers: MediaSourceLocation.usesDirectPath(source.kind, source.location),
            snapshotKey: snapshotKey,
            previousSnapshot: previous,
            onCheckpoint: store == null ? null : checkpoint,
            isCancelled: isCancelled,
            onFolderVisited: tracker.recordFolderVisited,
            onProgress: handleProgress,
          );
        }
        return _scanner.scan(
          gateway,
          scanRoots: effectiveRoots,
          shouldIgnore: ignored.isEmpty ? null : ignored.contains,
          onListing: baseline.checkListing,
          detectLocalCovers: MediaSourceLocation.usesDirectPath(source.kind, source.location),
          profileOverride: DirectoryScanProfile.forSourceKind(source.kind),
          sourceId: snapshotKey,
          previousSnapshot: previous,
          onCheckpoint: store == null ? null : checkpoint,
          isCancelled: isCancelled,
          onFolderVisited: tracker.recordFolderVisited,
          onProgress: handleProgress,
        );
      }

      // 枚举目录期间可能已有其他同步任务补录新集，旧目录结果无权删除这些新增记录。
      meter.enter('目录扫描');
      DirectoryScanResult scanResult;
      try {
        scanResult = await scan(previousSnapshot);
        meter.recordScan(scanResult);
      } catch (error) {
        // 断点记录的待扫目录可能已被移除，重新列举父目录以确认当前拓扑。
        if (previousSnapshot == null ||
            previousSnapshot.isComplete ||
            SourceAccessErrorClassifier.classify(error, source.kind).kind != SourceAccessProblemKind.path) {
          rethrow;
        }
        _logDecision(
          code: 'scraper.scan.snapshot_fallback',
          message: '断点路径不存在，回退至全量目录树复查',
          severity: DiagnosticSeverity.warn,
          source: 'ScrapePipeline.scanAndScrapeSource',
          context: <String, Object?>{'sourceId': source.id},
        );
        scanResult = await scan(null);
        meter.recordScan(scanResult);
      }

      String parentOf(String path) {
        final slash = path.lastIndexOf('/');
        return slash < 0 ? '' : path.substring(0, slash);
      }

      final editionWorks = <String>{};
      final unverifiedDirectories = <String>{};
      final incompleteVideoDirectories = <String>{};
      final incompleteVideoWorkIds = <String>{};
      final missingAssetIds = <String>{};
      var listingsConsistent = true;
      if (!scanResult.cancelled && !(isCancelled?.call() ?? false) && variantsBeforeScan.isNotEmpty) {
        // 同目录漏报单个文件也必须复查。远端复查只列出缺失文件的直接父目录。
        var expected = 0;
        var videoCount = 0;
        var missingVideos = 0;
        final live = {
          for (final f in scanResult.files) f.relativePath.replaceAll('\\', '/'): f.fileSize,
          for (final f in scanResult.ignoredCopies) f.relativePath.replaceAll('\\', '/'): f.fileSize,
        };
        coveredCopies = MediaVariant.coveredCopyIds(copyPairs, (path) => live[path.replaceAll('\\', '/')]);
        final missing = <String>{};
        for (final v in variantsBeforeScan) {
          if (coveredCopies.contains(v.id) || ignored.contains(v.relativePath)) continue;
          final path = v.relativePath.replaceAll('\\', '/');
          if (!inScope(path)) continue;
          expected++;
          if (v.assetKind == AssetKind.video) videoCount++;
          if (!live.containsKey(path)) {
            if (v.assetKind == AssetKind.video) missingVideos++;
            missing.add(path);
            _missing[v.id] = v;
          }
        }
        if (missingVideos > 0) {
          // 整库大面积异常不发起逐目录复核，小范围换版先核对分集。
          if (missingVideos > 128) {
            SourceListingLoss.check(videoCount, missingVideos, '视频');
          }
          final plan = await VideoEditionUpdate.prepare(
            coveredCopies: coveredCopies,
            repository: _repository,
            gateway: gateway,
            originals: variantsBeforeScan,
            files: scanResult.files,
            missing: _missing.values,
            cancelled: isCancelled,
          );
          SourceListingLoss.check(videoCount, missingVideos - plan.replacements.length, '视频');
          SourceListingLoss.check(expected, missing.length - plan.replacements.length, '文件');
          if (await plan.apply(_repository, source, isCancelled, catalogToken: token)) {
            for (final next in plan.replacements.values) {
              final old = _missing.remove(next.id)!;
              missing.remove(old.relativePath.replaceAll('\\', '/'));
              missingVideos--;
              editionWorks.add(next.workId);
            }
            for (final workId in editionWorks) {
              final work = await _repository.findWorkById(workId);
              if (work != null) onWorkPersisted?.call(workId, work.scrapeStatus, work.title);
            }
          }
        }
        // 扫图或唱片暂不可见时保护其索引和快照，但不阻断同作品正片追更。
        for (final file in _missing.values) {
          if (file.assetKind == AssetKind.video) {
            incompleteVideoWorkIds.add(file.workId);
            incompleteVideoDirectories.add(parentOf(file.relativePath.replaceAll('\\', '/')));
          } else {
            missingAssetIds.add(file.id);
          }
        }
        SourceListingLoss.check(videoCount, missingVideos, '视频');
        SourceListingLoss.check(expected, missing.length, '文件');
        if (missing.isNotEmpty) {
          // 连续两次漏报也不能证明用户要移除。保留原索引，作废相关目录快照。
          listingsConsistent = false;
          if (source.kind != MediaSourceKind.local) {
            final verified = <String>{};
            await _workDirectorySync.confirmMissingFiles(
              gateway,
              source.kind,
              missing,
              isCancelled,
              requireOtherVideo: false,
              verified: verified,
            );
            _missing.removeWhere((_, file) => !verified.contains(file.relativePath.replaceAll('\\', '/')));
          }
          unverifiedDirectories.addAll(missing.map(parentOf));
          if (!(isCancelled?.call() ?? false)) {
            _logDecision(
              code: 'scraper.scan.inconsistent_listing',
              message: '目录存在缺项，保留原有记录',
              severity: DiagnosticSeverity.warn,
              source: 'ScrapePipeline.scanAndScrapeSource',
              context: {'sourceId': source.id, 'missingCount': missing.length},
            );
          }
        }
      }

      final checkedFiles = ScrapeDirectoryScanner.retainRemoteSubtitles(
        scanResult,
        source.kind,
        scopedVideos,
        ignored,
        unverifiedDirectories: unverifiedDirectories,
      );
      final verifiedSnapshot = completedSnapshot;
      if (store != null &&
          verifiedSnapshot != null &&
          (!listingsConsistent || !(isCancelled?.call() ?? false)) &&
          source.hasSameConnection(await _repository.findSourceById(source.id))) {
        try {
          await store.save(
            verifiedSnapshot.withoutListings(unverifiedDirectories),
            healthy: unverifiedDirectories.isEmpty,
          );
        } catch (error, stackTrace) {
          developer.log(
            '保存复核后的目录扫描快照失败',
            name: 'konata.directory_scan_snapshot_store',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }

      meter.enter('索引与素材整理');
      if (scanResult.cancelled || (isCancelled?.call() ?? false)) {
        final cancelled = tracker.advance(
          phase: ScrapePhase.cancelled,
          currentItemName: '已取消扫描',
          scannedDirectories: scanResult.scannedDirectories,
          folderVideoCounts: scanResult.folderVideoCounts,
          cancelRequested: true,
        );
        emit(cancelled);
        return cancelled;
      }

      emit(
        tracker.advance(
          phase: ScrapePhase.grouping,
          currentItemName: '正在聚合作品目录...',
          scannedDirectories: scanResult.scannedDirectories,
          foundFiles: scanResult.files.length,
          folderVideoCounts: scanResult.folderVideoCounts,
        ),
      );

      if (!source.hasSameConnection(await _repository.findSourceById(source.id))) {
        throw StateError('扫描期间媒体源已移除或连接已更改，请重新扫描');
      }
      // 枚举期间没有任何写入才复用，其他连接提交或正在写入时重新取索引。
      final existingSourceVariants = editionWorks.isEmpty && token != null && token == catalog?.scanCatalogToken
          ? variantsBeforeScan
          : await (catalog?.readScanCatalog(source.id) ?? _repository.getVariantsBySource(source.id));
      // 扫描期间变更过绑定时只从新索引补回字幕，避免恢复用户刚解除的旧关联。
      final scanFiles = identical(variantsBeforeScan, existingSourceVariants)
          ? checkedFiles
          : ScrapeDirectoryScanner.retainRemoteSubtitles(scanResult, source.kind, existingSourceVariants, ignored);
      final allExistingWorks = await _repository.getAllWorks();
      final unmappedVideoIds = existingSourceVariants.isEmpty
          ? const <String>{}
          : await _repository.getUnmappedVideoIds(source.id);
      final worksById = <String, Work>{for (final w in allExistingWorks) w.id: w};
      final scanIndex = ScanVariantIndex(existingSourceVariants);
      final sourceVariantByPath = ScrapeWorkPersister.indexVariantsByPath(existingSourceVariants);
      final workIdByRelPath = <String, String>{};
      final unlockedVariantsByWorkId = <String, List<MediaVariant>>{};
      final lockedByNormalizedPath = <String, MediaVariant?>{};
      for (final variant in existingSourceVariants) {
        if (coveredCopies.contains(variant.id) || ignored.contains(variant.relativePath)) continue;
        workIdByRelPath[variant.relativePath] = variant.workId;
        if (variant.workLocked || variant.scopeLocked) {
          final norm = _normalizeSourceRelPath(variant.relativePath);
          if (norm.isNotEmpty) {
            lockedByNormalizedPath[norm] = lockedByNormalizedPath.containsKey(norm) ? null : variant;
          }
        } else if (!missingAssetIds.contains(variant.id)) {
          unlockedVariantsByWorkId.putIfAbsent(variant.workId, () => <MediaVariant>[]).add(variant);
        }
      }

      final lockedActiveWorkIds = <String>{};
      final lockedActiveVariantIds = <String>{};
      final refreshedLocked = <String, ScannedFileInput>{};
      final unlockedScanFiles = <ScannedFileInput>[];
      // 文件名大小写不同可能对应两个实体。只有旧锁和新清单均无歧义时才容忍大小写变化。
      if (lockedByNormalizedPath.isNotEmpty) {
        final seen = <String>{};
        for (final file in scanResult.files) {
          final norm = _normalizeSourceRelPath(file.relativePath);
          if (lockedByNormalizedPath[norm] != null && !seen.add(norm)) {
            lockedByNormalizedPath[norm] = null;
          }
        }
      }
      for (final file in scanFiles) {
        if (ignored.contains(file.relativePath)) continue;
        final exact = sourceVariantByPath['${source.id}::${file.relativePath}'];
        final lockedVariant =
            exact ??
            (lockedByNormalizedPath.isEmpty
                ? null
                : lockedByNormalizedPath[_normalizeSourceRelPath(file.relativePath)]);
        if (lockedVariant != null && (lockedVariant.workLocked || lockedVariant.scopeLocked)) {
          lockedActiveWorkIds.add(lockedVariant.workId);
          lockedActiveVariantIds.add(lockedVariant.id);
          // 手动锁定仅保护作品归属及作用域，文件大小和云盘标识仍跟随扫描结果。
          if (file.fileSize != lockedVariant.fileSize ||
              (file.remoteFileId != null && file.remoteFileId != lockedVariant.remoteFileId)) {
            refreshedLocked[lockedVariant.id] = file;
          }
        } else {
          unlockedScanFiles.add(file);
        }
      }

      final localCoverAbsByFolder = <String, String>{};
      if (MediaSourceLocation.usesDirectPath(source.kind, source.location) &&
          scanResult.localCoverByFolder.isNotEmpty) {
        for (final entry in scanResult.localCoverByFolder.entries) {
          final segments = entry.value.split('/').where((seg) => seg.isNotEmpty).toList(growable: false);
          if (segments.isEmpty) continue;
          localCoverAbsByFolder[entry.key] = p.joinAll([source.location, ...segments]);
        }
      }

      meter.enter('文件分组与筛选');
      final groupedWorksAll = await computeSession.groupFiles(
        sourceId: source.id,
        files: unlockedScanFiles,
        nfoByFolder: scanResult.nfoByFolder,
        localCoverByFolder: localCoverAbsByFolder,
      );
      // 缺少同目录视频可能改变季号与合并集判断，暂缓受影响作品的全部映射写入。
      final filteredWorks = ignored.isEmpty && incompleteVideoWorkIds.isEmpty
          ? groupedWorksAll
          : groupedWorksAll
                .where((folder) {
                  if (ignored.contains(folder.folderRelativePath)) return false;
                  if (incompleteVideoWorkIds.isEmpty) return true;
                  return !folder.variants.any(
                    (file) =>
                        incompleteVideoWorkIds.contains(workIdByRelPath[file.relativePath]) ||
                        incompleteVideoDirectories.contains(parentOf(file.relativePath.replaceAll('\\', '/'))),
                  );
                })
                .toList(growable: false);
      // 零开销三级难度排程：按「简单（显式 ID）→ 中等（常规无 ID）→ 困难（乱目录/高歧义）」稳定排序，
      // 让简单目录最先瞬间匹配并实时上墙展示，困难目录排在末尾并按需启动第二套专属救援规则。
      final groupedWorks = MatchDifficultyClassifier.sortByDifficulty(filteredWorks);
      final tierCounts = MatchDifficultyClassifier.countByDifficulty(groupedWorks);

      meter.enter('逐部刮削');
      meter.processing.start();
      emit(
        tracker.advance(
          phase: ScrapePhase.scraping,
          totalWorks: groupedWorks.length,
          processedWorks: 0,
          easyWorks: tierCounts.easy,
          mediumWorks: tierCounts.medium,
          hardWorks: tierCounts.hard,
          currentDifficulty: groupedWorks.isEmpty ? null : groupedWorks.first.matchDifficulty,
        ),
      );

      // 预计算同物理父目录下被多个兄弟拆簇共同指向的冲突 workId（如升级前未拆分旧主卡），
      // 仅排除真正存在兄弟争抢的旧卡，允许已独立归并至异目录存活主卡的拆簇稳定复用并快跳。
      final conflictingSplitWorkIdsByRoot = <String, Set<String>>{};
      final splitClustersByRoot = <String, List<GroupedWorkFolder>>{};
      for (final folder in groupedWorks) {
        if (!folder.isSplitCluster) continue;
        final normRoot = _normalizeSourceRelPath(folder.physicalRootFolder ?? '');
        if (normRoot.isEmpty) continue;
        splitClustersByRoot.putIfAbsent(normRoot, () => <GroupedWorkFolder>[]).add(folder);
      }
      for (final entry in splitClustersByRoot.entries) {
        final root = entry.key;
        final clusters = entry.value;
        final ownerClusterCount = <String, int>{};
        for (final cluster in clusters) {
          final seenInCluster = <String>{};
          for (final v in cluster.variants) {
            final ownerId = workIdByRelPath[v.relativePath];
            if (ownerId != null) {
              seenInCluster.add(ownerId);
            }
          }
          for (final id in seenInCluster) {
            ownerClusterCount[id] = (ownerClusterCount[id] ?? 0) + 1;
          }
        }
        final conflicts = <String>{
          ScrapeWorkPersister.deterministicId('${source.id}::$root'),
          for (final c in ownerClusterCount.entries)
            if (c.value >= 2) c.key,
        };
        conflictingSplitWorkIdsByRoot[root] = conflicts;
      }

      final scanContext = _ScanBatchContext(
        isCancelled: isCancelled,
        ignored: ignored,
        source: source,
        computeWorker: computeSession,
        worksById: worksById,
        workIdByRelPath: workIdByRelPath,
        scanIndex: scanIndex,
        sourceVariantByPath: sourceVariantByPath,
        unlockedVariantsByWorkId: unlockedVariantsByWorkId,
        unmappedVideoIds: unmappedVideoIds,
        conflictingSplitWorkIdsByRoot: conflictingSplitWorkIdsByRoot,
        persistMutex: _AsyncMutex(),
      );

      final activeWorkIds = <String>{...lockedActiveWorkIds};
      final conflictedWorkIds = <String>{};
      final activeVariantIds = <String>{
        ...lockedActiveVariantIds,
        ...coveredCopies,
        if (!ignored.isEmpty)
          for (final v in variantsBeforeScan)
            if (ignored.contains(v.relativePath)) v.id,
      };
      final workIdByFolderPath = <String, String>{};
      final identityMutatedWorkIds = <String>{};

      // 阶段 3 受控跨作品并发池：重叠多部作品的在线元数据往返，同时对写库与进度上报串行加锁防竞态。
      final effectiveConcurrency = _maxWorkConcurrency < 1
          ? 1
          : (_maxWorkConcurrency > groupedWorks.length ? groupedWorks.length : _maxWorkConcurrency);
      var nextIndex = 0;
      var cancelledDuringScrape = false;
      Object? fatalError;
      StackTrace? fatalStackTrace;

      Future<void> runWorker() async {
        while (true) {
          if (fatalError != null) return;
          if (isCancelled?.call() ?? false) {
            cancelledDuringScrape = true;
            return;
          }
          if (nextIndex >= groupedWorks.length) return;
          final folder = groupedWorks[nextIndex++];
          emit(tracker.advance(currentItemName: folder.cleanTitle, currentDifficulty: folder.matchDifficulty));

          final _FolderProcessResult result;
          try {
            result = await meter.work(
              folder.cleanTitle,
              () => _processSingleFolderSafe(source.id, folder, scanContext: scanContext, isCancelled: isCancelled),
              isCancelled: isCancelled,
            );
          } on ScrapeWorkConflict catch (conflict) {
            if (isCancelled?.call() ?? false) {
              cancelledDuringScrape = true;
              return;
            }
            // 旧匹配失效只跳过这一部，不让它进入后续归并与缺失文件清理。
            meter.skipped++;
            conflictedWorkIds.add(conflict.workId);
            // 同一目录可能包含多部独立特别篇。任一切片冲突都要保留其他切片原有的文件。
            for (final file in folder.variants) {
              final previous = scanContext.scanIndex.findByPath(file.sourceId, file.relativePath);
              if (previous != null) conflictedWorkIds.add(previous.workId);
            }
            emit(
              tracker.advance(processedWorks: tracker.snapshot.processedWorks + 1, currentItemName: '已跳过扫描期间发生变更的作品'),
            );
            continue;
          } catch (error, stackTrace) {
            meter.failures++;
            fatalError ??= error;
            fatalStackTrace ??= stackTrace;
            return;
          }

          if (isCancelled?.call() ?? false) {
            cancelledDuringScrape = true;
            return;
          }

          if (!result.didPersist) meter.skipped++;
          activeWorkIds.add(result.workId);
          activeWorkIds.addAll(result.extraWorkIds);
          workIdByFolderPath[folder.folderRelativePath] = result.workId;
          for (final v in folder.variants) {
            final key = '${v.sourceId}::${v.relativePath}';
            activeVariantIds.add(
              scanIndex.findByPath(v.sourceId, v.relativePath)?.id ??
                  sourceVariantByPath[key]?.id ??
                  ScrapeWorkPersister.deterministicId(key),
            );
          }
          if (result.didPersist) {
            if (!result.episodeSyncOnly) {
              identityMutatedWorkIds.add(result.workId);
              identityMutatedWorkIds.addAll(result.extraWorkIds);
            }
            onWorkPersisted?.call(result.workId, result.status, result.displayTitle);
          }
          final snap = tracker.snapshot;
          emit(
            tracker.advance(
              processedWorks: snap.processedWorks + 1,
              matchedWorks: snap.matchedWorks + (result.status == ScrapeStatus.matched ? 1 : 0),
              reviewWorks: snap.reviewWorks + (result.status == ScrapeStatus.needsReview ? 1 : 0),
              unmatchedWorks: snap.unmatchedWorks + (result.status == ScrapeStatus.unmatched ? 1 : 0),
              hardRescuedWorks: snap.hardRescuedWorks + (result.rescuedByHardRules ? 1 : 0),
              lastMatchedTitle: result.status == ScrapeStatus.matched ? result.displayTitle : null,
            ),
          );
        }
      }

      if (effectiveConcurrency > 0) {
        // 网络长等待期间更新耗时和在途分类，复用原目录快照。
        final pulse = onProgress == null
            ? null
            : Timer.periodic(const Duration(seconds: 1), (_) {
                emit(tracker.snapshot.copyWith(performance: meter.snapshot()));
              });
        try {
          await Future.wait([for (var i = 0; i < effectiveConcurrency; i++) runWorker()]);
        } finally {
          pulse?.cancel();
          meter.processing.stop();
        }
      }

      meter.enter('清理与合并');
      if (fatalError != null) {
        Error.throwWithStackTrace(fatalError!, fatalStackTrace!);
      }
      if (cancelledDuringScrape || (isCancelled?.call() ?? false)) {
        final cancelled = tracker.advance(
          phase: ScrapePhase.cancelled,
          currentItemName: '已取消刮削',
          cancelRequested: true,
        );
        emit(cancelled);
        return cancelled;
      }

      meter.processing.stop();
      emit(tracker.advance(currentItemName: '正在整理系列归组与收尾...'));

      // 支持全量与局部 scanRoots 范围修剪：非空 scopedRoots 仅清理对应目录前缀下的失联条目，绝不误删未选目录作品。
      // 断点续扫期间已完成目录可能被单作品自动同步更新，留待后续校验确认缺失项。
      final canPruneStale = listingsConsistent && !scanResult.resumedFromCheckpoint;
      final normalizedScopedRoots = effectiveRoots
          .map(_normalizeSourceRelPath)
          .where((r) => r.isNotEmpty)
          .toList(growable: false);
      bool withinScopedRoots(String rawRelPath) {
        if (normalizedScopedRoots.isEmpty) return true;
        final norm = _normalizeSourceRelPath(rawRelPath);
        return normalizedScopedRoots.any((root) => norm == root || norm.startsWith('$root/'));
      }

      if (conflictedWorkIds.isNotEmpty) {
        activeWorkIds.removeAll(conflictedWorkIds);
        identityMutatedWorkIds.removeAll(conflictedWorkIds);
        for (final variant in variantsBeforeScan) {
          if (conflictedWorkIds.contains(variant.workId)) {
            activeVariantIds.add(variant.id);
            refreshedLocked.remove(variant.id);
          }
        }
      }
      final hadStaleSourceVariant =
          canPruneStale &&
          existingSourceVariants.any((v) => withinScopedRoots(v.relativePath) && !activeVariantIds.contains(v.id));
      if (canPruneStale && refreshedLocked.isNotEmpty) {
        final original = {
          for (final v in variantsBeforeScan)
            if (refreshedLocked.containsKey(v.id)) v.id: v,
        };
        await _repository.runInTransaction(() async {
          if (!source.hasSameConnection(await _repository.findSourceById(source.id))) {
            return;
          }
          final current = await _repository.getVariantsBySource(source.id);
          if (isCancelled?.call() ?? false) return;
          await _repository.upsertMediaVariantsBatch([
            for (final v in current)
              if (refreshedLocked.containsKey(v.id) &&
                  v.hasSameScanIdentity(original[v.id]) &&
                  v.hasSameScanIdentity(scanIndex[v.id]))
                v.copyWith(
                  remoteFileId: refreshedLocked[v.id]!.remoteFileId,
                  fileSize: refreshedLocked[v.id]!.fileSize,
                ),
          ]);
        });
      }
      if (canPruneStale) {
        await _repository.pruneStaleSourceEntries(
          source: source,
          // 只收尾本次已成功入库的重归属文件。未归组、未处理的文件也不得视为已删除。
          variantsBeforeScan: variantsBeforeScan
              .where((v) => activeVariantIds.contains(v.id) && !conflictedWorkIds.contains(v.workId))
              .toList(growable: false),
          isCancelled: isCancelled,
          activeWorkIds: activeWorkIds,
          activeVariantIds: activeVariantIds,
          scopedRoots: effectiveRoots,
        );
      }

      // 方案 A：自动归并同一媒体源下匹配至完全相同强身份（TMDB 或 Bangumi）的多版本作品卡片
      // （涵盖多压制组洗版目录、不同兄弟目录及合集拆簇，完整保留多版本正片、特典、CD、Scan 与播放进度）。
      var mergedAnyWork = false;
      String? mergeWarning = listingsConsistent ? null : '目录有缺项，已跳过清理和自动合并。原记录已保留，请检查媒体源并重新扫描';
      if (listingsConsistent && activeWorkIds.isNotEmpty && !(isCancelled?.call() ?? false)) {
        final mergeRes = await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
          expectedSource: source,
          diagnosticLog: _diagnosticLog,
          repository: _repository,
          sourceId: source.id,
          focusWorkIds: activeWorkIds,
          photosStorage: _photosStorage,
          isCancelled: isCancelled,
        );
        mergeWarning = mergeRes.warning;
        if (mergeWarning != null) {
          _logDecision(
            code: 'scraper.merge.incomplete',
            message: mergeWarning,
            severity: DiagnosticSeverity.warn,
            source: 'ScrapePipeline.scanAndScrapeSource',
            context: {'conflicts': mergeRes.skippedConflicts.length, 'incomplete': mergeRes.followUpFailures.length},
          );
        }
        if (mergeRes.absorbedIds.isNotEmpty) {
          mergedAnyWork = true;
          activeWorkIds.removeAll(mergeRes.absorbedIds);
          identityMutatedWorkIds.removeAll(mergeRes.absorbedIds);
          for (final id in mergeRes.absorbedIds) {
            scanContext.worksById.remove(id);
          }
          for (final targetId in mergeRes.survivingTargetIds) {
            identityMutatedWorkIds.add(targetId);
            final refreshed = await _repository.findWorkById(targetId);
            if (refreshed != null) {
              scanContext.worksById[targetId] = refreshed;
            }
          }
        }
      }

      // 当局部扫描新入库的作品在同源范围外存在同身份/同名旧副本，且旧目录已在源端消失时，仅加入待确认列表。
      if (canPruneStale && effectiveRoots.isNotEmpty && activeWorkIds.isNotEmpty && !(isCancelled?.call() ?? false)) {
        await pruneMovedOutOfScopeGhostWorks(
          repository: _repository,
          gateway: gateway,
          source: source,
          newlyActiveWorkIds: activeWorkIds,
          onMissing: (file) => _missing[file.id] = file,
          scopedRoots: effectiveRoots,
          isCancelled: isCancelled,
        );
      }

      if (isCancelled?.call() ?? false) {
        final cancelled = tracker.advance(
          phase: ScrapePhase.cancelled,
          currentItemName: '已取消刮削',
          cancelRequested: true,
        );
        emit(cancelled);
        return cancelled;
      }

      // 仅对身份变更和异常旧系列复核关联，普通无变化扫描不查远端。
      if (identityMutatedWorkIds.isNotEmpty ||
          mergedAnyWork ||
          hadStaleSourceVariant ||
          SeriesAutoLinker.suspectSeries(
            scanContext.worksById.values,
            existingSourceVariants
                .where((v) => v.assetKind == AssetKind.video)
                .map((v) => (id: v.id, workId: v.workId, sourceId: v.sourceId, relativePath: v.relativePath)),
          ).isNotEmpty) {
        final focusBangumiIds = <int>{
          for (final id in identityMutatedWorkIds)
            if ((scanContext.worksById[id]?.bangumiId ?? 0) > 0) scanContext.worksById[id]!.bangumiId!,
        };
        try {
          meter.enter('系列关联');
          await SeriesAutoLinker.reconcileAll(
            repository: _repository,
            bangumiService: _bangumiService,
            tmdbService: _tmdbService,
            tmdbCollectionIdByTmdbId: _tmdbCollectionIdByTmdbId,
            focusBangumiIds: focusBangumiIds,
            focusWorkIds: identityMutatedWorkIds,
            relationCache: _bangumiRelationCache,
            isCancelled: isCancelled,
            onRelationProgress: (done, total) {
              if (total > 0 && !(isCancelled?.call() ?? false)) {
                emit(tracker.advance(currentItemName: '正在整理系列归组 ($done/$total)...'));
              }
            },
          );
        } catch (linkError) {
          if (!NetworkErrorSanitizer.isTransientNetworkError(linkError)) {
            rethrow;
          }
        }
      }

      if (isCancelled?.call() ?? false) {
        final cancelled = tracker.advance(
          phase: ScrapePhase.cancelled,
          currentItemName: '已取消刮削',
          cancelRequested: true,
          errorMessage: mergeWarning,
        );
        emit(cancelled);
        return cancelled;
      }

      final completed = tracker.advance(
        phase: ScrapePhase.completed,
        currentItemName: '刮削完成',
        errorMessage: mergeWarning,
      );
      _logDecision(
        code: 'scraper.scan.completed',
        message: '媒体源刮削完成：${source.label}',
        source: 'ScrapePipeline.scanAndScrapeSource',
        context: <String, Object?>{
          'sourceId': source.id,
          'matchedWorks': completed.matchedWorks,
          'reviewWorks': completed.reviewWorks,
          'unmatchedWorks': completed.unmatchedWorks,
          'totalWorks': completed.totalWorks,
          'elapsedMs': completed.performance?.elapsed.inMilliseconds,
          'phaseMs': completed.performance?.phases.map((k, v) => MapEntry(k, v ~/ 1000)),
          'scanPasses': completed.performance?.scanPasses,
          'reusedDirectories': completed.performance?.reusedDirectories,
          'scanRateLimits': completed.performance?.scanRateLimits,
          'timeoutCounts': completed.performance?.timeoutCounts,
          'retryCounts': completed.performance?.retryCounts,
          'requests': completed.performance?.requests.map(
            (k, v) => MapEntry(k, {'count': v.count, 'ms': v.micros ~/ 1000}),
          ),
          'skipped': meter.skipped,
          'failures': meter.failures,
          'retries': completed.performance?.retries,
          'timeouts': completed.performance?.timeouts,
          'persistMs': (completed.performance?.persistMicros ?? 0) ~/ 1000,
        },
      );
      emit(completed);
      return completed;
    } catch (error, stackTrace) {
      if (error is SourceListingLoss) {
        _missing.clear();
        if (store != null && snapshotKey.isNotEmpty) {
          try {
            await store.discardPending(snapshotKey);
          } catch (cleanupError) {
            developer.log('移除异常扫描断点失败', name: 'konata.directory_scan_snapshot_store', error: cleanupError);
          }
        }
      }
      _logDecision(
        code: error is SourceListingLoss ? 'scraper.scan.listing_loss' : 'scraper.scan.failed',
        message: '媒体源刮削异常终止：${source.label}',
        severity: DiagnosticSeverity.error,
        source: 'ScrapePipeline.scanAndScrapeSource',
        error: error,
        stackTrace: stackTrace,
        context: <String, Object?>{'sourceId': source.id},
      );
      final failed = tracker.advance(
        phase: ScrapePhase.failed,
        errorMessage: error is SourceListingLoss ? error.toString() : NetworkErrorSanitizer.toUserMessage(error),
      );
      emit(failed);
      rethrow;
    } finally {
      _tmdbService.endSessionCache();
      await computeSession.dispose();
      await gateway.close();
    }
  }

  Future<_FolderProcessResult> _processSingleFolderSafe(
    String sourceId,
    GroupedWorkFolder folder, {
    required _ScanBatchContext scanContext,
    bool Function()? isCancelled,
  }) async {
    try {
      return await _processSingleFolder(sourceId, folder, scanContext: scanContext, isCancelled: isCancelled);
    } catch (error) {
      if (!NetworkErrorSanitizer.isTransientNetworkError(error)) {
        rethrow;
      }
      if (isCancelled?.call() ?? false) {
        return _FolderProcessResult(
          status: ScrapeStatus.needsReview,
          workId: ScrapeWorkPersister.deterministicId('$sourceId::${folder.folderRelativePath}'),
          displayTitle: folder.cleanTitle,
          didPersist: false,
        );
      }
      ScrapeMeter.current?.failures++;
      final split = SeasonZeroRescan.inspect(
        folder: folder,
        worksById: scanContext.worksById,
        sourceVariantByPath: scanContext.sourceVariantByPath,
      );
      if (split.isSplit) {
        return _keepSeasonZeroOwners(split, scanContext, isCancelled);
      }
      // 旧库纠错需要有效的新归属，网络错误时保留原进度，避免在降级分支重新绑定到正片。
      final prior = scanContext.regularOwnerOfOva(folder);
      if (prior != null) return _keepOwner(prior);
      return scanContext.persistMutex.synchronized(() async {
        _logDecision(
          code: 'scraper.folder.transient_error',
          message: '远端刮削遭遇瞬态网络故障，保留既有状态并隔离异常',
          severity: DiagnosticSeverity.warn,
          source: 'ScrapePipeline._processSingleFolderSafe',
          error: error,
          context: <String, Object?>{'sourceId': sourceId, 'folder': folder.folderRelativePath},
        );
        final existing = await _persister.findExistingWorkForFolder(
          sourceId,
          folder,
          workIdByRelPath: scanContext.workIdByRelPath,
          worksById: scanContext.worksById,
          excludedSplitWorkIds: scanContext.conflictingSplitWorkIdsFor(folder),
        );
        final workId = existing?.id ?? ScrapeWorkPersister.deterministicId('$sourceId::${folder.folderRelativePath}');
        if (existing != null && existing.scrapeStatus == ScrapeStatus.matched) {
          await _commitScannedFolder(
            scanContext: scanContext,
            expected: existing,
            writeWork: false,
            work: existing,
            folder: folder,
          );
          return _FolderProcessResult(
            status: existing.scrapeStatus,
            workId: workId,
            displayTitle: existing.title,
            didPersist: true,
          );
        }
        final canPromoteLocalCover = WorkWallEligibility.shouldPromoteCoverFallback(
          folder: folder,
          coverPath: folder.localPosterPath,
        );
        final fallbackWork = canPromoteLocalCover
            ? ScrapeWorkPersister.buildCoverFallbackWork(
                id: workId,
                folder: folder,
                posterPath: folder.localPosterPath!,
              )
            : Work(
                id: workId,
                title: folder.cleanTitle,
                year: folder.year,
                folderTmdbHint: folder.explicitTmdbId,
                isManualLocked: false,
                scrapeStatus: ScrapeStatus.needsReview,
                reviewReason: NetworkErrorSanitizer.toUserMessage(error, prefix: 'TMDB 网络异常，已使用本地目录降级入库'),
              );
        await _commitScannedFolder(scanContext: scanContext, expected: existing, work: fallbackWork, folder: folder);
        return _FolderProcessResult(
          status: fallbackWork.scrapeStatus,
          workId: workId,
          displayTitle: fallbackWork.title,
          didPersist: true,
        );
      });
    }
  }

  // 旧库中同卡的其他来源或锁定正片不一定在本轮扫描范围内。
  Future<bool> _sharesOtherVideos(Work owner, GroupedWorkFolder folder, String sourceId) async {
    final paths = {for (final file in folder.variants) file.relativePath};
    return (await _repository.getVariantsByWork(
      owner.id,
    )).any((v) => v.assetKind == AssetKind.video && (v.sourceId != sourceId || !paths.contains(v.relativePath)));
  }

  static _FolderProcessResult _keepOwner(Work work) =>
      _FolderProcessResult(status: work.scrapeStatus, workId: work.id, displayTitle: work.title, didPersist: false);

  static bool _isParentSpecial(GroupedWorkFolder folder, TmdbWorkDetail detail) =>
      folder.isOvaCollection &&
      detail.mediaType == TmdbMediaType.tv &&
      !DirectoryAnalyzer.isOvaText(detail.title) &&
      (detail.seasons.any((s) => s.seasonNumber == 0) || folder.explicitTmdbId == detail.tmdbId);

  Future<_FolderProcessResult> _processSingleFolder(
    String sourceId,
    GroupedWorkFolder folder, {
    required _ScanBatchContext scanContext,
    bool Function()? isCancelled,
  }) async {
    final splitSeasonZeroOwners = SeasonZeroRescan.inspect(
      folder: folder,
      worksById: scanContext.worksById,
      sourceVariantByPath: scanContext.sourceVariantByPath,
    );
    if (splitSeasonZeroOwners.isSplit) {
      if (splitSeasonZeroOwners.hasNewFiles) {
        splitSeasonZeroOwners.checkReviewWork(
          scanContext.worksById[splitSeasonZeroOwners.reviewId],
          scanContext.scanIndex,
        );
      }
      if (!splitSeasonZeroOwners.hasNewFiles || splitSeasonZeroOwners.ownersById.values.any((w) => w.isManualLocked)) {
        return _keepSeasonZeroOwners(splitSeasonZeroOwners, scanContext, isCancelled);
      }
    }

    final regularOwner = scanContext.regularOwnerOfOva(folder);
    if (regularOwner != null && scanContext.protectedOvaOwner(regularOwner, folder)) {
      return _keepOwner(regularOwner);
    }
    final original = await _persister.findExistingWorkForFolder(
      sourceId,
      folder,
      workIdByRelPath: scanContext.workIdByRelPath,
      worksById: scanContext.worksById,
      excludedSplitWorkIds: scanContext.conflictingSplitWorkIdsFor(folder),
    );
    final stableId = ScrapeWorkPersister.deterministicId('$sourceId::${folder.folderRelativePath}');
    final separateId = folder.isOvaCollection
        ? ScrapeWorkPersister.deterministicId('$sourceId::ova::${folder.folderRelativePath}')
        : null;
    // 旧合并卡的主键也可能来自 OAD 目录。先找回已拆出的卡，避免第二次扫描再写入母剧。
    final separate = separateId == null ? null : scanContext.worksById[separateId];
    final splitFromParent = regularOwner != null && await _sharesOtherVideos(regularOwner, folder, sourceId);
    final existing = separate ?? (splitFromParent && original?.id == regularOwner.id ? null : original);
    final workId = existing?.id ?? (splitFromParent && stableId == regularOwner.id ? separateId! : stableId);

    // 增量重扫零请求快跳：已成功入库（TMDB / Bangumi 独立条目 / Fanart / 本地封面 / 人工锁定）且物理文件集与字幕未变化、
    // 且未出现新的显式 ID/季提示时，直接沿用既有入库结果并跳过全部在线 API 与重复写库；详情页始终保留手动重抓与补绑入口。
    final hasMatchedIdentityOrCover =
        existing != null &&
        (existing.tmdbId != null ||
            existing.bangumiId != null ||
            existing.tvdbId != null ||
            existing.isManualLocked ||
            (existing.posterPath != null && existing.posterPath!.trim().isNotEmpty));
    if (!splitSeasonZeroOwners.isSplit &&
        regularOwner == null &&
        existing != null &&
        existing.scrapeStatus == ScrapeStatus.matched &&
        hasMatchedIdentityOrCover &&
        _canFastSkipUnchangedMatchedWork(
          unmappedVideoIds: scanContext.unmappedVideoIds,
          bangumiAvailable: _bangumiService != null && (existing.tmdbId == null || _tmdbService.isConfigured),
          existing: existing,
          folder: folder,
          existingUnlockedVariants: scanContext.unlockedVariantsByWorkId[existing.id] ?? const [],
          mappingIndex: _mappingIndex,
        )) {
      return _FolderProcessResult(
        status: existing.scrapeStatus,
        workId: workId,
        displayTitle: existing.title,
        didPersist: false,
      );
    }

    // 阶段 1A：已自动匹配作品的增量加集 / 删集快通道：
    // 追番目录新增一集、删集或换字幕时跳过全部 TMDB/Bangumi 搜索与艺术图重抓，仅按需同步目标季剧集与文件。
    if (!splitSeasonZeroOwners.isSplit &&
        regularOwner == null &&
        existing != null &&
        !existing.isManualLocked &&
        existing.scrapeStatus == ScrapeStatus.matched &&
        _canUseIncrementalEpisodeFastPath(existing: existing, folder: folder, mappingIndex: _mappingIndex)) {
      await _workDirectorySync.syncMatchedWorkEpisodesOnly(
        work: existing,
        folder: folder,
        scanIndex: scanContext.scanIndex,
        runPersist: scanContext.persistMutex.synchronized,
        isCancelled: isCancelled,
      );
      _logDecision(
        code: 'scraper.work.incremental_episode_sync',
        message: '已匹配作品增量分集同步完成：${existing.title}',
        source: 'ScrapePipeline._processSingleFolder',
        context: <String, Object?>{'workId': existing.id},
      );
      return _FolderProcessResult(
        status: existing.scrapeStatus,
        workId: workId,
        displayTitle: existing.title,
        didPersist: true,
        episodeSyncOnly: true,
      );
    }

    final seasons = _extractReferencedSeasons(folder);

    // 阶段 1：人工锁定保护，跳过自动重刮削，仅同步新增文件与剧集关联（保留手动文件映射与 Bangumi 穿插校准）。
    if (!splitSeasonZeroOwners.isSplit && existing != null && existing.isManualLocked) {
      _logDecision(
        code: 'scraper.work.manual_lock_preserved',
        message: '保留人工锁定作品元数据并仅同步分集文件：${existing.title}',
        source: 'ScrapePipeline._processSingleFolder',
        context: <String, Object?>{'workId': existing.id, 'title': existing.title},
      );
      final lockedSeasons = <int>{
        ...seasons,
        if (existing.matchedSeason != null && existing.matchedSeason! > 0) existing.matchedSeason!,
      };
      TmdbWorkDetail? lockedDetail;
      if (existing.tmdbId != null && existing.tmdbMediaType != null) {
        try {
          lockedDetail = await _tmdbService.getWorkDetail(
            existing.tmdbId!,
            existing.tmdbMediaType!,
            priority: RequestPriority.background,
            includeImages: false,
          );
        } catch (error) {
          developer.log('锁定作品详情预拉失败，继续本地分集同步', name: 'konata.scrape_orchestrator', error: error);
          lockedDetail = null;
        }
      }
      final preRemap =
          (lockedDetail != null && lockedDetail.mediaType == TmdbMediaType.tv && lockedDetail.seasons.isNotEmpty)
          ? EpisodeRemapper.buildPlan(
              folder: folder,
              tmdbSeasons: lockedDetail.seasons,
              matchedSeason: existing.matchedSeason,
            )
          : null;
      if (preRemap != null) {
        lockedSeasons.addAll(preRemap.referencedSeasons);
      }
      if (lockedDetail?.collectionId != null && lockedDetail!.collectionId! > 0) {
        _tmdbCollectionIdByTmdbId[lockedDetail.tmdbId] = lockedDetail.collectionId!;
      }
      final episodes = (existing.tmdbId != null && existing.tmdbMediaType != null)
          ? await _candidateFetcher.fetchEpisodesForDetail(existing.tmdbId!, existing.tmdbMediaType!, lockedSeasons)
          : const <TmdbEpisodeDetail>[];
      final bgmEps =
          (existing.bangumiId != null &&
              ((preRemap?.hasInterspersedSpecialCandidate ?? false) ||
                  episodes.isEmpty ||
                  episodes.any((e) => e.title.trim().isEmpty)))
          ? await _candidateFetcher.fetchBangumiEpisodes(existing.bangumiId!, type: null)
          : const <BangumiEpisodeEntry>[];
      final finalRemap =
          (lockedDetail != null && lockedDetail.mediaType == TmdbMediaType.tv && lockedDetail.seasons.isNotEmpty)
          ? EpisodeRemapper.buildPlan(
              folder: folder,
              tmdbSeasons: lockedDetail.seasons,
              matchedSeason: existing.matchedSeason,
              tmdbEpisodes: episodes,
              bangumiEpisodes: bgmEps,
            )
          : preRemap;
      if (isCancelled?.call() ?? false) {
        return _FolderProcessResult(
          status: existing.scrapeStatus,
          workId: workId,
          displayTitle: existing.title,
          didPersist: false,
        );
      }
      await scanContext.persistMutex.synchronized(() async {
        final retained = existing.tmdbMediaType == TmdbMediaType.tv && (existing.matchedSeason ?? 0) > 0
            ? retainedEpisodeMapping(
                work: existing,
                folder: folder,
                episodes: await _repository.getEpisodesByWork(existing.id),
                variants: scanContext.unlockedVariantsByWorkId[existing.id] ?? const [],
              )
            : null;
        await _commitScannedFolder(
          scanContext: scanContext,
          expected: existing,
          writeWork: false,
          work: existing,
          folder: folder,
          tmdbEpisodes: episodes,
          bangumiEpisodes: bgmEps,
          remapPlan: reconcileSeasonMapping(finalRemap, retained?.plan, lockedDetail?.seasons ?? const []),
        );
      });
      return _FolderProcessResult(
        status: existing.scrapeStatus,
        workId: workId,
        displayTitle: existing.title,
        didPersist: true,
      );
    }

    Object? tmdbNetworkError;
    void recordTmdbError(Object err) {
      tmdbNetworkError ??= err;
    }

    // 阶段 2：显式文件夹 `[tmdbid=xxx]` / `.nfo` 精确直连通道（含首选 404 跨类型重试与 Bangumi 补充封面）。
    var effectiveFolder = folder;
    if (!splitSeasonZeroOwners.isSplit && _tmdbService.isConfigured && folder.explicitTmdbId != null) {
      final detail = await _candidateFetcher.fetchExplicitDetail(folder, onNetworkError: recordTmdbError);
      if (detail != null) {
        final preSeason = folder.seasonHint ?? rules.fallbackResolveSeason(folder: folder, detail: detail);
        // 显式 TMDB 目录优先通过离线双向索引 O(log N) 反查精准 Bangumi ID 直拉详情，
        // 避免对海量显式 ID 目录逐部发起模糊关键词 POST 搜索；未命中时平滑回退常规搜索。
        final reverseMatches =
            _mappingIndex?.lookupBangumiIdsByTmdb(
              mediaType: detail.mediaType,
              tmdbId: detail.tmdbId,
              season: preSeason,
              strictSeason: true,
            ) ??
            const <BangumiReverseMatch>[];
        // 电影或已锁定季号时直接取前 3 条（覆盖分割放送上下季）；多季剧集未定季时仅在候选数 <= 3 才直拉，
        // 避免长篇多季番（如 5+ 季）只取前两季遗漏真实季条目。
        final allowReverseDirect =
            preSeason != null || detail.mediaType == TmdbMediaType.movie || reverseMatches.length <= 3;
        final directBgmIds = <int>[
          if (folder.explicitBangumiId != null) folder.explicitBangumiId!,
          if (allowReverseDirect)
            for (final match in reverseMatches.take(3))
              if (match.bangumiId != folder.explicitBangumiId) match.bangumiId,
        ];
        final usedDirectBgm = directBgmIds.isNotEmpty;
        var bgmCandidates = usedDirectBgm
            ? await _candidateFetcher.fetchBangumiSubjectsByIds(directBgmIds)
            : const <BangumiSubjectCandidate>[];
        if (bgmCandidates.isEmpty) {
          bgmCandidates = await _candidateFetcher.fetchBangumiCandidates(
            folder,
            extraQueries: [detail.title, ...detail.aliases.take(2)],
          );
        }
        var explicitDecision = await scanContext.computeWorker.evaluateMatch(
          folder,
          [detail],
          bangumiCandidates: bgmCandidates,
          mappingIndex: _mappingIndex,
        );
        if (usedDirectBgm && explicitDecision.bestBangumi == null) {
          final fallbackBgm = await _candidateFetcher.fetchBangumiCandidates(
            folder,
            extraQueries: [detail.title, ...detail.aliases.take(2)],
          );
          if (fallbackBgm.isNotEmpty) {
            explicitDecision = await scanContext.computeWorker.evaluateMatch(
              folder,
              [detail],
              bangumiCandidates: fallbackBgm,
              mappingIndex: _mappingIndex,
            );
          }
        }
        if (isCancelled?.call() ?? false) {
          return _FolderProcessResult(
            status: ScrapeStatus.unmatched,
            workId: workId,
            displayTitle: folder.cleanTitle,
            didPersist: false,
          );
        }
        final status = await _bindAndPersistDetail(
          workId: workId,
          existing: existing,
          folder: folder,
          detail: detail,
          matchedSeason:
              explicitDecision.matchedSeason ??
              folder.seasonHint ??
              rules.fallbackResolveSeason(folder: folder, detail: detail),
          bangumiCandidate: explicitDecision.bestBangumi,
          seasons: seasons,
          isManualLocked: existing?.isManualLocked ?? false,
          scanContext: scanContext,
          isCancelled: isCancelled,
        );
        return _FolderProcessResult(
          status: status,
          workId: workId,
          displayTitle: scanContext.worksById[workId]?.title ?? detail.title,
          didPersist: status == ScrapeStatus.matched,
        );
      }
      // 仅在无网络异常（即双侧真实 404）时清除失效的 explicitTmdbId，防止网络故障误抹除目录显式提示。
      if (tmdbNetworkError == null) {
        effectiveFolder = folder.withoutExplicitTmdb();
      }
    }

    if (regularOwner != null && tmdbNetworkError != null) return _keepOwner(regularOwner);

    // 阶段 3：Bangumi 在线优先匹配 -> 离线映射直连快通道 -> 交叉关键词救回 TMDB 搜索 -> 合集父系列兜底 -> 双向互保重评（未命中时自动触发困难目录第二套规则）。
    // 已有特别篇重新拆分时需要保留联网前的分集编排，包括单独改过标题或集号的记录。
    final splitBindings = <String, ManualWorkBinding>{};
    if (_bangumiService != null && effectiveFolder.variants.length >= 2) {
      final originalOwners = <String, Work>{...splitSeasonZeroOwners.ownersById};
      if (existing != null) originalOwners[existing.id] = existing;
      for (final owner in originalOwners.values) {
        splitBindings[owner.id] = await ManualWorkBinding.capture(_repository, owner);
      }
    }

    final pending = splitSeasonZeroOwners.isSplit ? scanContext.worksById[splitSeasonZeroOwners.reviewId] : null;
    if (pending != null) {
      splitBindings[pending.id] = await ManualWorkBinding.capture(_repository, pending);
    }
    final resolution = await _matchResolver.resolve(
      effectiveFolder,
      tmdbUnavailable: tmdbNetworkError != null,
      computeWorker: scanContext.computeWorker,
    );
    if (isCancelled?.call() ?? false) {
      return _FolderProcessResult(
        status: ScrapeStatus.unmatched,
        workId: workId,
        displayTitle: effectiveFolder.cleanTitle,
        didPersist: false,
      );
    }
    if (resolution.networkError != null) {
      recordTmdbError(resolution.networkError!);
    }
    final decision = resolution.decision;
    final requestError = tmdbNetworkError ?? resolution.bangumiNetworkError;
    // 限流或超时时没有新候选，并不代表上次的待复核信息已失效。
    final keepCandidates = requestError != null && decision.topCandidates.isEmpty;

    if (decision.level == MatchLevel.autoBind && decision.best != null) {
      final resolvedSeason = _isParentSpecial(effectiveFolder, decision.best!.detail)
          ? 0
          : decision.matchedSeason ?? decision.best!.matchedSeason;
      if (resolvedSeason == 0 &&
          decision.best!.detail.mediaType == TmdbMediaType.tv &&
          decision.bestBangumi != null &&
          _bangumiService != null) {
        final existingByBgm = <int, String>{
          ...splitSeasonZeroOwners.workIdByBangumiId,
          if (existing != null && (existing.bangumiId ?? 0) > 0) existing.bangumiId!: existing.id,
        };
        final slices = await SeasonZeroWorkSplitter.tryPlanSplit(
          sourceId: sourceId,
          primaryWorkId: workId,
          folder: effectiveFolder,
          detail: decision.best!.detail,
          matchedSeason: resolvedSeason,
          bangumiCandidate: decision.bestBangumi,
          bangumiService: _bangumiService,
          knownBangumiCandidates: resolution.bangumiCandidates,
          mappingIndex: _mappingIndex,
          relationCache: _bangumiRelationCache,
          existingWorkIdByBangumiId: existingByBgm.isEmpty ? null : existingByBgm,
          priority: RequestPriority.background,
        );
        if (slices != null && slices.length >= 2) {
          final ids = {for (final slice in slices) slice.workId};
          if (!ids.containsAll(splitBindings.keys.where((id) => id != pending?.id))) {
            throw ScrapeWorkConflict(workId);
          }
          for (final slice in slices) {
            final id = slice.workId;
            final previous = scanContext.worksById[id];
            if (previous != null && (!splitBindings.containsKey(id) || previous.isManualLocked)) {
              throw ScrapeWorkConflict(id);
            }
            for (final file in slice.folder.variants) {
              final previousFile = scanContext.scanIndex.findByPath(file.sourceId, file.relativePath);
              if (previousFile != null &&
                  previousFile.workId != id &&
                  (!splitBindings.containsKey(previousFile.workId) ||
                      (splitSeasonZeroOwners.isSplit && previousFile.workId != pending?.id) ||
                      previousFile.mappingLocked ||
                      previousFile.workLocked ||
                      previousFile.scopeLocked)) {
                throw ScrapeWorkConflict(previousFile.workId);
              }
            }
          }
          if (isCancelled?.call() ?? false) throw ScrapeWorkConflict(workId);
          // 只处理已确认的第 0 季，避免重复拉取原目录默认的第 1 季。
          // 已有独立条目仅更新物理属性，新增特别篇单独获取详情。
          final retained = splitSeasonZeroOwners.isSplit ? splitSeasonZeroOwners : null;
          final targets = slices.where(
            (slice) =>
                retained == null ||
                !retained.ownersById.containsKey(slice.workId) ||
                slice.folder.variants.any(
                  (file) => scanContext.scanIndex.findByPath(file.sourceId, file.relativePath)?.workId != slice.workId,
                ),
          );
          final plans = await Future.wait(
            targets.map(
              (slice) => _prepareMatchedFolder(
                workId: slice.workId,
                existing: splitBindings[slice.workId]?.original,
                folder: slice.folder,
                detail: decision.best!.detail,
                matchedSeason: 0,
                bangumiCandidate: slice.bangumiCandidate,
                seasons: const {0},
                isManualLocked: false,
              ),
            ),
          );
          await scanContext.persistMutex.synchronized(() async {
            await _commitPreparedFolders(
              plans,
              scanContext: scanContext,
              bindings: splitBindings.values,
              cleanupWorkIds: {for (final plan in plans) plan.work.id},
              retainedSplit: retained,
              clearCandidates: true,
              isCancelled: isCancelled,
            );
            for (final plan in plans) {
              for (final file in plan.folder.variants) {
                scanContext.workIdByRelPath[file.relativePath] = plan.work.id;
              }
            }
            for (final plan in plans) {
              _publishMatchedWork(plan.work);
            }
          });
          return _FolderProcessResult(
            status: ScrapeStatus.matched,
            workId: slices.first.workId,
            extraWorkIds: slices.skip(1).map((s) => s.workId).toList(growable: false),
            displayTitle: scanContext.worksById[slices.first.workId]!.title,
            didPersist: true,
            rescuedByHardRules: resolution.rescuedByHardRules,
          );
        }
      }
      if (splitSeasonZeroOwners.isSplit) {
        return _keepSeasonZeroOwners(splitSeasonZeroOwners, scanContext, isCancelled);
      }
      final status = await _bindAndPersistDetail(
        workId: workId,
        existing: existing,
        folder: effectiveFolder,
        detail: decision.best!.detail,
        matchedSeason: resolvedSeason,
        bangumiCandidate: decision.bestBangumi,
        seasons: seasons,
        isManualLocked: false,
        scanContext: scanContext,
        isCancelled: isCancelled,
      );
      return _FolderProcessResult(
        status: status,
        workId: workId,
        displayTitle: scanContext.worksById[workId]?.title ?? decision.best!.detail.title,
        didPersist: status == ScrapeStatus.matched,
        rescuedByHardRules: resolution.rescuedByHardRules,
      );
    }

    if (splitSeasonZeroOwners.isSplit) {
      return _keepSeasonZeroOwners(splitSeasonZeroOwners, scanContext, isCancelled);
    }

    // 既有 Bangumi 单源作品在次轮扫描尝试升级补齐 TMDB 时：
    // 若常规关键词重评因目录名宽泛未能 autoBind，优先按已确认的 Bangumi ID 唯一离线映射直连升级 TMDB；
    // 若仍无法升级，则绝不将已匹配的 Bangumi 作品降级抹空为 needsReview。
    if (_tmdbService.isConfigured &&
        tmdbNetworkError == null &&
        existing != null &&
        !existing.metadataLocked &&
        existing.tmdbId == null &&
        existing.bangumiId != null &&
        existing.scrapeStatus == ScrapeStatus.matched) {
      final mappedTargets = BangumiTmdbIndex.resolveTargets(existing.bangumiId!, index: _mappingIndex);
      if (mappedTargets.length == 1) {
        final target = mappedTargets.single;
        TmdbWorkDetail? mappedDetail;
        for (final cand in resolution.candidates) {
          if (cand.mediaType == target.type && cand.tmdbId == target.id) {
            mappedDetail = cand;
            break;
          }
        }
        if (mappedDetail == null) {
          try {
            mappedDetail = await _tmdbService.getWorkDetail(
              target.id,
              target.type,
              priority: RequestPriority.background,
              includeImages: false,
            );
          } catch (error) {
            if (NetworkErrorSanitizer.isTransientNetworkError(error)) {
              recordTmdbError(error);
            }
          }
        }
        if (mappedDetail != null && !(isCancelled?.call() ?? false)) {
          final attachedBgm = resolution.bestBangumi?.subject.id == existing.bangumiId ? resolution.bestBangumi : null;
          final status = await _bindAndPersistDetail(
            workId: workId,
            existing: existing,
            folder: effectiveFolder,
            detail: mappedDetail,
            matchedSeason:
                target.season ??
                effectiveFolder.seasonHint ??
                rules.fallbackResolveSeason(folder: effectiveFolder, detail: mappedDetail),
            bangumiCandidate: attachedBgm,
            seasons: seasons,
            isManualLocked: false,
            scanContext: scanContext,
            isCancelled: isCancelled,
          );
          return _FolderProcessResult(
            status: status,
            workId: workId,
            displayTitle: scanContext.worksById[workId]?.title ?? mappedDetail.title,
            didPersist: status == ScrapeStatus.matched,
          );
        }
      }
      if (tmdbNetworkError == null) {
        final kept = existing.reviewReason != null ? existing.copyWith(clearReviewReason: true) : existing;
        await scanContext.persistMutex.synchronized(() async {
          await _commitScannedFolder(
            scanContext: scanContext,
            expected: existing,
            writeWork: kept.reviewReason != existing.reviewReason,
            work: kept,
            folder: effectiveFolder,
          );
        });
        return _FolderProcessResult(
          status: kept.scrapeStatus,
          workId: workId,
          displayTitle: kept.title,
          didPersist: true,
        );
      }
    }

    // 仅在明确匹配到目录指定的番组时校正未绑定电影数据库的旧卡，接口异常不得抹去有效的旧身份。
    final confirmedBangumi = decision.bestBangumi ?? resolution.bestBangumi;
    final explicitCorrection =
        existing != null &&
        existing.tmdbId == null &&
        !existing.metadataLocked &&
        folder.explicitBangumiId != existing.bangumiId &&
        (folder.explicitBangumiId ?? 0) > 0 &&
        confirmedBangumi?.subject.id == folder.explicitBangumiId;
    if (((!_tmdbService.isConfigured && !explicitCorrection) || tmdbNetworkError != null) &&
        existing != null &&
        existing.scrapeStatus == ScrapeStatus.matched) {
      await scanContext.persistMutex.synchronized(() async {
        await _commitScannedFolder(
          scanContext: scanContext,
          expected: existing,
          writeWork: false,
          work: existing,
          folder: effectiveFolder,
        );
      });
      return _FolderProcessResult(
        status: existing.scrapeStatus,
        workId: workId,
        displayTitle: existing.title,
        didPersist: true,
      );
    }

    final fallbackBgmCandidate =
        decision.bestBangumi ?? (tmdbNetworkError != null || explicitCorrection ? resolution.bestBangumi : null);
    if (decision.best == null && fallbackBgmCandidate != null) {
      final bgmWall = await _artworkEnricher.evaluateBangumiOnly(
        folder: effectiveFolder,
        bangumiCandidate: fallbackBgmCandidate,
        bangumiTier: resolution.bangumiTier,
        priority: RequestPriority.background,
      );
      final bgmStatus = (bgmWall.canPromote || (tmdbNetworkError == null && decision.level == MatchLevel.autoBind))
          ? ScrapeStatus.matched
          : ScrapeStatus.needsReview;
      // 即便仅凭 Bangumi 封面先上墙展示，当本次降级源于瞬时 TMDB 网络超时/中断时仍记录 reviewReason，
      // 确保下一次扫描自动自愈补齐 TMDB 元数据、16:9 背景图与跨目录多版本归并，而非永久快跳锁死。
      final bgmReviewReason = tmdbNetworkError != null
          ? NetworkErrorSanitizer.toUserMessage(tmdbNetworkError!, prefix: 'TMDB 网络异常，已降级使用 Bangumi 元数据入库')
          : (bgmStatus == ScrapeStatus.matched ? null : decision.reviewReason);
      final builtBgmWork = ScrapeWorkPersister.buildBangumiOnlyWork(
        id: workId,
        folder: effectiveFolder,
        bangumiCandidate: fallbackBgmCandidate,
        status: bgmStatus,
        reviewReason: bgmReviewReason,
        tvdbId: bgmWall.tvdbId,
        posterPathOverride: bgmWall.fanartPoster,
        backdropPath: bgmWall.fanartBackdrop,
        portraitBackdropPath: bgmWall.fanartPortraitBackdrop,
        logoPath: bgmWall.fanartLogo,
        isManualLocked: false,
      );
      final work = ScrapeWorkPersister.mergeWorkWithLocks(
        existing: existing,
        candidate: builtBgmWork,
        preserveScanArtwork: true,
      );
      final bgmEpisodes = (bgmStatus == ScrapeStatus.matched || tmdbNetworkError != null)
          ? await _candidateFetcher.fetchBangumiEpisodes(fallbackBgmCandidate.subject.id, type: null)
          : const <BangumiEpisodeEntry>[];
      if (isCancelled?.call() ?? false) {
        return _FolderProcessResult(status: bgmStatus, workId: workId, displayTitle: work.title, didPersist: false);
      }
      await scanContext.persistMutex.synchronized(() async {
        await _commitScannedFolder(
          scanContext: scanContext,
          expected: existing,
          work: work,
          folder: effectiveFolder,
          bangumiEpisodes: bgmEpisodes,
          candidates: keepCandidates ? null : decision.topCandidates,
        );
      });
      return _FolderProcessResult(
        status: bgmStatus,
        workId: workId,
        displayTitle: work.title,
        didPersist: true,
        rescuedByHardRules: resolution.rescuedByHardRules,
      );
    }

    // 条件 C / D：无 TMDB 与 Bangumi 主匹配，但具备 Fanart.tv 有效封面或本地目录封面且含有效正片时独立上墙。
    final coverFallback = await _artworkEnricher.evaluateCoverFallback(
      folder: effectiveFolder,
      existingTvdbId: existing?.tvdbId,
      priority: RequestPriority.background,
    );
    if (coverFallback.canPromote && coverFallback.posterPath != null) {
      final builtFallback = ScrapeWorkPersister.buildCoverFallbackWork(
        id: workId,
        folder: effectiveFolder,
        posterPath: coverFallback.posterPath!,
        tvdbId: coverFallback.tvdbId,
        backdropPath: coverFallback.backdropPath,
        portraitBackdropPath: coverFallback.portraitBackdropPath,
        logoPath: coverFallback.logoPath,
      );
      final work = ScrapeWorkPersister.mergeWorkWithLocks(
        existing: existing,
        candidate: builtFallback,
        preserveScanArtwork: true,
      );
      await scanContext.persistMutex.synchronized(() async {
        await _commitScannedFolder(
          scanContext: scanContext,
          expected: existing,
          work: work,
          folder: effectiveFolder,
          candidates: keepCandidates ? null : decision.topCandidates,
        );
      });
      return _FolderProcessResult(
        status: ScrapeStatus.matched,
        workId: workId,
        displayTitle: work.title,
        didPersist: true,
      );
    }

    final status = requestError != null || decision.level == MatchLevel.reviewRequired
        ? ScrapeStatus.needsReview
        : ScrapeStatus.unmatched;
    final reviewReason = requestError != null
        ? NetworkErrorSanitizer.toUserMessage(
            requestError,
            prefix: tmdbNetworkError != null ? 'TMDB 请求失败' : 'Bangumi 请求失败',
          )
        : decision.reviewReason;
    final work = keepCandidates && existing != null
        ? existing.copyWith(scrapeStatus: status, reviewReason: reviewReason)
        : Work(
            id: workId,
            title: effectiveFolder.cleanTitle,
            year: effectiveFolder.year,
            folderTmdbHint: effectiveFolder.explicitTmdbId,
            isManualLocked: false,
            scrapeStatus: status,
            reviewReason: reviewReason,
          );
    await scanContext.persistMutex.synchronized(() async {
      await _commitScannedFolder(
        scanContext: scanContext,
        expected: existing,
        work: work,
        folder: effectiveFolder,
        candidates: keepCandidates ? null : decision.topCandidates,
      );
    });
    return _FolderProcessResult(status: status, workId: workId, displayTitle: work.title, didPersist: true);
  }

  // 网络请求结束后才取得写锁。只有作品、剧集和文件映射全部提交成功，
  // 才能替换待复核候选、回收旧剧照并发布新状态。
  Future<void> _commitScannedFolder({
    required _ScanBatchContext scanContext,
    required Work work,
    required Work? expected,
    required GroupedWorkFolder folder,
    List<TmdbEpisodeDetail> tmdbEpisodes = const [],
    List<BangumiEpisodeEntry> bangumiEpisodes = const [],
    EpisodeRemapPlan? remapPlan,
    String? seasonName,
    List<ScoredTmdbCandidate>? candidates,
    bool writeWork = true,
  }) async {
    await _commitPreparedFolders(
      [
        _PreparedFolderWrite(
          work: work,
          expected: expected,
          folder: folder,
          tmdbEpisodes: tmdbEpisodes,
          bangumiEpisodes: bangumiEpisodes,
          remapPlan: remapPlan,
          seasonName: seasonName,
          // 待复核条目仍重新匹配，结论未变时只校验原记录，不刷新同步时间。
          writeWork: writeWork && (expected == null || !work.hasSameScrapeState(expected)),
          candidates: candidates == null ? null : ScrapeWorkPersister.topCandidates(work.id, candidates),
        ),
      ],
      scanContext: scanContext,
      isCancelled: scanContext.isCancelled,
    );
  }

  // 写入前统一核对原始归属，避免第一部移走文件后第二部把自己的变更误判为外部编辑。
  Future<void> _commitPreparedFolders(
    List<_PreparedFolderWrite> plans, {
    _ScanBatchContext? scanContext,
    Iterable<ManualWorkBinding> bindings = const [],
    SeasonZeroRescan? retainedSplit,
    Set<String> cleanupWorkIds = const {},
    bool clearCandidates = false,
    bool Function()? isCancelled,
  }) async {
    final firstId = plans.isEmpty ? retainedSplit!.ownersById.keys.first : plans.first.work.id;
    final staleById = <String, List<String>>{};
    void checkCancelled() {
      if (isCancelled?.call() ?? false) {
        throw ScrapeWorkConflict(firstId);
      }
    }

    Future<void> prepare(ScrapeTransfer? transfer) async {
      checkCancelled();
      final source = scanContext?.source;
      if (source != null && !source.hasSameConnection(await _repository.findSourceById(source.id))) {
        throw ScrapeWorkConflict(firstId);
      }
      if (source != null) {
        // 网络匹配期间用户可能已移出作品并设置忽略，旧计划不可重新建档。
        final ignored = scanContext!.ignored.recheck(source, await _repository.getIgnoredFolders(source.id));
        if (!ignored.isEmpty &&
            plans.any((plan) => plan.folder.variants.any((file) => ignored.contains(file.relativePath)))) {
          throw ScrapeWorkConflict(firstId);
        }
      }
      final capturedFiles = <String, MediaVariant>{};
      for (final binding in bindings) {
        final before = binding.original;
        if (!plans.any((plan) => plan.work.id == before.id)) {
          final current = await _repository.findWorkById(before.id);
          if (current == null || !before.hasSameScrapeState(current)) {
            throw ScrapeWorkConflict(before.id);
          }
        }
        for (final variant in await binding.checkFiles()) {
          capturedFiles[variant.id] = variant;
        }
      }
      for (final plan in plans) {
        final expected = plan.expected;
        final id = plan.work.id;
        final prior = scanContext?.regularOwnerOfOva(plan.folder);
        if (prior != null) {
          // 只迁移本轮识别到的原文件。联网期间改绑或加锁时整组保留，不能吞掉手动映射。
          final current = await _repository.findWorkById(prior.id);
          if (current == null || !prior.hasSameScrapeState(current)) throw ScrapeWorkConflict(prior.id);
          final oldFiles = <String, MediaVariant>{};
          for (final file in plan.folder.variants) {
            final old = scanContext!.sourceVariantByPath['${file.sourceId}::${file.relativePath}'];
            if (old != null) oldFiles[old.id] = old;
          }
          final latest = await _repository.getVariantsByIds(oldFiles.keys.toList());
          if (latest.length != oldFiles.length || latest.any((v) => !v.hasSameScanIdentity(oldFiles[v.id]))) {
            throw ScrapeWorkConflict(prior.id);
          }
        }
        if (staleById.containsKey(id)) throw ScrapeWorkConflict(id);
        staleById[id] = <String>[];
        // upsertWork 会校验已有作品，新增或只同步文件时单独核对。
        if (!plan.writeWork || expected == null) {
          final current = await _repository.findWorkById(id);
          if (expected == null ? current != null : current == null || !expected.hasSameScrapeState(current)) {
            throw ScrapeWorkConflict(id);
          }
        }
      }
      for (final plan in plans) {
        checkCancelled();
        final work = plan.work;
        if (plan.writeWork) {
          if (transfer != null) {
            transfer.works.add((work: work, expected: plan.expected));
          } else {
            await _repository.upsertWork(work, expected: plan.expected);
          }
        }
        await _persister.syncEpisodesAndVariants(
          work: work,
          previousWork: plan.expected,
          folder: plan.folder,
          tmdbEpisodes: plan.tmdbEpisodes,
          bangumiEpisodes: plan.bangumiEpisodes,
          remapPlan: plan.remapPlan,
          seasonName: plan.seasonName,
          resetManualLocks: plan.resetManualLocks,
          scanIndex: scanContext?.scanIndex,
          preloadedSourceVariantsById: scanContext == null ? capturedFiles : null,
          transfer: transfer,
          deferredStillCleanup: staleById[work.id]!,
        );
        final candidates = clearCandidates ? const <ScrapeCandidateSummary>[] : plan.candidates;
        if (candidates != null) {
          if (transfer != null) {
            transfer.candidates[work.id] = candidates;
          } else if (candidates.isEmpty) {
            await _repository.clearScrapeCandidates(work.id);
          } else {
            await _repository.saveScrapeCandidates(work.id, candidates);
          }
        }
      }
      if (retainedSplit != null && scanContext != null) {
        await retainedSplit.updateKnownFiles(
          _repository,
          scanContext.scanIndex,
          transfer: transfer,
          written: staleById.keys.toSet(),
        );
      }
      if (transfer != null) {
        transfer.cleanupWorkIds.addAll(cleanupWorkIds);
      } else {
        for (final id in cleanupWorkIds) {
          await _repository.deleteOrphanEpisodes(id);
        }
      }
      checkCancelled();
    }

    // 同作品重新识别集号也可能移动已有进度。没有播放历史需要迁移时仍只提交资料库。
    final movesExistingFiles =
        plans.length > 1 ||
        (scanContext != null &&
            plans.any(
              (plan) => plan.folder.variants.any((file) {
                final old = scanContext.scanIndex.findByPath(file.sourceId, file.relativePath);
                return old != null &&
                    (old.workId != plan.work.id ||
                        (old.episodeId != null && (!old.mappingLocked || plan.resetManualLocks)));
              }),
            ));
    if ((movesExistingFiles ? _repository : null) case final ScrapeTransferStore store) {
      await store.commitScrapeTransfer(firstId, prepare, checkCancelled);
    } else {
      await _repository.runInTransaction(() => prepare(null));
    }
    if (scanContext != null) {
      for (final plan in plans) {
        if (plan.writeWork) scanContext.worksById[plan.work.id] = plan.work;
      }
      retainedSplit?.publish(scanContext.scanIndex);
    }
    for (final plan in plans) {
      final work = plan.work;
      final stale = staleById[work.id]!;
      if (stale.isNotEmpty) {
        await _persister.deleteSupersededStills(work.id, stale);
      }
      if (plan.writeWork) {
        await renameCommittedWorkPhotos(
          _photosStorage?.renameWorkFolderIfNeeded,
          work.id,
          work.title,
          diagnosticLog: _diagnosticLog,
        );
      }
    }
  }

  Future<ScrapeStatus> _bindAndPersistDetail({
    required String workId,
    Work? existing,
    required GroupedWorkFolder folder,
    required TmdbWorkDetail detail,
    int? matchedSeason,
    ScoredBangumiCandidate? bangumiCandidate,
    required Set<int> seasons,
    required bool isManualLocked,
    required _ScanBatchContext scanContext,
    bool Function()? isCancelled,
  }) async {
    final plan = await _prepareMatchedFolder(
      workId: workId,
      existing: existing,
      folder: folder,
      detail: detail,
      matchedSeason: matchedSeason,
      bangumiCandidate: bangumiCandidate,
      seasons: seasons,
      isManualLocked: isManualLocked,
    );
    if (isCancelled?.call() ?? false) return ScrapeStatus.unmatched;
    await scanContext.persistMutex.synchronized(() async {
      await _commitPreparedFolders([plan], scanContext: scanContext, clearCandidates: true, isCancelled: isCancelled);
      _publishMatchedWork(plan.work);
    });
    return ScrapeStatus.matched;
  }

  Future<_PreparedFolderWrite> _prepareMatchedFolder({
    required String workId,
    Work? existing,
    required GroupedWorkFolder folder,
    required TmdbWorkDetail detail,
    int? matchedSeason,
    ScoredBangumiCandidate? bangumiCandidate,
    required Set<int> seasons,
    required bool isManualLocked,
  }) async {
    if (_isParentSpecial(folder, detail)) {
      matchedSeason = 0;
      seasons = const {0};
      // 同一个 TMDB 编号可对应多季，不能沿用第一季的番组进度。
      final bgm = bangumiCandidate?.subject;
      if (bgm != null &&
          folder.explicitBangumiId == null &&
          (bgm.platform?.toLowerCase() == 'tv' ||
              DirectoryAnalyzer.normalize(bgm.displayTitle) == DirectoryAnalyzer.normalize(detail.title))) {
        bangumiCandidate = null;
      }
    }
    final bundle = await _candidateFetcher.fetchBindingMetadata(
      folder: folder,
      detail: detail,
      seasons: seasons,
      matchedSeason: matchedSeason,
    );
    final effectiveDetail = bundle.detail;
    final preRemap = bundle.preRemap;
    if (effectiveDetail.collectionId != null && effectiveDetail.collectionId! > 0) {
      _tmdbCollectionIdByTmdbId[effectiveDetail.tmdbId] = effectiveDetail.collectionId!;
    }
    final seasonDetail = matchedSeason != null ? bundle.seasonDetails[matchedSeason] : null;

    final effectiveBgmId =
        bangumiCandidate?.subject.id ??
        (matchedSeason == 0 && existing?.matchedSeason != 0 ? null : existing?.bangumiId);
    final needBgmEpisodes =
        effectiveBgmId != null &&
        EpisodeRemapper.shouldFetchBangumiEpisodes(
          matchedSeason: matchedSeason,
          tmdbEpisodes: bundle.episodes,
          preRemap: preRemap,
        );
    final expectedMainCount = folder.mainEpisodeNumbers.toSet().length;
    Future<List<BangumiEpisodeEntry>> loadEpisodes() async => needBgmEpisodes
        ? (matchedSeason == 0
              ? await _candidateFetcher.fetchBangumiEpisodesForSeasonZero(
                  effectiveBgmId,
                  expectedMainCount: expectedMainCount > 0 ? expectedMainCount : 1,
                  subjectHint: bangumiCandidate?.subject,
                  relationCache: _bangumiRelationCache,
                )
              : await _candidateFetcher.fetchBangumiEpisodes(effectiveBgmId, type: null))
        : const <BangumiEpisodeEntry>[];

    final artwork = _artworkEnricher.enrichTmdbDetail(
      detail: effectiveDetail,
      seasonDetail: seasonDetail,
      matchedSeason: matchedSeason,
      bangumiCandidate: bangumiCandidate,
      priority: RequestPriority.background,
    );

    // 两路没有数据依赖，等待双方收尾并保留原始异常类型供网络降级判断。
    final (fanartEnrich, bangumiEpisodes) = await _joinMetadata(artwork, loadEpisodes());

    final candidateWork = ScrapeWorkPersister.buildMatchedWork(
      id: workId,
      detail: effectiveDetail,
      folder: folder,
      matchedSeason: matchedSeason,
      seasonDetail: seasonDetail,
      bangumiCandidate: bangumiCandidate,
      tvdbIdOverride: fanartEnrich.tvdbId,
      fanartPosterOverride: fanartEnrich.posterOverride,
      fanartPosterFallback: fanartEnrich.posterFallback,
      fanartBackdropOverride: fanartEnrich.backdropOverride,
      fanartPortraitBackdropOverride: fanartEnrich.portraitBackdropOverride,
      fanartLogoOverride: fanartEnrich.logoOverride,
      localPosterFallback: folder.localPosterPath,
      fallbackYear: folder.year,
      folderTmdbHint: folder.explicitTmdbId,
      isManualLocked: isManualLocked,
      logoNegativeMask: fanartEnrich.logoNegativeMask,
    );
    final work = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: existing,
      candidate: candidateWork,
      preserveScanArtwork: true,
    );

    final remapPlan = (effectiveDetail.mediaType == TmdbMediaType.tv && effectiveDetail.seasons.isNotEmpty)
        ? EpisodeRemapper.buildPlan(
            folder: folder,
            tmdbSeasons: effectiveDetail.seasons,
            matchedSeason: matchedSeason,
            tmdbEpisodes: bundle.episodes,
            bangumiEpisodes: bangumiEpisodes,
          )
        : preRemap;

    return _PreparedFolderWrite(
      work: work,
      expected: existing,
      folder: folder,
      tmdbEpisodes: bundle.episodes,
      bangumiEpisodes: bangumiEpisodes,
      remapPlan: remapPlan,
      seasonName: seasonDetail?.name,
    );
  }

  // 拆分结果全部提交以后，才允许详情页或资料库观察到新条目。
  void _publishMatchedWork(Work work) {
    _logDecision(
      code: 'scraper.work.persisted',
      message: '作品落库完成：${work.title}',
      source: 'ScrapePipeline._bindAndPersistDetail',
      context: <String, Object?>{
        'workId': work.id,
        'tmdbId': work.tmdbId,
        'matchedSeason': work.matchedSeason,
        'status': work.scrapeStatus.name,
      },
    );
    _eventBus?.publish(
      LibraryWorkChangedEvent(
        workId: WorkId.trusted(work.id),
        reason: 'scraped',
        occurredAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// 判断仅命中 Bangumi 的未锁定作品是否属于可自愈的 TMDB 缺失降级态（此前因 TMDB 网络异常降级，或离线映射表明确存在对应 TMDB 条目）。
  static bool _needsTmdbUpgradeFromBangumiOnly(Work existing, BangumiTmdbIndex? mappingIndex) {
    if (existing.isManualLocked || existing.metadataLocked) return false;
    if (existing.tmdbId != null && existing.tmdbId! > 0) return false;
    final bgmId = existing.bangumiId;
    if (bgmId == null || bgmId <= 0) return false;
    if (existing.reviewReason != null && existing.reviewReason!.trim().isNotEmpty) {
      return true;
    }
    return BangumiTmdbIndex.resolveTargets(bgmId, index: mappingIndex).isNotEmpty;
  }

  /// 判断已自动匹配的作品发生文件增删时是否可走零搜索增量剧集同步快通道。
  static bool _canUseIncrementalEpisodeFastPath({
    required Work existing,
    required GroupedWorkFolder folder,
    BangumiTmdbIndex? mappingIndex,
  }) {
    final hasIdentity = (existing.tmdbId != null && existing.tmdbMediaType != null) || existing.bangumiId != null;
    if (!hasIdentity) return false;
    if (_needsTmdbUpgradeFromBangumiOnly(existing, mappingIndex)) {
      return false;
    }
    if (folder.explicitTmdbId != null && folder.explicitTmdbId != existing.tmdbId) {
      return false;
    }
    if (folder.explicitBangumiId != null && folder.explicitBangumiId != existing.bangumiId) {
      return false;
    }
    if (existing.tmdbId != null &&
        existing.tmdbMediaType == TmdbMediaType.tv &&
        existing.matchedSeason == null &&
        folder.seasonHint != null) {
      return false;
    }
    if ((existing.posterPath == null || existing.posterPath!.trim().isEmpty) &&
        folder.localPosterPath != null &&
        folder.localPosterPath!.trim().isNotEmpty) {
      return false;
    }
    return true;
  }

  static String _fileSignature(MediaVariant v) {
    final subs = List<String>.of(v.externalSubtitles)..sort();
    return '${v.sourceId}\u0000${v.relativePath}\u0000${v.fileSize}\u0000'
        '${v.assetKind.index}\u0000${v.remoteFileId ?? ''}\u0000${subs.join('\u0001')}';
  }

  // 已拆分的作品不能回退为单条匹配。完整匹配不可用时仅更新文件属性，新增文件单独待复核。
  Future<_FolderProcessResult> _keepSeasonZeroOwners(
    SeasonZeroRescan split,
    _ScanBatchContext context,
    bool Function()? isCancelled,
  ) async {
    final ids = split.orderedWorkIds;
    final plans = <_PreparedFolderWrite>[];
    if (split.hasNewFiles) {
      final previous = context.worksById[split.reviewId];
      split.checkReviewWork(previous, context.scanIndex);
      plans.add(
        _PreparedFolderWrite(
          work:
              previous ??
              Work(
                id: split.reviewId,
                title: '${split.folder.cleanTitle} · 新增文件',
                scrapeStatus: ScrapeStatus.needsReview,
                reviewReason: '这个目录已拆分为独立特别篇，请核对新增文件的归属。',
              ),
          expected: previous,
          folder: split.reviewFolder(),
          writeWork: previous == null,
        ),
      );
    }
    final changed = split.hasChanges || plans.isNotEmpty;
    if (changed) {
      await context.persistMutex.synchronized(() async {
        await _commitPreparedFolders(plans, scanContext: context, retainedSplit: split, isCancelled: isCancelled);
        for (final plan in plans) {
          for (final file in plan.folder.variants) {
            context.workIdByRelPath[file.relativePath] = plan.work.id;
          }
        }
      });
    }
    if (plans.isNotEmpty) {
      return _FolderProcessResult(
        status: ScrapeStatus.needsReview,
        workId: plans.single.work.id,
        extraWorkIds: ids,
        displayTitle: plans.single.work.title,
        didPersist: true,
        episodeSyncOnly: true,
      );
    }
    return _FolderProcessResult(
      status: ScrapeStatus.matched,
      workId: ids.first,
      extraWorkIds: ids.skip(1).toList(growable: false),
      displayTitle: split.ownersById[ids.first]!.title,
      didPersist: changed,
      episodeSyncOnly: true,
    );
  }

  /// 判断已成功匹配的作品在增量重扫时其未锁定文件集是否完全未变化，允许零网络请求直接快跳。
  ///
  /// 当同一作品已由同父目录多个压制组子目录归并时，按当前文件夹物理目录前缀隔离比对，
  /// 确保单目录新增追番集数/分卷必被精准感知，同时已归并的无变更子目录亦能零请求快跳。
  static bool _canFastSkipUnchangedMatchedWork({
    required Set<String> unmappedVideoIds,
    required bool bangumiAvailable,
    required Work existing,
    required GroupedWorkFolder folder,
    required List<MediaVariant> existingUnlockedVariants,
    BangumiTmdbIndex? mappingIndex,
  }) {
    if (existingUnlockedVariants.isEmpty) {
      return false;
    }
    if (_needsTmdbUpgradeFromBangumiOnly(existing, mappingIndex)) {
      return false;
    }
    var scopedExisting = existingUnlockedVariants;
    if (existingUnlockedVariants.length > folder.variants.length) {
      // 归并后的多目录/多拆簇作品按当前物理根目录前缀切片比对：
      // 同一物理根目录下若存在其他兄弟拆簇，其变体已隶属各自独立 workId，不会混入当前 existing 的变体集。
      final rawRoot = (folder.physicalRootFolder ?? folder.folderRelativePath).trim().replaceAll('\\', '/');
      if (rawRoot.isNotEmpty) {
        final prefix = '$rawRoot/';
        final inFolder = existingUnlockedVariants
            .where((v) => v.relativePath.replaceAll('\\', '/').startsWith(prefix))
            .toList(growable: false);
        if (inFolder.length == folder.variants.length) {
          scopedExisting = inFolder;
        }
      }
    }
    if (scopedExisting.length != folder.variants.length) {
      return false;
    }
    if (unmappedVideoIds.isNotEmpty && scopedExisting.any((file) => unmappedVideoIds.contains(file.id))) {
      return false;
    }
    if (bangumiAvailable &&
        !existing.isManualLocked &&
        !existing.metadataLocked &&
        (folder.explicitBangumiId ?? 0) > 0 &&
        folder.explicitBangumiId != existing.bangumiId) {
      return false;
    }
    if (folder.explicitTmdbId != null && folder.explicitTmdbId != existing.tmdbId) {
      return false;
    }
    if (existing.tmdbId != null &&
        existing.tmdbMediaType == TmdbMediaType.tv &&
        existing.matchedSeason == null &&
        folder.seasonHint != null) {
      return false;
    }
    if ((existing.posterPath == null || existing.posterPath!.trim().isEmpty) &&
        folder.localPosterPath != null &&
        folder.localPosterPath!.trim().isNotEmpty) {
      return false;
    }

    final existingSigs = {for (final v in scopedExisting) _fileSignature(v)};
    if (existingSigs.length != scopedExisting.length) {
      return false;
    }
    for (final v in folder.variants) {
      if (!existingSigs.contains(_fileSignature(v))) {
        return false;
      }
    }
    return true;
  }

  Set<int> _extractReferencedSeasons(GroupedWorkFolder folder) => rules.referencedSeasonsToFetch(folder);

  /// 恢复所选字段前只读取原有绑定，避免一次恢复触发全量重匹配、换季或拆分。
  Future<Work?> resetWorkFieldsToAuto(String workId, Set<WorkResetField> fields, {Work? expectedArtwork}) async {
    final old = await _repository.findWorkById(workId);
    if (expectedArtwork != null) {
      WorkResetField.verifyArtwork(expectedArtwork, old, fields);
    }
    if (old == null || fields.isEmpty) return old;
    final binding = await ManualWorkBinding.capture(_repository, old);
    final reset = WorkAutoReset(binding, Set.unmodifiable(fields));
    final tmdbId = old.tmdbId;
    final mediaType = old.tmdbMediaType;
    final hasTmdb = tmdbId != null && mediaType != null;
    final detail = hasTmdb
        ? await _tmdbService.getWorkDetail(tmdbId, mediaType, priority: RequestPriority.interactive)
        : null;
    if (hasTmdb && detail == null) {
      throw StateError('无法获取 TMDB 条目详情，已保留手动设置');
    }

    final folders = detail != null && (reset.mappings || reset.metadata)
        ? await binding.groupedFolders(_computeWorker)
        : const <GroupedWorkFolder>[];
    final season = old.matchedSeason;
    final seasons = <int>{?season};
    if (reset.mappings && detail != null) {
      for (final folder in folders) {
        seasons.addAll(rules.referencedSeasonsToFetch(folder, matchedSeason: season, detail: detail));
        if (detail.seasons.isNotEmpty) {
          seasons.addAll(
            EpisodeRemapper.buildPlan(
              folder: folder,
              tmdbSeasons: detail.seasons,
              matchedSeason: season,
            ).referencedSeasons,
          );
        }
      }
    }
    final bundle = hasTmdb && mediaType == TmdbMediaType.tv && seasons.isNotEmpty
        ? await _interactiveCandidateFetcher.fetchSeasonBundle(tmdbId, mediaType, seasons)
        : null;
    if (bundle != null &&
        seasons.any(
          (number) =>
              (number == season || detail!.seasons.any((s) => s.seasonNumber == number && s.episodeCount > 0)) &&
              !bundle.seasonDetails.containsKey(number),
        )) {
      throw StateError('未取得所需季度资料，已保留手动设置');
    }

    final subjectId = old.bangumiId;
    final subject = reset.needsSubject && subjectId != null
        ? await _bangumiService?.getSubjectDetail(subjectId, priority: RequestPriority.interactive)
        : null;
    final seasonDetail = bundle?.seasonDetails[season];
    final next = await reset.prepare(
      selectTextlessVariant: _selectTextlessVariant,
      enricher: _artworkEnricher,
      mappingIndex: _mappingIndex,
      detail: detail,
      season: seasonDetail,
      subject: subject,
      folder: folders.length == 1 ? folders.single : null,
    );

    final tmdbEpisodes = bundle?.episodes ?? const <TmdbEpisodeDetail>[];
    final bgmEpisodes =
        reset.mappings && subjectId != null && folders.isNotEmpty && (season == 0 || tmdbEpisodes.isEmpty)
        ? await _interactiveCandidateFetcher.fetchBangumiEpisodes(subjectId, type: null)
        : const <BangumiEpisodeEntry>[];
    final stale = <String>[];
    await binding.commitMappingUpdate(
      next,
      clearCandidates: false,
      prepare: (edit, current) async {
        if (!reset.mappings) return;
        if (detail != null) {
          await _syncBoundFolders(
            edit: edit,
            work: next,
            folders: folders,
            current: current,
            stale: stale,
            detail: detail,
            matchedSeason: season,
            seasonName: seasonDetail?.name,
            tmdbEpisodes: tmdbEpisodes,
            bangumiEpisodes: bgmEpisodes,
            resetManualLocks: true,
          );
        }
        for (final v in current) {
          if (v.mappingLocked && !edit.files.containsKey(v.id)) {
            edit.assign(v, v.copyWith(mappingLocked: false));
          }
        }
      },
    );
    if (stale.isNotEmpty) {
      await _persister.deleteSupersededStills(workId, stale);
    }
    if (old.title != next.title) {
      await renameCommittedWorkPhotos(
        _photosStorage?.renameWorkFolderIfNeeded,
        workId,
        next.title,
        diagnosticLog: _diagnosticLog,
      );
    }
    return next;
  }

  /// 人工纠错或元数据刷新：重绑定或刷新指定 TMDB 条目（同步刷新已绑定的 Bangumi 与 Fanart.tv 等已用源，未显式重置时严格保护已锁定字段与文件映射）。
  Future<Work> rebindWorkToTmdb(
    String workId,
    int tmdbId,
    TmdbMediaType mediaType, {
    Work? expectedWork,
    bool requireReviewCandidate = false,
    bool resetManualLocks = false,
    bool markManualLocked = true,
    bool clearManualLockIfNoFieldLock = false,
    int? matchedSeasonOverride,
    bool forceRefreshArtwork = false,
    WorkRescrapeProgressListener? onProgress,
  }) => ScrapeRequestScope.refresh(() async {
    final binding = await ManualWorkBinding.begin(
      _repository,
      workId,
      expected: expectedWork,
      reviewTarget: requireReviewCandidate ? (tmdbId: tmdbId, mediaType: mediaType) : null,
    );
    return _rebindCapturedWork(
      binding,
      tmdbId,
      mediaType,
      resetManualLocks: resetManualLocks,
      markManualLocked: markManualLocked,
      clearManualLockIfNoFieldLock: clearManualLockIfNoFieldLock,
      matchedSeasonOverride: matchedSeasonOverride,
      forceRefreshArtwork: forceRefreshArtwork,
      onProgress: onProgress,
    );
  });

  Future<Work> _rebindCapturedWork(
    ManualWorkBinding binding,
    int tmdbId,
    TmdbMediaType mediaType, {
    bool resetManualLocks = false,
    bool markManualLocked = true,
    bool clearManualLockIfNoFieldLock = false,
    int? matchedSeasonOverride,
    bool forceRefreshArtwork = false,
    WorkRescrapeProgressListener? onProgress,
  }) async {
    final workId = binding.original.id;
    final existing = binding.original;
    void reportStep(int step, String label, {String? detail}) {
      onProgress?.call(
        WorkRescrapeProgress(workId: workId, stageLabel: label, stepIndex: step, totalSteps: 6, detailText: detail),
      );
    }

    reportStep(2, '正在拉取 TMDB 与 Bangumi 详情...');
    final detail = await _tmdbService.getWorkDetail(tmdbId, mediaType, priority: RequestPriority.interactive);
    if (detail == null) {
      throw StateError('无法获取 TMDB 条目详情: $tmdbId');
    }

    final folders = await binding.groupedFolders(_computeWorker);
    final targetFolder = await _selectBindingFolder(binding);

    // 同一 TMDB 条目交互刷新或由无背景孤岛电影升级母剧特别篇时，直接拉取已绑定 Bangumi 最新详情以同步最新评分、简介、封面与标题。
    // 只有显式允许且没有独立字段锁时才释放人工绑定。写入校验仍使用原始快照。
    final mergeBase = clearManualLockIfNoFieldLock && !existing.hasFieldLock
        ? existing.copyWith(isManualLocked: false)
        : existing;
    final nextManualLocked = markManualLocked || mergeBase.isManualLocked;
    final changedTmdb = existing.conflictsWithTmdb(tmdbId, mediaType);
    final fallbackYear = changedTmdb ? null : existing.year;
    final fallbackSeason = changedTmdb ? null : existing.matchedSeason;
    final upgradeToSpecial =
        !resetManualLocks &&
        existing.tmdbMediaType == TmdbMediaType.movie &&
        mediaType == TmdbMediaType.tv &&
        matchedSeasonOverride == 0;
    final sameTmdbRefresh = existing.tmdbId == tmdbId && existing.tmdbMediaType == mediaType && !resetManualLocks;
    final preserveExistingBangumi = sameTmdbRefresh || upgradeToSpecial;
    BangumiSubjectCandidate? existingBgmDetail;
    if (_bangumiService != null && existing.bangumiId != null && preserveExistingBangumi) {
      try {
        existingBgmDetail = await _bangumiService.getSubjectDetail(
          existing.bangumiId!,
          priority: RequestPriority.interactive,
        );
      } catch (error) {
        developer.log('刷新既有 Bangumi 详情失败，回退常规候选匹配', name: 'konata.scrape_orchestrator', error: error);
      }
    }

    if (targetFolder != null) {
      final searchedBgm = _bangumiService == null
          ? const <BangumiSubjectCandidate>[]
          : await _interactiveCandidateFetcher.fetchBangumiCandidates(
              targetFolder,
              extraQueries: [detail.title, ...detail.aliases.take(2)],
            );
      final bgmById = <int, BangumiSubjectCandidate>{for (final c in searchedBgm) c.id: c};
      if (existingBgmDetail != null) {
        bgmById[existingBgmDetail.id] = existingBgmDetail;
      }
      final bgmRescue = bgmById.values.toList(growable: false);
      final matchDecision = await _computeWorker.evaluateMatch(
        targetFolder,
        [detail],
        bangumiCandidates: bgmRescue,
        mappingIndex: _mappingIndex,
      );
      final matchedSeason =
          matchedSeasonOverride ??
          matchDecision.matchedSeason ??
          targetFolder.seasonHint ??
          rules.fallbackResolveSeason(folder: targetFolder, detail: detail) ??
          fallbackSeason;

      final sameSeason =
          existing.matchedSeason == null || matchedSeason == null || existing.matchedSeason == matchedSeason;
      final effectiveBangumi = (existingBgmDetail != null && (upgradeToSpecial || sameSeason))
          ? (matchDecision.bestBangumi?.subject.id == existingBgmDetail.id
                ? ScoredBangumiCandidate(
                    subject: existingBgmDetail,
                    score: matchDecision.bestBangumi!.score,
                    reasons: matchDecision.bestBangumi!.reasons,
                  )
                : ScoredBangumiCandidate(
                    subject: existingBgmDetail,
                    score: 100.0,
                    reasons: const ['existing_bangumi_refresh'],
                  ))
          : matchDecision.bestBangumi;

      // 交互重抓/刷新 Season 0 多部独立 1 话特别篇合集（如加速世界 EX1+EX2）时，原地拆分为独立作品。
      if (matchedSeason == 0 &&
          detail.mediaType == TmdbMediaType.tv &&
          effectiveBangumi != null &&
          _bangumiService != null &&
          folders.length == 1 &&
          targetFolder.variants.isNotEmpty) {
        final splitSlices = await SeasonZeroWorkSplitter.tryPlanSplit(
          sourceId: targetFolder.variants.first.sourceId,
          primaryWorkId: existing.id,
          folder: targetFolder,
          detail: detail,
          matchedSeason: 0,
          bangumiCandidate: effectiveBangumi,
          bangumiService: _bangumiService,
          knownBangumiCandidates: bgmRescue,
          mappingIndex: _mappingIndex,
          relationCache: _bangumiRelationCache,
          existingWorkIdByBangumiId: {if ((existing.bangumiId ?? 0) > 0) existing.bangumiId!: existing.id},
          priority: RequestPriority.interactive,
        );
        if (splitSlices != null && splitSlices.length >= 2) {
          reportStep(3, '正在拉取特别篇分集清单与剧照...', detail: '识别到 ${splitSlices.length} 部独立特别篇');
          // 只允许拆分明确属于本次交互的文件。目标 ID 已有其他内容时不得直接覆盖。
          final bindings = <String, ManualWorkBinding>{existing.id: binding};
          if (!splitSlices.any((slice) => slice.workId == existing.id)) {
            throw ScrapeWorkConflict(existing.id);
          }
          for (final slice in splitSlices) {
            if (slice.workId == existing.id) continue;
            if (!resetManualLocks && slice.folder.variants.any(binding.protectedFile)) {
              throw ScrapeWorkConflict.protectedFile(existing.id);
            }
            final other = await _repository.findWorkById(slice.workId);
            if (other == null) continue;
            if (other.bangumiId != slice.bangumiCandidate.subject.id ||
                other.tmdbId != detail.tmdbId ||
                other.tmdbMediaType != detail.mediaType ||
                other.matchedSeason != 0 ||
                other.isManualLocked ||
                other.hasFieldLock) {
              throw ScrapeWorkConflict(other.id);
            }
            bindings[other.id] = await ManualWorkBinding.capture(_repository, other);
          }
          final bundle = await _interactiveCandidateFetcher.fetchSeasonBundle(detail.tmdbId, detail.mediaType, const {
            0,
          });
          final seasonDetail = bundle.seasonDetails[0];
          // 拆分规划最多四部。请求仍由原有的网络调度器限流，不在事务中等待网络。
          reportStep(4, '正在获取独立特别篇的剧照和分集...');
          final plans = await Future.wait(
            splitSlices.map((slice) async {
              final sliceExisting = bindings[slice.workId]?.original;
              final (sliceEnrich, sliceBgmEpisodes) = await _joinMetadata(
                _artworkEnricher.enrichTmdbDetail(
                  detail: detail,
                  seasonDetail: seasonDetail,
                  matchedSeason: 0,
                  bangumiCandidate: slice.bangumiCandidate,
                  priority: RequestPriority.interactive,
                  forceRefresh: forceRefreshArtwork,
                ),
                _interactiveCandidateFetcher.fetchBangumiEpisodesForSeasonZero(
                  slice.bangumiCandidate.subject.id,
                  expectedMainCount: 1,
                  subjectHint: slice.bangumiCandidate.subject,
                  relationCache: _bangumiRelationCache,
                ),
              );
              final sliceBuilt = ScrapeWorkPersister.buildMatchedWork(
                id: slice.workId,
                detail: detail,
                folder: slice.folder,
                matchedSeason: 0,
                seasonDetail: seasonDetail,
                bangumiCandidate: slice.bangumiCandidate,
                tvdbIdOverride: sliceEnrich.tvdbId,
                fanartPosterOverride: sliceEnrich.posterOverride,
                fanartPosterFallback: sliceEnrich.posterFallback,
                fanartBackdropOverride: sliceEnrich.backdropOverride,
                fanartPortraitBackdropOverride: sliceEnrich.portraitBackdropOverride,
                fanartLogoOverride: sliceEnrich.logoOverride,
                fallbackYear: slice.bangumiCandidate.subject.year ?? fallbackYear,
                folderTmdbHint: tmdbId,
                isManualLocked: slice.workId == existing.id ? nextManualLocked : false,
                logoNegativeMask: sliceEnrich.logoNegativeMask,
              );
              final sliceUpdated = ScrapeWorkPersister.mergeWorkWithLocks(
                existing: slice.workId == existing.id ? mergeBase : sliceExisting,
                candidate: sliceBuilt,
                resetManualLocks: resetManualLocks && slice.workId == existing.id,
              );
              if (sliceUpdated.bangumiId != slice.bangumiCandidate.subject.id) {
                throw ScrapeWorkConflict(sliceUpdated.id);
              }
              return _PreparedFolderWrite(
                work: sliceUpdated,
                expected: sliceExisting,
                folder: slice.folder,
                tmdbEpisodes: bundle.episodes,
                bangumiEpisodes: sliceBgmEpisodes,
                seasonName: seasonDetail?.name,
                resetManualLocks: resetManualLocks && slice.workId == existing.id,
              );
            }),
          );
          reportStep(5, '正在保存特别篇与文件关联...');
          await _commitPreparedFolders(
            plans,
            bindings: bindings.values,
            cleanupWorkIds: {existing.id},
            clearCandidates: true,
          );
          final focusWorkIds = {for (final plan in plans) plan.work.id};
          final focusBangumiIds = {for (final plan in plans) plan.work.bangumiId!};
          final primaryUpdated = plans.singleWhere((p) => p.work.id == existing.id).work;
          if (detail.collectionId != null && detail.collectionId! > 0) {
            _tmdbCollectionIdByTmdbId[detail.tmdbId] = detail.collectionId!;
          }
          reportStep(6, '正在整理系列归组与刷新缓存...');
          await SeriesAutoLinker.reconcileAll(
            repository: _repository,
            bangumiService: _bangumiService,
            tmdbService: _tmdbService,
            tmdbCollectionIdByTmdbId: _tmdbCollectionIdByTmdbId,
            focusBangumiIds: focusBangumiIds,
            focusWorkIds: focusWorkIds,
            relationCache: _bangumiRelationCache,
          );
          return (await _repository.findWorkById(workId)) ?? primaryUpdated;
        }
      }
      final preRemap = (detail.mediaType == TmdbMediaType.tv && detail.seasons.isNotEmpty)
          ? EpisodeRemapper.buildPlan(folder: targetFolder, tmdbSeasons: detail.seasons, matchedSeason: matchedSeason)
          : null;
      final seasonsToFetch = <int>{
        ...rules.referencedSeasonsToFetch(targetFolder, matchedSeason: matchedSeason, detail: detail),
        if (preRemap != null) ...preRemap.referencedSeasons,
        for (final other in folders)
          if (!identical(other, targetFolder))
            ...rules.referencedSeasonsToFetch(other, matchedSeason: matchedSeason, detail: detail),
        ...binding.seasons,
      };
      reportStep(3, '正在拉取分集清单与官方剧照...');
      final bundle = await _interactiveCandidateFetcher.fetchSeasonBundle(
        detail.tmdbId,
        detail.mediaType,
        seasonsToFetch,
      );
      final seasonDetail = matchedSeason != null ? bundle.seasonDetails[matchedSeason] : null;

      reportStep(4, '正在获取高清封面与透明标题...');
      final fanartEnrich = await _artworkEnricher.enrichTmdbDetail(
        detail: detail,
        seasonDetail: seasonDetail,
        matchedSeason: matchedSeason,
        bangumiCandidate: effectiveBangumi,
        priority: RequestPriority.interactive,
        forceRefresh: forceRefreshArtwork,
      );

      final built = ScrapeWorkPersister.buildMatchedWork(
        id: existing.id,
        detail: detail,
        folder: targetFolder,
        matchedSeason: matchedSeason,
        seasonDetail: seasonDetail,
        bangumiCandidate: effectiveBangumi,
        tvdbIdOverride: fanartEnrich.tvdbId,
        fanartPosterOverride: fanartEnrich.posterOverride,
        fanartPosterFallback: fanartEnrich.posterFallback,
        fanartBackdropOverride: fanartEnrich.backdropOverride,
        fanartPortraitBackdropOverride: fanartEnrich.portraitBackdropOverride,
        fanartLogoOverride: fanartEnrich.logoOverride,
        fallbackYear: fallbackYear,
        folderTmdbHint: tmdbId,
        isManualLocked: nextManualLocked,
        logoNegativeMask: fanartEnrich.logoNegativeMask,
      );
      var updated = ScrapeWorkPersister.mergeWorkWithLocks(
        existing: mergeBase,
        candidate: built,
        preserveBangumiBinding: upgradeToSpecial,
        resetManualLocks: resetManualLocks,
      );
      if (_bangumiService != null &&
          updated.bangumiId != null &&
          (updated.bangumiScore == null || updated.bangumiScore! <= 0)) {
        try {
          final bgmDetail = await _bangumiService.getSubjectDetail(
            updated.bangumiId!,
            priority: RequestPriority.interactive,
          );
          if (bgmDetail != null && bgmDetail.score != null && bgmDetail.score! > 0) {
            updated = updated.copyWith(
              bangumiScore: bgmDetail.score,
              bangumiPosterPath: updated.bangumiPosterPath ?? bgmDetail.posterUrl,
            );
          }
        } catch (error) {
          // Bangumi 评分补全失败不阻断 TMDB 重绑定流程。
          developer.log('可恢复异常已记录', name: 'konata.scrape_orchestrator', error: error);
        }
      }
      final effectiveBgmId = updated.bangumiId;
      final needBgmEpisodes =
          effectiveBgmId != null &&
          EpisodeRemapper.shouldFetchBangumiEpisodes(
            matchedSeason: matchedSeason,
            tmdbEpisodes: bundle.episodes,
            preRemap: preRemap,
          );
      final expectedMainCount = targetFolder.mainEpisodeNumbers.toSet().length;
      final bgmEpisodes = needBgmEpisodes
          ? (matchedSeason == 0
                ? await _interactiveCandidateFetcher.fetchBangumiEpisodesForSeasonZero(
                    effectiveBgmId,
                    expectedMainCount: expectedMainCount > 0 ? expectedMainCount : 1,
                    subjectHint: effectiveBangumi?.subject,
                    relationCache: _bangumiRelationCache,
                  )
                : await _interactiveCandidateFetcher.fetchBangumiEpisodes(effectiveBgmId, type: null))
          : const <BangumiEpisodeEntry>[];
      reportStep(5, '正在同步剧集与多版本映射...');
      final deferredStills = <String>[];
      await binding.commitMappingUpdate(
        updated,
        prepare: (edit, current) => _syncBoundFolders(
          edit: edit,
          work: updated,
          folders: folders,
          current: current,
          stale: deferredStills,
          detail: detail,
          matchedSeason: matchedSeason,
          seasonName: seasonDetail?.name,
          tmdbEpisodes: bundle.episodes,
          bangumiEpisodes: bgmEpisodes,
          resetManualLocks: resetManualLocks,
        ),
      );
      if (deferredStills.isNotEmpty) {
        await _persister.deleteSupersededStills(workId, deferredStills);
      }
      await renameCommittedWorkPhotos(
        _photosStorage?.renameWorkFolderIfNeeded,
        updated.id,
        updated.title,
        diagnosticLog: _diagnosticLog,
      );
      if (detail.collectionId != null && detail.collectionId! > 0) {
        _tmdbCollectionIdByTmdbId[detail.tmdbId] = detail.collectionId!;
      }
      reportStep(6, '正在整理系列归组与刷新缓存...');
      await SeriesAutoLinker.reconcileAll(
        repository: _repository,
        bangumiService: _bangumiService,
        tmdbService: _tmdbService,
        tmdbCollectionIdByTmdbId: _tmdbCollectionIdByTmdbId,
        focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
        focusWorkIds: {updated.id},
        relationCache: _bangumiRelationCache,
      );
      return _readReboundWork(updated);
    }

    final fallbackBgmCandidate = existingBgmDetail == null
        ? null
        : ScoredBangumiCandidate(subject: existingBgmDetail, score: 100.0, reasons: const ['existing_bangumi_refresh']);
    final fanartFallback = await _artworkEnricher.enrichTmdbDetail(
      detail: detail,
      seasonDetail: null,
      matchedSeason: matchedSeasonOverride ?? fallbackSeason,
      bangumiCandidate: fallbackBgmCandidate,
      priority: RequestPriority.interactive,
      forceRefresh: forceRefreshArtwork,
    );
    final builtFallback = ScrapeWorkPersister.buildMatchedWork(
      id: existing.id,
      detail: detail,
      matchedSeason: matchedSeasonOverride ?? fallbackSeason,
      bangumiCandidate: fallbackBgmCandidate,
      tvdbIdOverride: fanartFallback.tvdbId,
      fanartPosterOverride: fanartFallback.posterOverride,
      fanartPosterFallback: fanartFallback.posterFallback,
      fanartBackdropOverride: fanartFallback.backdropOverride,
      fanartPortraitBackdropOverride: fanartFallback.portraitBackdropOverride,
      fanartLogoOverride: fanartFallback.logoOverride,
      fallbackYear: fallbackYear,
      folderTmdbHint: tmdbId,
      isManualLocked: nextManualLocked,
      logoNegativeMask: fanartFallback.logoNegativeMask,
    );
    final updated = ScrapeWorkPersister.mergeWorkWithLocks(
      existing: mergeBase,
      candidate: builtFallback,
      preserveBangumiBinding: upgradeToSpecial,
      resetManualLocks: resetManualLocks,
    );
    await binding.commit(updated);
    await renameCommittedWorkPhotos(
      _photosStorage?.renameWorkFolderIfNeeded,
      updated.id,
      updated.title,
      diagnosticLog: _diagnosticLog,
    );
    if (detail.collectionId != null && detail.collectionId! > 0) {
      _tmdbCollectionIdByTmdbId[detail.tmdbId] = detail.collectionId!;
    }
    await SeriesAutoLinker.reconcileAll(
      repository: _repository,
      bangumiService: _bangumiService,
      tmdbService: _tmdbService,
      tmdbCollectionIdByTmdbId: _tmdbCollectionIdByTmdbId,
      focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
      focusWorkIds: {updated.id},
      relationCache: _bangumiRelationCache,
    );
    return _readReboundWork(updated);
  }

  Future<Work> _readReboundWork(Work saved) async {
    // 系列归组和图片修复可能更新同一行，后续自动补图要使用实际落库的版本。
    final current = await _repository.findWorkById(saved.id);
    if (current == null ||
        current.tmdbId != saved.tmdbId ||
        current.tmdbMediaType != saved.tmdbMediaType ||
        current.bangumiId != saved.bangumiId ||
        current.matchedSeason != saved.matchedSeason) {
      throw ScrapeWorkConflict(saved.id);
    }
    return current;
  }

  /// 为已绑定 TMDB 的 TV 剧集静默补拉缺失的官方单集剧照与单集标题（严防扫描期单季超时后永久误落入本地抽帧）。
  Future<void> _backfillMissingTmdbEpisodeStills(Work work) async {
    final tmdbId = work.tmdbId;
    if (tmdbId == null || tmdbId <= 0 || work.tmdbMediaType != TmdbMediaType.tv || work.matchedSeason == 0) {
      return;
    }
    final episodes = await _repository.getEpisodesByWork(work.id);
    if (episodes.isEmpty) return;

    final missingSeasons = <int>{};
    for (final ep in episodes) {
      if (ep.category != EpisodeCategory.main) continue;
      if (ep.episodeNumber == null || ep.episodeNumber! <= 0) continue;
      final targetSeason = ep.seasonNumber > 0
          ? ep.seasonNumber
          : (work.matchedSeason != null && work.matchedSeason! > 0 ? work.matchedSeason! : 0);
      if (targetSeason <= 0) continue;
      final still = ep.stillPath?.trim() ?? '';
      final needsStill = still.isEmpty || ScrapeWorkPersister.isAutoExtractedLocalStillPath(still);
      final needsTitle = EpisodeTitleFormatter.isGenericEpisodePlaceholder(ep.title ?? '');
      if (needsStill || needsTitle) {
        missingSeasons.add(targetSeason);
      }
    }
    if (missingSeasons.isEmpty) return;

    final bundle = await _candidateFetcher.fetchSeasonBundle(tmdbId, TmdbMediaType.tv, missingSeasons);
    if (bundle.episodes.isEmpty) return;

    final tmdbByKey = <String, TmdbEpisodeDetail>{
      for (final e in bundle.episodes) '${e.seasonNumber}:${e.episodeNumber}': e,
    };
    final before = {for (final ep in episodes) ep.id: ep};
    final staleAutoStills = <String>{};
    await _repository.runInTransaction(() async {
      final current = await _repository.findWorkById(work.id);
      if (current == null ||
          current.tmdbId != tmdbId ||
          current.tmdbMediaType != work.tmdbMediaType ||
          current.matchedSeason != work.matchedSeason ||
          current.bangumiId != work.bangumiId) {
        throw ScrapeWorkConflict(work.id);
      }
      // 只对请求前后仍在原集号的正片补空字段，保留期间编辑的标题、简介与剧照。
      final toUpsert = <Episode>[];
      for (final ep in await _repository.getEpisodesByWork(work.id)) {
        final old = before[ep.id];
        if (old == null ||
            old.category != EpisodeCategory.main ||
            ep.category != EpisodeCategory.main ||
            ep.episodeNumber == null ||
            ep.episodeNumber! <= 0 ||
            ep.seasonNumber != old.seasonNumber ||
            ep.episodeNumber != old.episodeNumber ||
            ep.episodeNumberEnd != old.episodeNumberEnd) {
          continue;
        }
        final lookupSeason = ep.seasonNumber > 0
            ? ep.seasonNumber
            : (work.matchedSeason != null && work.matchedSeason! > 0 ? work.matchedSeason! : 0);
        if (lookupSeason <= 0) continue;
        final tmdbEp = tmdbByKey['$lookupSeason:${ep.episodeNumber}'];
        if (tmdbEp == null) continue;

        final currentStill = ep.stillPath?.trim() ?? '';
        final tmdbStill = tmdbEp.stillPath?.trim() ?? '';
        final upgradeStill =
            tmdbStill.isNotEmpty &&
            (currentStill.isEmpty || ScrapeWorkPersister.isAutoExtractedLocalStillPath(currentStill));
        final tmdbTitle = tmdbEp.title.trim();
        final upgradeTitle = tmdbTitle.isNotEmpty && EpisodeTitleFormatter.isGenericEpisodePlaceholder(ep.title ?? '');
        final tmdbOverview = tmdbEp.overview?.trim() ?? '';
        final upgradeOverview = tmdbOverview.isNotEmpty && (ep.overview?.trim().isEmpty ?? true);
        if (!upgradeStill && !upgradeTitle && !upgradeOverview) continue;

        if (upgradeStill &&
            currentStill.isNotEmpty &&
            ScrapeWorkPersister.isAutoExtractedLocalStillPath(currentStill)) {
          staleAutoStills.add(currentStill);
        }
        toUpsert.add(
          ep.copyWith(
            stillPath: upgradeStill ? tmdbStill : ep.stillPath,
            title: upgradeTitle ? tmdbTitle : ep.title,
            overview: upgradeOverview ? tmdbOverview : ep.overview,
          ),
        );
      }
      if (toUpsert.isNotEmpty) await _repository.upsertEpisodesBatch(toUpsert);
    });
    if (staleAutoStills.isNotEmpty) {
      await _persister.deleteSupersededStills(work.id, staleAutoStills);
    }
  }

  /// 详情页进入自动补全或点击重新抓取：为缺 `tmdbId`、`logoPath` 或无字横版背景的条目自动补绑并回填。
  Future<Work?> autoBindOrBackfillWorkTmdb(
    String workId, {
    bool interactive = false,
    WorkRescrapeProgressListener? onProgress,
  }) {
    Future<Work?> run() => _refreshBoundWork(workId, interactive, onProgress);
    return interactive ? ScrapeRequestScope.refresh(run) : run();
  }

  Future<Work?> _refreshBoundWork(String workId, bool interactive, WorkRescrapeProgressListener? onProgress) async {
    await ReleaseGroups.prepare();
    void reportStep(int step, String label, {String? detail}) {
      onProgress?.call(
        WorkRescrapeProgress(workId: workId, stageLabel: label, stepIndex: step, totalSteps: 6, detailText: detail),
      );
    }

    final existing = await _repository.findWorkById(workId);
    if (existing == null) return null;

    if (existing.tmdbId != null && existing.tmdbMediaType != null) {
      if (interactive) {
        final binding = await ManualWorkBinding.capture(_repository, existing);
        // 已绑定到缺横版背景图的电影条目且存在 Bangumi ID 时，交互重新抓取先尝试重评：
        // 若可升级回带横版背景的母剧 TV 特别篇（Season 0，如《少女福尔摩斯 派对之夜》），自动原位纠偏并清除历史误加锁。
        var targetTmdbId = existing.tmdbId!;
        var targetMediaType = existing.tmdbMediaType!;
        var upgradedFromOrphanMovie = false;
        if (!existing.metadataLocked &&
            existing.tmdbMediaType == TmdbMediaType.movie &&
            (existing.backdropPath?.trim().isEmpty ?? true) &&
            existing.bangumiId != null) {
          reportStep(1, '正在复核作品匹配关系...');
          try {
            final folder = await _selectBindingFolder(binding);
            if (folder != null && folder.explicitTmdbId == null) {
              final resolved = await _interactiveMatchResolver.resolve(folder);
              final best = resolved.decision.best;
              if (resolved.decision.level == MatchLevel.autoBind &&
                  best != null &&
                  best.detail.mediaType == TmdbMediaType.tv &&
                  resolved.decision.matchedSeason == 0 &&
                  (best.detail.backdropPath?.trim().isNotEmpty ?? false)) {
                targetTmdbId = best.detail.tmdbId;
                targetMediaType = TmdbMediaType.tv;
                upgradedFromOrphanMovie = true;
              }
            }
          } catch (error) {
            developer.log('交互重抓检查孤岛电影升级母剧特别篇失败，回退常规刷新', name: 'konata.scrape_orchestrator', error: error);
          }
        }

        Work? rebound;
        Object? tmdbError;
        try {
          rebound = await _rebindCapturedWork(
            binding,
            targetTmdbId,
            targetMediaType,
            markManualLocked: false,
            clearManualLockIfNoFieldLock: upgradedFromOrphanMovie,
            matchedSeasonOverride: upgradedFromOrphanMovie ? 0 : null,
            forceRefreshArtwork: true,
            onProgress: onProgress,
          );
        } on ScrapeWorkConflict {
          rethrow;
        } catch (error) {
          tmdbError = error;
          developer.log(
            '交互刷新 TMDB 失败，尝试继续刷新 Bangumi 与 Fanart.tv 等已用源',
            name: 'konata.scrape_orchestrator',
            error: error,
          );
        }
        if (rebound == null) {
          BangumiSubjectCandidate? refreshedBgm;
          if (_bangumiService != null && existing.bangumiId != null) {
            try {
              refreshedBgm = await _bangumiService.getSubjectDetail(
                existing.bangumiId!,
                priority: RequestPriority.interactive,
              );
            } catch (error) {
              developer.log('回退刷新 Bangumi 详情失败', name: 'konata.scrape_orchestrator', error: error);
            }
          }
          final hasFallbackSource =
              refreshedBgm != null ||
              existing.tvdbId != null ||
              ScrapeArtworkEnricher.lookupOfflineTvdbId(
                    mappingIndex: _mappingIndex,
                    bangumiId: existing.bangumiId,
                    tmdbId: existing.tmdbId,
                    mediaType: existing.tmdbMediaType,
                  ) !=
                  null ||
              (_fanartService?.isConfigured ?? false);
          if (!hasFallbackSource && tmdbError != null) {
            Error.throwWithStackTrace(tmdbError, StackTrace.current);
          }
          final fallbackFolder = await _selectBindingFolder(binding);
          return _refreshNonTmdbWork(
            existing,
            bgmSubject: refreshedBgm,
            binding: binding,
            folder: fallbackFolder,
            interactive: true,
            onProgress: onProgress,
          );
        }
        final hasSeasonMismatchLogo = ClearLogoRanker.isKnownSeasonMismatchLogo(
          filePath: rebound.logoPath,
          matchedSeason: rebound.matchedSeason,
          tmdbId: rebound.tmdbId,
          tvdbId: rebound.tvdbId,
          mediaType: rebound.tmdbMediaType,
        );
        final needsInteractiveLogoOrArt =
            _clearLogoResolver != null &&
            ((!rebound.logoLocked &&
                    (rebound.logoPath == null ||
                        rebound.logoPath!.trim().isEmpty ||
                        rebound.logoPath!.trim().startsWith('/') ||
                        hasSeasonMismatchLogo)) ||
                (!rebound.backdropLocked && (rebound.backdropPath == null || rebound.backdropPath!.trim().isEmpty)) ||
                (!rebound.posterLocked && (rebound.posterPath == null || rebound.posterPath!.trim().isEmpty)));
        if (needsInteractiveLogoOrArt) {
          reportStep(6, '正在核验透明标题与高清背景...');
          final outcome = await _clearLogoResolver.resolveForWork(
            rebound,
            forceRefresh: true,
            allowUpgradeExisting: true,
            upgradeBackdropIfSuboptimal: true,
            fillPosterIfMissing: true,
            priority: RequestPriority.interactive,
          );
          final nextLogo = rebound.logoLocked ? rebound.logoPath : (outcome.logoPath ?? rebound.logoPath);
          final nextBackdrop = rebound.backdropLocked
              ? rebound.backdropPath
              : (outcome.upgradedBackdropPath ?? rebound.backdropPath);
          final nextPoster = rebound.posterLocked
              ? rebound.posterPath
              : ((rebound.posterPath == null || rebound.posterPath!.trim().isEmpty)
                    ? (outcome.fallbackPosterPath ?? rebound.posterPath)
                    : rebound.posterPath);
          final clearNeg = nextLogo != null && nextLogo.trim().isNotEmpty && outcome.negativeMask == 0;
          final beforeArtwork = rebound;
          rebound = rebound.copyWith(
            logoPath: nextLogo,
            backdropPath: nextBackdrop,
            posterPath: nextPoster,
            tvdbId: outcome.resolvedTvdbId ?? rebound.tvdbId,
            clearLogoNegative: clearNeg,
            logoNegativeUntil: outcome.negativeUntil,
            logoNegativeMask: outcome.negativeMask,
          );
          await _repository.upsertWork(rebound, expected: beforeArtwork);
        }
        return rebound;
      }

      final missingLogo = !existing.logoLocked && (existing.logoPath == null || existing.logoPath!.trim().isEmpty);
      final hasSeasonMismatchLogo =
          !existing.logoLocked &&
          ClearLogoRanker.isKnownSeasonMismatchLogo(
            filePath: existing.logoPath,
            matchedSeason: existing.matchedSeason,
            tmdbId: existing.tmdbId,
            tvdbId: existing.tvdbId,
            mediaType: existing.tmdbMediaType,
          );
      final canUpgradeLogo =
          !existing.logoLocked &&
          _clearLogoResolver != null &&
          (hasSeasonMismatchLogo ||
              (existing.logoPath != null &&
                  existing.logoPath!.trim().startsWith('/') &&
                  (existing.logoNegativeMask & ClearLogoNegativeMask.multiSourceUpgraded) == 0));
      final missingBackdrop =
          !existing.backdropLocked && (existing.backdropPath == null || existing.backdropPath!.trim().isEmpty);
      final missingPoster =
          !existing.posterLocked && (existing.posterPath == null || existing.posterPath!.trim().isEmpty);

      // 严守「TMDB 官方分集剧照优先于本地抽帧」：
      // 已绑定 TMDB 的剧集若存在缺失官方剧照或占位集名的正片集（如扫描期季详情瞬时超时所致），
      // 进入详情页时先静默按季补拉 TMDB 官方分集元数据，并自动清理被官方剧照替换的本地抽帧文件。
      if (existing.tmdbMediaType == TmdbMediaType.tv) {
        await _backfillMissingTmdbEpisodeStills(existing);
      }

      if (!missingLogo && !canUpgradeLogo && !missingBackdrop && !missingPoster) {
        return existing;
      }

      TmdbWorkDetail? detail;
      try {
        detail = await _tmdbService.getWorkDetail(
          existing.tmdbId!,
          existing.tmdbMediaType!,
          priority: RequestPriority.background,
          includeImages: true,
        );
      } catch (error) {
        developer.log('后台拉取 TMDB 详情失败，继续尝试 Fanart 艺术图补全', name: 'konata.scrape_orchestrator', error: error);
      }

      if (_clearLogoResolver != null) {
        final outcome = await _clearLogoResolver.resolveForWork(
          existing,
          preloadedTmdbDetail: detail,
          skipTmdb: detail == null,
          allowUpgradeExisting: canUpgradeLogo,
          upgradeBackdropIfSuboptimal: !existing.backdropLocked,
          fillPosterIfMissing: missingPoster,
          priority: RequestPriority.background,
        );
        final nextLogo = existing.logoLocked ? existing.logoPath : (outcome.logoPath ?? existing.logoPath);
        final nextTvdb = outcome.resolvedTvdbId ?? detail?.tvdbId ?? existing.tvdbId;
        final canUpgradeRemoteBackdrop =
            !existing.backdropLocked &&
            (missingBackdrop ||
                (missingLogo &&
                    (existing.backdropPath?.startsWith('/') ?? false) &&
                    ArtworkRefCodec.isKnownRemotePath(existing.backdropPath) &&
                    (detail?.backdropPath?.trim().isNotEmpty ?? false)));
        final nextBackdrop = existing.backdropLocked
            ? existing.backdropPath
            : (outcome.upgradedBackdropPath ??
                  (canUpgradeRemoteBackdrop ? (detail?.backdropPath ?? existing.backdropPath) : existing.backdropPath));
        final detailPosterSuboptimal =
            detail != null &&
            WorkWallEligibility.isTmdbPosterSuboptimal(
              selectedPosterPath: detail.posterPath,
              candidatePosters: detail.candidatePosters,
            );
        final nextPoster = existing.posterLocked
            ? existing.posterPath
            : (missingPoster
                  ? ((detailPosterSuboptimal ? outcome.fallbackPosterPath : null) ??
                        detail?.posterPath ??
                        outcome.fallbackPosterPath ??
                        existing.posterPath)
                  : existing.posterPath);
        final nextNegUntil = outcome.negativeUntil;
        final nextNegMask = outcome.negativeMask;
        final changed =
            nextLogo != existing.logoPath ||
            nextBackdrop != existing.backdropPath ||
            nextPoster != existing.posterPath ||
            nextTvdb != existing.tvdbId ||
            nextNegUntil != existing.logoNegativeUntil ||
            nextNegMask != existing.logoNegativeMask;
        if (!changed) return existing;
        final updated = existing.copyWith(
          logoPath: nextLogo,
          backdropPath: nextBackdrop,
          posterPath: nextPoster,
          tvdbId: nextTvdb,
          clearLogoNegative: nextLogo != null && nextLogo.trim().isNotEmpty && nextNegMask == 0 && nextNegUntil == null,
          logoNegativeUntil: nextNegUntil,
          logoNegativeMask: nextNegMask,
        );
        await _repository.upsertWork(updated, expected: existing);
        if (detail != null) {
          await SeriesAutoLinker.reconcileAll(
            repository: _repository,
            bangumiService: _bangumiService,
            tmdbService: _tmdbService,
            tmdbCollectionIdByTmdbId: _tmdbCollectionIdByTmdbId,
            focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
            focusWorkIds: {updated.id},
            relationCache: _bangumiRelationCache,
          );
        }
        return await _repository.findWorkById(workId) ?? updated;
      }

      if (detail == null) return existing;
      final nextLogo = missingLogo ? (detail.logoPath ?? existing.logoPath) : existing.logoPath;
      final nextTvdb = detail.tvdbId ?? existing.tvdbId;
      final canUpgradeRemoteBackdrop =
          !existing.backdropLocked &&
          (missingBackdrop ||
              (missingLogo &&
                  (existing.backdropPath?.startsWith('/') ?? false) &&
                  ArtworkRefCodec.isKnownRemotePath(existing.backdropPath) &&
                  (detail.backdropPath?.trim().isNotEmpty ?? false)));
      final nextBackdrop = canUpgradeRemoteBackdrop
          ? (detail.backdropPath ?? existing.backdropPath)
          : existing.backdropPath;
      final nextPoster = (!existing.posterLocked && missingPoster)
          ? (detail.posterPath ?? existing.posterPath)
          : existing.posterPath;

      if (nextLogo == existing.logoPath &&
          nextBackdrop == existing.backdropPath &&
          nextPoster == existing.posterPath &&
          nextTvdb == existing.tvdbId) {
        return existing;
      }
      final updated = existing.copyWith(
        logoPath: nextLogo,
        backdropPath: nextBackdrop,
        posterPath: nextPoster,
        tvdbId: nextTvdb,
        clearLogoNegative: nextLogo != null && nextLogo.trim().isNotEmpty,
      );
      await _repository.upsertWork(updated, expected: existing);
      await SeriesAutoLinker.reconcileAll(
        repository: _repository,
        bangumiService: _bangumiService,
        tmdbService: _tmdbService,
        tmdbCollectionIdByTmdbId: _tmdbCollectionIdByTmdbId,
        focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
        focusWorkIds: {updated.id},
        relationCache: _bangumiRelationCache,
      );
      return await _repository.findWorkById(workId) ?? updated;
    }

    if (!interactive && existing.metadataLocked) {
      return _refreshNonTmdbWork(existing, interactive: false);
    }

    final binding = await ManualWorkBinding.capture(_repository, existing);
    final (:folder, :mainEpNums, :extraQueries) = await _bindingSearch(binding);

    final explicitId = existing.folderTmdbHint ?? folder.explicitTmdbId;
    if (_tmdbService.isConfigured && explicitId != null) {
      final explicitFolder = folder.explicitTmdbId != null
          ? folder
          : GroupedWorkFolder(
              folderRelativePath: folder.folderRelativePath,
              folderName: folder.folderName,
              cleanTitle: folder.cleanTitle,
              explicitTmdbId: explicitId,
              explicitMediaType: folder.explicitMediaType,
              year: folder.year ?? existing.year,
              seasonHint: folder.seasonHint ?? existing.matchedSeason,
              mainEpisodeNumbers: folder.mainEpisodeNumbers.isNotEmpty ? folder.mainEpisodeNumbers : mainEpNums,
              isMovieHint: folder.isMovieHint,
              variants: folder.variants,
              titleHints: folder.titleHints,
              extraSearchQueries: extraQueries,
            );
      TmdbWorkDetail? explicitDetail;
      try {
        explicitDetail = await _candidateFetcher.fetchExplicitDetail(explicitFolder);
      } catch (error) {
        developer.log('显式 TMDB 补绑查询失败，回退 Bangumi/Fanart 刷新', name: 'konata.scrape_orchestrator', error: error);
      }
      if (explicitDetail != null) {
        return _rebindCapturedWork(
          binding,
          explicitDetail.tmdbId,
          explicitDetail.mediaType,
          markManualLocked: interactive || existing.isManualLocked,
        );
      }
    }

    final bgmById = <int, BangumiSubjectCandidate>{};
    final boundBgmId = existing.bangumiId;
    final directBgm = boundBgmId != null && !_tmdbService.isConfigured;
    reportStep(2, directBgm ? '正在刷新已绑定的 Bangumi 条目...' : '正在检索 Bangumi 与 TMDB 候选...');
    // 仅刷新已绑番组时不做关键词重搜。分集与详情互不依赖，交互刷新时同时请求。
    final preparedEpisodes = directBgm && interactive && folder.variants.isNotEmpty
        ? _interactiveCandidateFetcher.fetchBangumiEpisodes(boundBgmId, type: null)
        : null;
    if (_bangumiService != null && existing.bangumiId != null) {
      try {
        final bgmDetail = await _bangumiService.getSubjectDetail(
          existing.bangumiId!,
          priority: interactive ? RequestPriority.interactive : RequestPriority.background,
        );
        if (bgmDetail != null) {
          bgmById[bgmDetail.id] = bgmDetail;
        }
      } catch (error) {
        developer.log('可恢复异常已记录', name: 'konata.scrape_orchestrator', error: error);
      }
    }
    if (directBgm) {
      return _refreshNonTmdbWork(
        existing,
        binding: binding,
        bgmSubject: bgmById[boundBgmId],
        folder: folder,
        interactive: interactive,
        preparedEpisodes: preparedEpisodes,
        onProgress: onProgress,
      );
    }
    final searchedBgm = await _candidateFetcher.fetchBangumiCandidates(folder, extraQueries: extraQueries);
    for (final c in searchedBgm) {
      bgmById.putIfAbsent(c.id, () => c);
    }
    final bgmCandidates = bgmById.values.toList(growable: false);
    final bgmEval = await _computeWorker.evaluateBangumiMatch(folder, bgmCandidates);

    var candidates = const <TmdbWorkDetail>[];
    // 已有可信 Bangumi ID（如降级入库的条目）时，先查离线映射直连拉取对应 TMDB 详情入池，避免长副标题关键词搜索漏召回。
    final mappedBgmId = existing.bangumiId ?? bgmEval.best?.subject.id;
    final mappedDetails = <TmdbWorkDetail>[];
    if (mappedBgmId != null && mappedBgmId > 0) {
      final mappedTargets = BangumiTmdbIndex.resolveTargets(mappedBgmId, index: _mappingIndex);
      if (mappedTargets.isNotEmpty) {
        final seenTargetKeys = <String>{};
        final directTargets = <({TmdbMediaType type, int id})>[
          for (final t in mappedTargets)
            if (seenTargetKeys.add(t.key)) (type: t.type, id: t.id),
        ].take(3).toList(growable: false);
        try {
          mappedDetails.addAll(await _candidateFetcher.fetchDetailsByIds(directTargets, includeImages: false));
        } catch (error) {
          developer.log('离线映射直连 TMDB 补绑查询失败，继续关键词检索', name: 'konata.scrape_orchestrator', error: error);
        }
      }
    }
    try {
      candidates = await _candidateFetcher.fetchCandidateDetails(
        folder,
        bangumiCandidate: bgmEval.best,
        extraQueries: extraQueries,
      );
    } catch (error) {
      developer.log('TMDB 候选拉取不可用，继续执行 Bangumi 与 Fanart 补全', name: 'konata.scrape_orchestrator', error: error);
    }
    if (mappedDetails.isNotEmpty) {
      final mergedByKey = <String, TmdbWorkDetail>{
        for (final c in candidates) '${c.mediaType.name}:${c.tmdbId}': c,
        for (final m in mappedDetails) '${m.mediaType.name}:${m.tmdbId}': m,
      };
      candidates = mergedByKey.values.toList(growable: false);
    }
    var decision = await _computeWorker.evaluateMatch(
      folder,
      candidates,
      bangumiCandidates: bgmCandidates,
      mappingIndex: _mappingIndex,
    );

    // 仅补元数据时不混入相似标题的其他番组，已绑定条目缺失时保留本地资料。
    final rescueTarget = boundBgmId != null
        ? bgmById[boundBgmId]
        : decision.bestBangumi?.subject ?? bgmEval.best?.subject;
    if (rescueTarget != null &&
        (decision.best == null || (decision.best!.detail.backdropPath?.trim().isEmpty ?? true))) {
      try {
        final rescued = await _candidateFetcher.rescueTmdbByBangumi(folder, rescueTarget, existingDetails: candidates);
        if (rescued.length > candidates.length) {
          candidates = rescued;
          decision = await _computeWorker.evaluateMatch(
            folder,
            candidates,
            bangumiCandidates: bgmCandidates,
            mappingIndex: _mappingIndex,
          );
        }
      } catch (error) {
        developer.log('TMDB 交叉救回不可用，保留 Bangumi/Fanart 刷新', name: 'konata.scrape_orchestrator', error: error);
      }
    }

    final best = decision.best;
    final allowBind =
        best != null &&
        (decision.level == MatchLevel.autoBind ||
            (existing.bangumiId != null && decision.level != MatchLevel.unmatched) ||
            (interactive && decision.level != MatchLevel.unmatched));
    if (allowBind) {
      return _rebindCapturedWork(
        binding,
        best.detail.tmdbId,
        best.detail.mediaType,
        markManualLocked: interactive || existing.isManualLocked,
        onProgress: onProgress,
      );
    }
    if (existing.bangumiId != null && mappedDetails.length == 1) {
      final mapped = mappedDetails.single;
      return _rebindCapturedWork(
        binding,
        mapped.tmdbId,
        mapped.mediaType,
        markManualLocked: interactive || existing.isManualLocked,
        onProgress: onProgress,
      );
    }

    // 无 TMDB 匹配时仍支持刷新 Bangumi 元数据/分集及 Fanart.tv 封面/背景/透明徽标。
    return _refreshNonTmdbWork(
      existing,
      binding: binding,
      bgmSubject: rescueTarget,
      folder: folder,
      interactive: interactive,
      onProgress: onProgress,
    );
  }

  /// 对单条待复核或因网络异常降级的作品执行高优先交互式重新匹配。
  ///
  /// 复用完整在线匹配流水线（显式 TMDB 编号直连 + Bangumi/TMDB 联合打分），
  /// 命中高置信度时自动升级为已匹配并清理复核原因；存在候选或仍遇网络异常时如实写回最新状态与原因。
  Future<RematchWorkResult> rematchReviewWork(String workId, {Work? expectedWork}) =>
      ScrapeRequestScope.refresh(() => _rematchReviewWork(workId, expectedWork));

  Future<RematchWorkResult> _rematchReviewWork(String workId, Work? expectedWork) async {
    final existing = await _repository.findWorkById(workId);
    if (expectedWork != null && (existing == null || !existing.hasSameScrapeState(expectedWork))) {
      throw ScrapeWorkConflict(workId);
    }
    await ReleaseGroups.prepare();
    if (existing == null) {
      return const RematchWorkResult(outcome: RematchWorkOutcome.unmatched, errorMessage: '作品不存在或已被移除');
    }

    final binding = await ManualWorkBinding.capture(_repository, existing);
    var (:folder, :mainEpNums, :extraQueries) = await _bindingSearch(binding);
    final explicitId = existing.folderTmdbHint ?? folder.explicitTmdbId;
    if (explicitId != null && folder.explicitTmdbId == null) {
      folder = GroupedWorkFolder(
        folderRelativePath: folder.folderRelativePath,
        folderName: folder.folderName,
        cleanTitle: folder.cleanTitle,
        explicitTmdbId: explicitId,
        explicitMediaType: folder.explicitMediaType,
        year: folder.year ?? existing.year,
        seasonHint: folder.seasonHint ?? existing.matchedSeason,
        mainEpisodeNumbers: folder.mainEpisodeNumbers.isNotEmpty ? folder.mainEpisodeNumbers : mainEpNums,
        isMovieHint: folder.isMovieHint,
        variants: folder.variants,
        inventory: folder.inventory,
        slotAssignmentsByPath: folder.slotAssignmentsByPath,
        physicalRootFolder: folder.physicalRootFolder,
        isSplitCluster: folder.isSplitCluster,
        titleHints: folder.titleHints,
        fileHints: folder.fileHints,
        extraSearchQueries: folder.extraSearchQueries.isNotEmpty ? folder.extraSearchQueries : extraQueries,
        parentTmdbId: folder.parentTmdbId,
        parentTmdbType: folder.parentTmdbType,
        allowParentTmdbCandidate: folder.allowParentTmdbCandidate,
        assetScopesByPath: folder.assetScopesByPath,
        localPosterPath: folder.localPosterPath,
        matchDifficulty: folder.matchDifficulty,
      );
    }

    // 未找到可信的替换对象时，不能让已有绑定退回未识别或把人工选定的作品移出海报墙。
    final hasBinding = existing.scrapeStatus == ScrapeStatus.matched || existing.isManualLocked;
    RematchWorkResult keepExisting() => RematchWorkResult(
      outcome: RematchWorkOutcome.unmatched,
      work: existing,
      errorMessage: '未找到更可靠的匹配，已保留当前结果，可尝试手动匹配',
    );

    Future<RematchWorkResult> persistNetworkFailure(Object error) async {
      if (error is ScrapeWorkConflict) throw error;
      final userMessage = NetworkErrorSanitizer.toUserMessage(error);
      if (hasBinding) {
        return RematchWorkResult(outcome: RematchWorkOutcome.networkError, work: existing, errorMessage: userMessage);
      }
      final reason = NetworkErrorSanitizer.isTransientNetworkError(error)
          ? NetworkErrorSanitizer.toUserMessage(
              error,
              prefix: existing.bangumiId != null ? 'TMDB 网络异常，已降级使用 Bangumi 元数据入库' : 'TMDB 网络异常，已使用本地目录降级入库',
            )
          : userMessage;
      final refreshed = existing.copyWith(scrapeStatus: ScrapeStatus.needsReview, reviewReason: reason);
      await binding.commit(refreshed, clearCandidates: false);
      return RematchWorkResult(outcome: RematchWorkOutcome.networkError, work: refreshed, errorMessage: userMessage);
    }

    Object? tmdbNetworkError;
    void recordTmdbError(Object err) {
      tmdbNetworkError ??= err;
    }

    // 阶段 1：显式目录 `{tmdb-N}` / `[tmdbid=N]` 优先高优直连。
    var effectiveFolder = folder;
    if (_tmdbService.isConfigured && folder.explicitTmdbId != null) {
      TmdbWorkDetail? explicitDetail;
      try {
        explicitDetail = await _interactiveCandidateFetcher.fetchExplicitDetail(
          folder,
          onNetworkError: recordTmdbError,
        );
      } catch (error) {
        return persistNetworkFailure(error);
      }
      if (explicitDetail != null) {
        try {
          final bound = await _rebindCapturedWork(
            binding,
            explicitDetail.tmdbId,
            explicitDetail.mediaType,
            markManualLocked: existing.isManualLocked,
          );
          return RematchWorkResult(outcome: RematchWorkOutcome.matched, work: bound);
        } catch (error) {
          return persistNetworkFailure(error);
        }
      }
      if (tmdbNetworkError == null) {
        effectiveFolder = folder.withoutExplicitTmdb();
      }
    }

    // 显式直连已遇瞬时网络异常时直接报错返回，避免重复阻塞在已知故障链路。
    if (tmdbNetworkError != null) {
      return persistNetworkFailure(tmdbNetworkError!);
    }

    // 阶段 2：复用统一在线匹配决策器（高优交互通道）执行全量 TMDB + Bangumi 匹配。
    ScrapeMatchResolution resolution;
    try {
      resolution = await _interactiveMatchResolver.resolve(effectiveFolder, computeWorker: _computeWorker);
    } catch (error) {
      return persistNetworkFailure(error);
    }
    tmdbNetworkError ??= resolution.networkError;
    if (resolution.bangumiNetworkError != null &&
        resolution.decision.best == null &&
        resolution.decision.bestBangumi == null) {
      return persistNetworkFailure(resolution.bangumiNetworkError!);
    }
    final decision = resolution.decision;

    if (decision.level == MatchLevel.autoBind && decision.best != null) {
      try {
        final bound = await _rebindCapturedWork(
          binding,
          decision.best!.detail.tmdbId,
          decision.best!.detail.mediaType,
          markManualLocked: existing.isManualLocked,
        );
        return RematchWorkResult(outcome: RematchWorkOutcome.matched, work: bound);
      } catch (error) {
        return persistNetworkFailure(error);
      }
    }

    if (tmdbNetworkError != null) {
      return persistNetworkFailure(tmdbNetworkError!);
    }

    // TMDB 网络正常但无 TMDB 命中时，允许按 Bangumi 独立上墙策略升级或更新复核状态。
    final fallbackBgmCandidate = decision.bestBangumi;
    if (decision.best == null && fallbackBgmCandidate != null) {
      final bgmWall = await _artworkEnricher.evaluateBangumiOnly(
        folder: effectiveFolder,
        bangumiCandidate: fallbackBgmCandidate,
        bangumiTier: resolution.bangumiTier,
        priority: RequestPriority.interactive,
      );
      final promoted = bgmWall.canPromote || decision.level == MatchLevel.autoBind;
      if (!promoted && hasBinding) return keepExisting();
      final bgmStatus = promoted ? ScrapeStatus.matched : ScrapeStatus.needsReview;
      final bgmReason = promoted ? null : (decision.reviewReason ?? '未能匹配到对应 TMDB 条目，请手动核实');
      final builtBgm = ScrapeWorkPersister.buildBangumiOnlyWork(
        id: existing.id,
        folder: effectiveFolder,
        bangumiCandidate: fallbackBgmCandidate,
        status: bgmStatus,
        reviewReason: bgmReason,
        tvdbId: bgmWall.tvdbId,
        posterPathOverride: bgmWall.fanartPoster,
        backdropPath: bgmWall.fanartBackdrop,
        portraitBackdropPath: bgmWall.fanartPortraitBackdrop,
        logoPath: bgmWall.fanartLogo,
        isManualLocked: existing.isManualLocked,
      );
      final updated = ScrapeWorkPersister.mergeWorkWithLocks(existing: existing, candidate: builtBgm);
      final bgmEpisodes = promoted
          ? await _interactiveCandidateFetcher.fetchBangumiEpisodes(fallbackBgmCandidate.subject.id, type: null)
          : const <BangumiEpisodeEntry>[];
      await _commitBangumiUpdate(
        binding,
        updated,
        folder: promoted ? effectiveFolder : null,
        episodes: bgmEpisodes,
        clearCandidates: promoted,
        candidates: promoted ? null : decision.topCandidates,
      );
      if (promoted) {
        await SeriesAutoLinker.reconcileAll(
          repository: _repository,
          bangumiService: _bangumiService,
          tmdbService: _tmdbService,
          tmdbCollectionIdByTmdbId: _tmdbCollectionIdByTmdbId,
          focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
          focusWorkIds: {updated.id},
          relationCache: _bangumiRelationCache,
        );
        return RematchWorkResult(
          outcome: RematchWorkOutcome.matched,
          work: await _repository.findWorkById(workId) ?? updated,
        );
      }
      return RematchWorkResult(
        outcome: RematchWorkOutcome.needsReview,
        work: updated,
        candidateCount: decision.topCandidates.take(5).length,
      );
    }

    if (hasBinding) return keepExisting();
    if (decision.level == MatchLevel.reviewRequired || decision.topCandidates.isNotEmpty) {
      final updated = existing.copyWith(
        scrapeStatus: ScrapeStatus.needsReview,
        reviewReason: decision.reviewReason ?? '多个候选分数接近，需人工核实',
      );
      await binding.commit(
        updated,
        clearCandidates: false,
        writeEpisodes: (_) =>
            _repository.saveScrapeCandidates(workId, ScrapeWorkPersister.topCandidates(workId, decision.topCandidates)),
      );
      return RematchWorkResult(
        outcome: RematchWorkOutcome.needsReview,
        work: updated,
        candidateCount: decision.topCandidates.take(5).length,
      );
    }

    final updated = existing.copyWith(
      scrapeStatus: ScrapeStatus.unmatched,
      reviewReason: decision.reviewReason ?? '未搜索到匹配词条，请手动检索或指定 TMDB ID',
    );
    await binding.commit(updated);
    return RematchWorkResult(outcome: RematchWorkOutcome.unmatched, work: updated);
  }

  // 刷新和手动重试共享同一绑定快照，目录丢失时仍可按原名、年份与正片集号检索。
  Future<({GroupedWorkFolder folder, List<int> mainEpNums, List<String> extraQueries})> _bindingSearch(
    ManualWorkBinding binding,
  ) async {
    final existing = binding.original;
    final mainEpNums = <int>{
      for (final ep in binding.episodes)
        if (ep.category == EpisodeCategory.main && (ep.episodeNumber ?? 0) > 0) ep.episodeNumber!,
    }.toList()..sort();
    final extraQueries = <String>[
      existing.title.trim(),
      if (existing.originalTitle != null) existing.originalTitle!.trim(),
    ].where((s) => s.isNotEmpty).toSet().toList(growable: false);
    final folder =
        await _selectBindingFolder(binding) ??
        GroupedWorkFolder(
          folderRelativePath: existing.title,
          folderName: existing.title,
          cleanTitle: existing.title,
          explicitTmdbId: existing.folderTmdbHint,
          year: existing.year,
          seasonHint: existing.matchedSeason,
          mainEpisodeNumbers: mainEpNums,
          variants: const [],
          titleHints: extraQueries,
          extraSearchQueries: extraQueries,
        );
    return (folder: folder, mainEpNums: mainEpNums, extraQueries: extraQueries);
  }

  // 仅用主目录判断作品身份，实际写入时仍按各个来源及目录独立套用分集规则。
  Future<GroupedWorkFolder?> _selectBindingFolder(ManualWorkBinding binding) async {
    final grouped = await binding.groupedFolders(_computeWorker);
    final existing = binding.original;
    if (grouped.isEmpty) return null;
    if (grouped.length == 1) return grouped.first;

    // 多分组场景优先匹配既有显式 TMDB 提示、作品标题或视频数量最多的主分组。
    if (existing.folderTmdbHint != null) {
      for (final g in grouped) {
        if (g.explicitTmdbId == existing.folderTmdbHint) return g;
      }
    }
    final normTitle = existing.title.trim().toLowerCase();
    for (final g in grouped) {
      if (g.cleanTitle.trim().toLowerCase() == normTitle) return g;
    }
    var best = grouped.first;
    var bestVideos = best.variants.where((v) => v.assetKind == AssetKind.video).length;
    for (final g in grouped.skip(1)) {
      final count = g.variants.where((v) => v.assetKind == AssetKind.video).length;
      if (count > bestVideos) {
        best = g;
        bestVideos = count;
      }
    }
    return best;
  }

  Future<Work?> _refreshNonTmdbWork(
    Work existing, {
    ManualWorkBinding? binding,
    Future<List<BangumiEpisodeEntry>>? preparedEpisodes,
    BangumiSubjectCandidate? bgmSubject,
    GroupedWorkFolder? folder,
    required bool interactive,
    WorkRescrapeProgressListener? onProgress,
  }) async {
    onProgress?.call(
      WorkRescrapeProgress(workId: existing.id, stageLabel: '正在获取 Bangumi 与艺术图元数据...', stepIndex: 4, totalSteps: 6),
    );
    final resolvedTvdbId =
        existing.tvdbId ??
        ScrapeArtworkEnricher.lookupOfflineTvdbId(
          mappingIndex: _mappingIndex,
          bangumiId: bgmSubject?.id ?? existing.bangumiId,
          tmdbId: existing.tmdbId,
          mediaType: existing.tmdbMediaType,
        );
    final effectiveFanartType = existing.tmdbMediaType == TmdbMediaType.movie ? TmdbMediaType.movie : TmdbMediaType.tv;
    final hasFanartId = effectiveFanartType == TmdbMediaType.movie
        ? (existing.tmdbId != null && existing.tmdbId! > 0)
        : (resolvedTvdbId != null && resolvedTvdbId > 0);
    final missingLogo = !existing.logoLocked && (existing.logoPath == null || existing.logoPath!.trim().isEmpty);
    final missingBackdrop =
        !existing.backdropLocked && (existing.backdropPath == null || existing.backdropPath!.trim().isEmpty);
    final missingPoster =
        !existing.posterLocked && (existing.posterPath == null || existing.posterPath!.trim().isEmpty);

    FanartArtworkResult? fanartBundle;
    if (hasFanartId &&
        _fanartService != null &&
        _fanartService.isConfigured &&
        (interactive || missingLogo || missingBackdrop || missingPoster)) {
      fanartBundle = await _artworkEnricher.fetchFanartBundleIfAvailable(
        mediaType: effectiveFanartType,
        tmdbId: existing.tmdbId,
        tvdbId: resolvedTvdbId,
        priority: interactive ? RequestPriority.interactive : RequestPriority.background,
        forceRefresh: interactive,
      );
    }

    final fanartPoster = fanartBundle?.bestPosterUrlForSeason(existing.matchedSeason);
    final fanartBackdrop = fanartBundle?.bestBackgroundUrlForSeason(existing.matchedSeason);
    final rankedFanartLogos = ClearLogoResolver.toRankedFanartLogos(
      fanartBundle?.logos ?? const [],
      tmdbId: existing.tmdbId,
      tvdbId: resolvedTvdbId,
      mediaType: effectiveFanartType,
      matchedSeason: existing.matchedSeason,
    );
    final fanartLogo = rankedFanartLogos.isEmpty ? fanartBundle?.bestLogoUrl : rankedFanartLogos.first.filePath;

    final nextTitle = (!existing.metadataLocked && bgmSubject != null)
        ? (bgmSubject.displayTitle.trim().isNotEmpty ? bgmSubject.displayTitle.trim() : existing.title)
        : existing.title;
    final nextOverview = (!existing.metadataLocked && bgmSubject != null)
        ? (_nonEmpty(bgmSubject.summary) ?? existing.overview)
        : existing.overview;
    final nextYear = (!existing.metadataLocked && bgmSubject != null)
        ? (bgmSubject.year ?? existing.year)
        : existing.year;
    final nextBgmPoster = _nonEmpty(bgmSubject?.posterUrl) ?? existing.bangumiPosterPath;
    final nextPoster = existing.posterLocked
        ? existing.posterPath
        : ((interactive || missingPoster)
              ? (nextBgmPoster ?? fanartPoster ?? existing.posterPath)
              : existing.posterPath);
    final nextBackdrop = existing.backdropLocked
        ? existing.backdropPath
        : ((interactive || missingBackdrop) ? (fanartBackdrop ?? existing.backdropPath) : existing.backdropPath);
    final nextLogo = existing.logoLocked
        ? existing.logoPath
        : ((interactive || missingLogo) ? (fanartLogo ?? existing.logoPath) : existing.logoPath);
    final nextScore = bgmSubject?.score ?? existing.bangumiScore;
    final nextStatus =
        (existing.scrapeStatus != ScrapeStatus.matched &&
            nextPoster != null &&
            nextPoster.trim().isNotEmpty &&
            (bgmSubject != null || resolvedTvdbId != null))
        ? ScrapeStatus.matched
        : existing.scrapeStatus;

    final changed =
        resolvedTvdbId != existing.tvdbId ||
        nextTitle != existing.title ||
        nextOverview != existing.overview ||
        nextYear != existing.year ||
        nextBgmPoster != existing.bangumiPosterPath ||
        nextPoster != existing.posterPath ||
        nextBackdrop != existing.backdropPath ||
        nextLogo != existing.logoPath ||
        nextScore != existing.bangumiScore ||
        nextStatus != existing.scrapeStatus;

    if (!changed && !interactive) {
      return null;
    }

    final updated = existing.copyWith(
      tvdbId: resolvedTvdbId,
      title: nextTitle,
      overview: nextOverview,
      year: nextYear,
      posterPath: nextPoster,
      bangumiPosterPath: nextBgmPoster,
      backdropPath: nextBackdrop,
      logoPath: nextLogo,
      bangumiScore: nextScore,
      scrapeStatus: nextStatus,
      clearLogoNegative: nextLogo != null && nextLogo.trim().isNotEmpty,
    );
    if (binding == null) {
      await _repository.upsertWork(updated, expected: existing);
      await renameCommittedWorkPhotos(
        _photosStorage?.renameWorkFolderIfNeeded,
        updated.id,
        updated.title,
        diagnosticLog: _diagnosticLog,
      );
    } else {
      final bgmEpisodes = interactive && updated.bangumiId != null && folder != null && folder.variants.isNotEmpty
          ? await (preparedEpisodes ??
                _interactiveCandidateFetcher.fetchBangumiEpisodes(updated.bangumiId!, type: null))
          : const <BangumiEpisodeEntry>[];
      await _commitBangumiUpdate(
        binding,
        updated,
        folder: bgmEpisodes.isNotEmpty ? folder : null,
        episodes: bgmEpisodes,
        clearCandidates: nextStatus == ScrapeStatus.matched,
      );
    }
    return await _repository.findWorkById(existing.id) ?? updated;
  }

  // 连续刷新多个来源时共用已校验的文件和网络结果，禁止从整源路径表领取其他作品的版本。
  Future<void> _syncBoundFolders({
    required ManualLibraryEdit edit,
    required Work work,
    required List<GroupedWorkFolder> folders,
    required List<MediaVariant> current,
    required List<String> stale,
    required List<BangumiEpisodeEntry> bangumiEpisodes,
    TmdbWorkDetail? detail,
    int? matchedSeason,
    String? seasonName,
    List<TmdbEpisodeDetail> tmdbEpisodes = const [],
    bool resetManualLocks = false,
  }) async {
    final captured = {for (final v in current) v.id: v};
    final transfer = ScrapeTransfer();
    for (final folder in folders) {
      final plan = detail != null && detail.mediaType == TmdbMediaType.tv && detail.seasons.isNotEmpty
          ? EpisodeRemapper.buildPlan(
              folder: folder,
              tmdbSeasons: detail.seasons,
              matchedSeason: matchedSeason,
              tmdbEpisodes: tmdbEpisodes,
              bangumiEpisodes: bangumiEpisodes,
            )
          : null;
      await _persister.syncEpisodesAndVariants(
        work: work,
        previousWork: edit.work?.expected,
        folder: folder,
        tmdbEpisodes: tmdbEpisodes,
        bangumiEpisodes: bangumiEpisodes,
        remapPlan: plan,
        seasonName: seasonName,
        deferredStillCleanup: stale,
        resetManualLocks: resetManualLocks,
        preloadedSourceVariantsById: captured,
        transfer: transfer,
      );
    }
    for (final v in transfer.variants) {
      final before = captured[v.id];
      if (before == null ||
          v.workId != work.id ||
          before.sourceId != v.sourceId ||
          before.relativePath != v.relativePath ||
          edit.files.containsKey(v.id)) {
        throw ScrapeWorkConflict(work.id);
      }
      edit.assign(before, v);
    }
    for (final ep in transfer.episodes) {
      edit.episodes[ep.id] = ep;
    }
    edit.removeOrphanEpisodes = transfer.cleanupWorkIds.contains(work.id);
  }

  // 分集请求必须在写入前完成。作品、分集和映射一起成功后才能改候选缓存、移动或删除图片。
  Future<void> _commitBangumiUpdate(
    ManualWorkBinding binding,
    Work updated, {
    required GroupedWorkFolder? folder,
    required List<BangumiEpisodeEntry> episodes,
    required bool clearCandidates,
    List<ScoredTmdbCandidate>? candidates,
  }) async {
    final stale = <String>[];
    final folders = folder == null ? const <GroupedWorkFolder>[] : await binding.groupedFolders(_computeWorker);
    await binding.commitMappingUpdate(
      updated,
      clearCandidates: clearCandidates,
      prepare: (edit, current) async {
        if (candidates != null) {
          edit.candidates = ScrapeWorkPersister.topCandidates(updated.id, candidates);
        }
        if (folders.isNotEmpty) {
          await _syncBoundFolders(
            edit: edit,
            work: updated,
            folders: folders,
            current: current,
            stale: stale,
            bangumiEpisodes: episodes,
          );
        }
      },
    );
    if (stale.isNotEmpty) {
      await _persister.deleteSupersededStills(updated.id, stale);
    }
    await renameCommittedWorkPhotos(
      _photosStorage?.renameWorkFolderIfNeeded,
      updated.id,
      updated.title,
      diagnosticLog: _diagnosticLog,
    );
  }

  static String? _nonEmpty(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    return trimmed;
  }

  static String _normalizeSourceRelPath(String raw) {
    return raw
        .trim()
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'/+'), '/')
        .replaceAll(RegExp(r'^/+|/+$'), '')
        .toLowerCase();
  }

  void _logDecision({
    required String code,
    required String message,
    DiagnosticSeverity severity = DiagnosticSeverity.info,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
    Object? error,
    StackTrace? stackTrace,
  }) {
    _diagnosticLog?.logEvent(
      subsystem: DiagnosticSubsystem.scraper,
      code: code,
      message: message,
      severity: severity,
      source: source,
      context: context,
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// 所有联网结果先在内存中备齐，拆出的多部作品共用一次提交。
final class _PreparedFolderWrite {
  const _PreparedFolderWrite({
    required this.work,
    required this.expected,
    required this.folder,
    this.tmdbEpisodes = const [],
    this.bangumiEpisodes = const [],
    this.remapPlan,
    this.seasonName,
    this.resetManualLocks = false,
    this.writeWork = true,
    this.candidates,
  });

  final Work work;
  final Work? expected;
  final GroupedWorkFolder folder;
  final List<TmdbEpisodeDetail> tmdbEpisodes;
  final List<BangumiEpisodeEntry> bangumiEpisodes;
  final EpisodeRemapPlan? remapPlan;
  final String? seasonName;
  final bool resetManualLocks;
  final bool writeWork;
  final List<ScrapeCandidateSummary>? candidates;
}

/// 单部作品目录刮削处理的内部返回值。
class _FolderProcessResult {
  const _FolderProcessResult({
    required this.status,
    required this.workId,
    required this.displayTitle,
    required this.didPersist,
    this.extraWorkIds = const [],
    this.rescuedByHardRules = false,
    this.episodeSyncOnly = false,
  });

  final ScrapeStatus status;
  final String workId;
  final List<String> extraWorkIds;
  final String displayTitle;
  final bool didPersist;
  final bool rescuedByHardRules;
  final bool episodeSyncOnly;
}

/// 单次扫描会话内共享的预载索引与串行写库互斥锁（避免跨作品并发时的 SQLite 写锁竞争与重复查表）。
class _ScanBatchContext {
  const _ScanBatchContext({
    required this.isCancelled,
    required this.ignored,
    required this.source,
    required this.computeWorker,
    required this.worksById,
    required this.workIdByRelPath,
    required this.scanIndex,
    required this.sourceVariantByPath,
    required this.unlockedVariantsByWorkId,
    required this.unmappedVideoIds,
    required this.conflictingSplitWorkIdsByRoot,
    required this.persistMutex,
  });

  final bool Function()? isCancelled;
  final MediaSource source;
  final ScrapeComputeWorker computeWorker;
  final Map<String, Work> worksById;
  final Map<String, String> workIdByRelPath;
  final ScanVariantIndex scanIndex;
  final Map<String, MediaVariant> sourceVariantByPath;
  final IgnoredSourcePaths ignored;
  final Map<String, List<MediaVariant>> unlockedVariantsByWorkId;
  final Set<String> unmappedVideoIds;
  final Map<String, Set<String>> conflictingSplitWorkIdsByRoot;
  final _AsyncMutex persistMutex;

  // 仅检查明确标注且内容一致的独立 OVA/OAD 目录，普通正片中的附带特典保持原归属。
  Work? regularOwnerOfOva(GroupedWorkFolder folder) {
    if (!folder.isOvaCollection) return null;
    for (final file in folder.variants) {
      if (file.assetKind != AssetKind.video) continue;
      final owner = worksById[workIdByRelPath[file.relativePath]];
      if (owner != null && owner.tmdbMediaType == TmdbMediaType.tv && owner.matchedSeason != 0) {
        return owner;
      }
    }
    return null;
  }

  bool protectedOvaOwner(Work owner, GroupedWorkFolder folder) =>
      owner.isManualLocked ||
      owner.hasFieldLock ||
      owner.seriesLocked ||
      folder.variants.any((v) {
        final old = sourceVariantByPath['${v.sourceId}::${v.relativePath}'];
        return old != null && (old.mappingLocked || old.workLocked || old.scopeLocked || old.workId != owner.id);
      });

  Set<String>? conflictingSplitWorkIdsFor(GroupedWorkFolder folder) {
    if (!folder.isSplitCluster) return null;
    final normRoot = (folder.physicalRootFolder ?? '').trim().replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
    if (normRoot.isEmpty) return null;
    return conflictingSplitWorkIdsByRoot[normRoot];
  }
}

/// 轻量级异步串行互斥锁（保护数据库事务写入顺序与内存索引一致性）。
class _AsyncMutex {
  Future<void> _tail = Future<void>.value();

  Future<T> synchronized<T>(Future<T> Function() action) {
    final prev = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return prev.then((_) async {
      try {
        return await (ScrapeMeter.current?.persist(action) ?? action());
      } finally {
        done.complete();
      }
    });
  }
}

Future<(A, B)> _joinMetadata<A, B>(Future<A> left, Future<B> right) async {
  late A a;
  late B b;
  await Future.wait<void>([
    left.then<void>((v) {
      a = v;
    }),
    right.then<void>((v) {
      b = v;
    }),
  ]);
  return (a, b);
}
