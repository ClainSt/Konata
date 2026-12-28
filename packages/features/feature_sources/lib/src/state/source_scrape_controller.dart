import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart' show SourceHealthBaseline, SourceVideoReport;
import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'scrape_task_phase.dart';
import 'source_catalog_watch.dart';
import 'source_scope_prefs.dart';

/// 扫库弹窗「本源待复核」标签页展示用的轻量条目前端投影。
@immutable
class SourcePendingReviewWork {
  /// 构造单条属于当前媒体源的待复核作品摘要。
  const SourcePendingReviewWork({required this.work, required this.variantCount, this.sampleRelativePath});

  /// 待复核作品领域模型。
  final Work work;

  /// 该作品在本媒体源下关联的物理文件数量。
  final int variantCount;

  /// 代表性物理文件的相对路径提示。
  final String? sampleRelativePath;
}

/// 媒体源扫库与刮削编排控制器（零 `Riverpod` 纯构造注入状态机）。
///
/// 职责边界：
/// - 在扫库前加载（并在冷却外尝试刷新）Bangumi-TMDB 离线二进制映射表；
/// - 驱动 `ScrapePipeline` 执行只读扫描、难度分层、多源匹配与剧照入库；
/// - 实时维护 `ScrapeTaskPhase` 密闭阶段状态机，支持安全取消并节流发布 `LibraryWorkChangedEvent`；
/// - 完全隔离于 `feature_library`，不直接导入任何海报墙 UI 或状态。
class SourceScrapeController extends ChangeNotifier {
  /// 构造扫库与刮削编排控制器。
  SourceScrapeController({
    required this.databases,
    required this.storageRoot,
    required this.scopedPrefs,
    required this.eventBus,
    required this.httpClient,
    required this.gatewayFactory,
    this.photosStorage,
    this.diagnosticLog,
    this.sourceDeviceId = '',
    this.pipelineBuilder,
    this.mappingLoaderOverride,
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

  /// 受控 HTTP 客户端端口（含网络代理与凭据配置）。
  final KonataHttpClientPort httpClient;

  /// 媒体源只读网关工厂。
  final MediaSourceGatewayFactoryPort gatewayFactory;

  /// 可选本机艺术图存储端口。
  final PhotosStorage? photosStorage;

  /// 可选诊断日志端口。
  final DiagnosticLogPort? diagnosticLog;

  /// 当前设备标识。
  final String sourceDeviceId;

  /// 测试覆盖用的流水线构建工厂（为空时走默认真实元数据与网关装配）。
  final ScrapePipeline Function({required LibraryRepository repository, required BangumiTmdbIndex? mappingIndex})?
  pipelineBuilder;

  /// 测试覆盖用的离线映射索引加载器。
  final Future<BangumiTmdbIndex?> Function()? mappingLoaderOverride;
  final int Function() _nowMs;
  final StorageScrapeRepository _repository;

  ScrapeTaskPhase _phase = const ScrapeIdlePhase();
  bool _isRunning = false;
  bool _ongoingAutoSyncRunning = false;
  DateTime? _lastOngoingAutoSyncAt;
  bool _cancelRequested = false;
  int _lastWorkEventMs = 0;

  /// 当前不可变刮削任务阶段快照。
  ScrapeTaskPhase get phase => _phase;

  /// 是否正在执行单源或全源扫描。
  bool get isBusy => _isRunning;

  ({MediaSource source, ScrapePipeline pipeline})? _review;
  bool _removing = false;
  bool _checkingVideos = false;

  /// 只展示本来源最近一轮成功扫描留下的缺项。
  List<MediaVariant> missingFor(String? sourceId) {
    final review = _review;
    return review == null || review.source.id != sourceId ? const [] : review.pipeline.missingFiles;
  }

  Future<bool> confirmMissing(MediaVariant file) async {
    final review = _review;
    if (review == null || _isRunning || _removing || _checkingVideos || _ongoingAutoSyncRunning) return false;
    _removing = true;
    try {
      await AutomaticLibraryBackup.ensure(databases, force: true);
      final removed = await review.pipeline.removeConfirmedMissing(review.source, file);
      if (removed) {
        eventBus.publish(
          LibraryWorkChangedEvent(
            workId: WorkId.trusted(file.workId),
            reason: 'confirmed_missing',
            occurredAtMs: _nowMs(),
          ),
        );
        notifyListeners();
      }
      return removed;
    } finally {
      _removing = false;
    }
  }

  /// 用户主动核对时只打开只读网关，不进入刮削、快照及写库流程。
  Future<SourceVideoReport?> verifyVideos(
    MediaSource source, {
    Set<String>? onlyPaths,
    required Future<void> cancel,
    required void Function(int checked, int total) onProgress,
  }) async {
    if (_checkingVideos || _isRunning || _removing || _ongoingAutoSyncRunning) {
      throw StateError('媒体源正在扫描或巡检，请稍后再核对');
    }
    _checkingVideos = true;
    var cancelled = false;
    final stopped = cancel.then<SourceVideoReport?>((_) {
      cancelled = true;
      return null;
    });
    try {
      final (:files, :copies) = await _repository.videoFilesForHealth(source.id);
      if (cancelled) return null;
      if (!source.hasSameConnection(await _repository.findSourceById(source.id))) {
        throw StateError('媒体源已变更，请重新打开健康检测');
      }
      if (cancelled) return null;
      final gateway = await _openGateway(source);
      try {
        // 取消时立即释放网关。迟到的目录响应不得再发请求或更新界面。
        final result = await Future.any([
          stopped,
          SourceHealthBaseline.verifyVideos(
            gateway,
            source.kind,
            files,
            copies: copies,
            onlyPaths: onlyPaths,
            isCancelled: () => cancelled,
            onProgress: onProgress,
          ),
        ]);
        if (!cancelled && !source.hasSameConnection(await _repository.findSourceById(source.id))) {
          throw StateError('核对期间媒体源已变更，请重新核对');
        }
        return cancelled ? null : result;
      } finally {
        await gateway.close();
      }
    } finally {
      _checkingVideos = false;
    }
  }

  /// 应用启动与切回前台时对近期活跃/连载中作品执行受控后台自动巡检（最多 12 部、10 分钟冷静期）。
  Future<int> runOngoingWorksAutoSyncIfDue({bool force = false}) async {
    if (_isRunning || _removing || _checkingVideos || _ongoingAutoSyncRunning) return 0;
    final now = DateTime.fromMillisecondsSinceEpoch(_nowMs());
    if (!force &&
        _lastOngoingAutoSyncAt != null &&
        now.difference(_lastOngoingAutoSyncAt!) < OngoingWorkAutoSyncConfig.minAutoSyncInterval) {
      return 0;
    }
    _ongoingAutoSyncRunning = true;
    var changedWorks = 0;
    try {
      final sources = await _repository.getMediaSources();
      if (sources.isEmpty) return 0;
      final targetIds = await _repository.selectOngoingWorkIds(now: now);
      if (targetIds.isEmpty) return 0;

      await AutomaticLibraryBackup.ensure(databases);
      final checked = <String, bool>{};
      Future<bool> ready(String workId) async {
        final variants = await _repository.getVariantsByWork(workId);
        for (final id in variants.map((v) => v.sourceId).toSet()) {
          if (checked[id] == false) return false;
          if (checked[id] == true) continue;
          final source = sources.where((s) => s.id == id).firstOrNull;
          if (source == null) return false;
          if (source.kind == MediaSourceKind.local) continue;
          checked[id] = false;
          final paths = (await _repository.videoFilesForHealth(id)).files.keys;
          if (paths.length >= 10) {
            final gateway = await _openGateway(source);
            try {
              await SourceHealthBaseline(paths).checkBeforeSync(gateway).timeout(const Duration(seconds: 15));
            } finally {
              await gateway.close();
            }
          }
          checked[id] = true;
        }
        return true;
      }

      final mappingIndex = await _resolveMappingIndexSafely();
      final pipeline =
          pipelineBuilder?.call(repository: _repository, mappingIndex: mappingIndex) ??
          _buildDefaultPipeline(mappingIndex: mappingIndex);
      await LibraryScanBatch(databases).run((persisted) async {
        for (var i = 0; i < targetIds.length; i++) {
          if (_isRunning) break;
          final workId = targetIds[i];
          try {
            if (!await ready(workId) || _isRunning) continue;
            final result = await pipeline.syncSingleWorkDirectory(
              workId,
              allowRemoval: false,
              isCancelled: () => _isRunning,
            );
            if (result.changed) {
              changedWorks++;
              persisted(workId);
              eventBus.publish(
                LibraryWorkChangedEvent(
                  workId: WorkId.trusted(workId),
                  reason: 'ongoing_auto_sync',
                  occurredAtMs: _nowMs(),
                ),
              );
            }
          } catch (error, stackTrace) {
            diagnosticLog?.logError(
              subsystem: DiagnosticSubsystem.scraper,
              code: 'ONGOING_AUTO_SYNC_WORK_SKIPPED',
              message: '后台追更巡检单部作品失败，已跳过继续',
              error: error,
              stackTrace: stackTrace,
              severity: DiagnosticSeverity.warn,
              source: 'SourceScrapeController.runOngoingWorksAutoSyncIfDue',
              context: <String, Object?>{'workId': workId},
            );
          }
          if (i + 1 < targetIds.length && !_isRunning) {
            await Future<void>.delayed(OngoingWorkAutoSyncConfig.betweenWorksPacing);
          }
        }
      });
      _lastOngoingAutoSyncAt = DateTime.fromMillisecondsSinceEpoch(_nowMs());
      return changedWorks;
    } catch (error, stackTrace) {
      diagnosticLog?.logError(
        subsystem: DiagnosticSubsystem.scraper,
        code: 'ONGOING_AUTO_SYNC_FAILED',
        message: '后台追更自动巡检异常，等待下一周期重试',
        error: error,
        stackTrace: stackTrace,
        severity: DiagnosticSeverity.warn,
        source: 'SourceScrapeController.runOngoingWorksAutoSyncIfDue',
      );
      return changedWorks;
    } finally {
      _ongoingAutoSyncRunning = false;
    }
  }

  /// 对指定媒体源发起一次完整或选定子目录的扫库刮削。
  Future<ScrapeTaskPhase> scanSource(MediaSource source, {required List<String> scanRootsOverride}) async {
    if (scanRootsOverride.isEmpty ||
        scanRootsOverride.any(
          (p) =>
              p.trim().replaceAll(RegExp(r'[/\\]'), '').isEmpty ||
              p.split(RegExp(r'[/\\]')).any((part) => part.trim() == '.' || part.trim() == '..'),
        )) {
      throw ArgumentError('需要选择扫描目录');
    }
    if (_isRunning || _removing || _checkingVideos) {
      return _phase;
    }
    _review = null;
    _isRunning = true;
    _cancelRequested = false;
    try {
      return await LibraryScanBatch(
        databases,
      ).run((persisted) => _runSingleSource(source, scanRootsOverride: scanRootsOverride, persisted: persisted));
    } finally {
      _isRunning = false;
    }
  }

  /// 请求安全中止当前正在执行的扫描任务。
  void cancelActiveScan() {
    if (!_isRunning || _cancelRequested) return;
    _cancelRequested = true;
    final current = _phase;
    if (current is ScrapeRunningPhase) {
      _setPhase(current.withCancelRequested());
    } else if (current is ScrapeScanningPhase) {
      _setPhase(current.withCancelRequested());
    } else if (current is ScrapeCheckingIndexPhase) {
      _setPhase(
        ScrapeCheckingIndexPhase(
          sourceId: current.sourceId,
          sourceLabel: current.sourceLabel,
          statusMessage: current.statusMessage,
          cancelRequested: true,
        ),
      );
    } else {
      notifyListeners();
    }
  }

  /// 在终态下重置进度条与状态机为空闲态。
  void dismissTerminalBanner() {
    if (_isRunning) return;
    _setPhase(const ScrapeIdlePhase());
  }

  /// 作品匹配状态、版本归属和软删除都能改变当前来源的待复核队列。
  Stream<List<SourcePendingReviewWork>> watchNeedsReviewForSource(String sourceId, {bool includeUnmatched = false}) {
    // 同一轮事件里依次送达的多次刷新，只读取一次稳定快照。
    Object? snapshot;
    List<SourcePendingReviewWork>? previous;
    return watchSourceCatalog(
      engine: databases.library.engine,
      progress: this,
      // 小批量的人工复核需要即时反馈，批量刮削时合并重复读取。
      isScanning: () => phase is ScrapeRunningPhase && phase.totalWorks > 8,
      interval: const Duration(seconds: 2),
      read: () {
        final before = _reviewSnapshot();
        final cached = previous;
        if (before != null && before == snapshot && cached != null) {
          return cached;
        }
        previous = null;
        final items = _readPendingReview(sourceId, includeUnmatched: includeUnmatched);
        if (before != null && before == _reviewSnapshot()) {
          snapshot = before;
          previous = items;
        }
        return items;
      },
    );
  }

  // 作品包含徽标冷却状态。未打开缓存库时不为了核对标记而开库。
  Object? _reviewSnapshot() {
    final catalog = databases.library.engine.readSnapshotToken;
    if (catalog == null) return null;
    if (!databases.isCacheOpen) return (catalog, null);
    final cache = databases.cache.engine.readSnapshotToken;
    return cache == null ? null : (catalog, cache);
  }

  /// 查询本源待复核作品，按更新时间降序、同一时间按作品主键升序排列。
  Future<List<SourcePendingReviewWork>> listNeedsReviewForSource(String sourceId) =>
      _repository.readCommitted(() => _readPendingReview(sourceId));

  List<SourcePendingReviewWork> _readPendingReview(String sourceId, {bool includeUnmatched = false}) {
    return List<SourcePendingReviewWork>.unmodifiable(
      _repository
          .getPendingReviewForSource(sourceId, includeUnmatched: includeUnmatched)
          .map(
            (entry) => SourcePendingReviewWork(
              work: entry.work,
              variantCount: entry.variantCount,
              sampleRelativePath: entry.sampleRelativePath,
            ),
          ),
    );
  }

  Future<ScrapeTaskPhase> _runSingleSource(
    MediaSource source, {
    required List<String> scanRootsOverride,
    required void Function(String) persisted,
  }) async {
    final roots = scanRootsOverride;
    _setPhase(ScrapeCheckingIndexPhase(sourceId: source.id, sourceLabel: source.label, statusMessage: '正在载入离线映射索引…'));

    final index = await _resolveMappingIndexSafely();
    if (_cancelRequested) {
      final cancelled = ScrapeCancelledPhase(sourceId: source.id, sourceLabel: source.label);
      _setPhase(cancelled);
      return cancelled;
    }

    _setPhase(
      ScrapeScanningPhase(
        sourceId: source.id,
        sourceLabel: source.label,
        currentItemName: source.label,
        selectedRoots: roots,
      ),
    );

    try {
      await AutomaticLibraryBackup.ensure(databases);
      if (_cancelRequested) {
        final cancelled = ScrapeCancelledPhase(sourceId: source.id, sourceLabel: source.label);
        _setPhase(cancelled);
        return cancelled;
      }
      final pipeline =
          pipelineBuilder?.call(repository: _repository, mappingIndex: index) ??
          _buildDefaultPipeline(mappingIndex: index);

      final result = await pipeline.scanAndScrapeSource(
        source,
        scanRootsOverride: roots,
        isCancelled: () => _cancelRequested,
        onProgress: (progress) {
          final next = ScrapeTaskPhase.fromProgress(progress);
          if (_cancelRequested && next is ScrapeRunningPhase) {
            _setPhase(next.withCancelRequested());
          } else {
            _setPhase(next);
          }
        },
        onWorkPersisted: (workId, status, displayTitle) {
          persisted(workId);
          final now = _nowMs();
          if (now - _lastWorkEventMs >= 400) {
            _lastWorkEventMs = now;
            eventBus.publish(
              LibraryWorkChangedEvent(workId: WorkId.trusted(workId), reason: 'scraped', occurredAtMs: now),
            );
          }
        },
      );

      var terminal = ScrapeTaskPhase.fromProgress(result);
      if (_cancelRequested && terminal is! ScrapeCancelledPhase && terminal is! ScrapeCompletedPhase) {
        terminal = ScrapeCancelledPhase.fromTask(terminal, source);
      }

      if (terminal is ScrapeCompletedPhase && pipeline.missingFiles.isNotEmpty) {
        _review = (source: source, pipeline: pipeline);
      }
      _setPhase(terminal);
      final now = _nowMs();
      if (terminal is ScrapeCompletedPhase) {
        SourceScopePrefs.writeLastScannedAtMs(scopedPrefs, source.id, now);
      }
      eventBus.publish(
        MediaSourceChangedEvent(
          sourceId: SourceId.trusted(source.id),
          reason: terminal is ScrapeCancelledPhase ? 'scan_cancelled' : 'scan_completed',
          occurredAtMs: now,
        ),
      );
      eventBus.publish(
        LibraryWorkChangedEvent(workId: const WorkId.trusted('*'), reason: 'scrape_batch_finished', occurredAtMs: now),
      );
      return terminal;
    } catch (error) {
      final safeError = DiagnosticTextSanitizer.redactSecrets('$error');
      diagnosticLog?.logError(
        subsystem: DiagnosticSubsystem.scraper,
        code: 'source_scrape_failed',
        message: '扫描媒体源 ${source.label} 失败: $safeError',
        error: error,
        source: 'SourceScrapeController._runSingleSource',
      );
      if (_phase is ScrapeFailedPhase && _phase.sourceId == source.id) {
        return _phase;
      }
      final failed = ScrapeFailedPhase(sourceId: source.id, sourceLabel: source.label, errorMessage: '扫库失败：$safeError');
      _setPhase(failed);
      return failed;
    }
  }

  Future<MediaSourceGateway> _openGateway(MediaSource source) => gatewayFactory.create(
    MediaSourceView(
      id: SourceId.trusted(source.id),
      kind: source.kind,
      label: source.label,
      location: source.location,
      username: source.username,
    ),
  );

  Future<BangumiTmdbIndex?> _resolveMappingIndexSafely() async {
    final override = mappingLoaderOverride;
    if (override != null) {
      try {
        return await override();
      } catch (_) {
        return null;
      }
    }
    try {
      final updater = BangumiTmdbMapUpdater(storageRoot: storageRoot, prefsStore: scopedPrefs);
      final snapshot = await updater.loadActiveSnapshot();
      return snapshot.index;
    } catch (_) {
      return null;
    }
  }

  ScrapePipeline _buildDefaultPipeline({required BangumiTmdbIndex? mappingIndex}) {
    final tmdbService = TmdbService(httpClient: httpClient);
    final bangumiService = BangumiService(httpClient: httpClient);
    final fanartService = FanartService(httpClient: httpClient, artworkCache: FanartArtworkCache());
    final clearLogoResolver = ClearLogoResolver(
      tmdbService: tmdbService,
      fanartService: fanartService,
      networkConfig: httpClient.config,
      mappingIndex: mappingIndex,
    );
    final artworkStorage = photosStorage != null ? StorageRootWorkArtworkStorage(storageRoot: storageRoot) : null;
    final snapshotStore = ScrapeDirectoryScanSnapshotStore(storageRoot: storageRoot);

    return ScrapePipeline(
      repository: _repository,
      tmdbService: tmdbService,
      bangumiService: bangumiService,
      fanartService: fanartService,
      clearLogoResolver: clearLogoResolver,
      gatewayBuilder: _openGateway,
      photosStorage: artworkStorage,
      mappingIndex: mappingIndex,
      snapshotStore: snapshotStore,
      diagnosticLog: diagnosticLog,
      eventBus: eventBus,
    );
  }

  void _setPhase(ScrapeTaskPhase next) {
    _phase = next;
    notifyListeners();
  }
}
