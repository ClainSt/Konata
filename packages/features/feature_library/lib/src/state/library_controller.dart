import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../data/chinese_pinyin_collator.dart';
import '../data/library_filter_prefs.dart';
import '../data/library_models.dart';
import '../data/library_search_matcher.dart';

/// 桌面端海报墙卡片自动保活的最大作品数量阈值（超过时禁用以控制内存与纹理句柄）。
const int desktopKeepAliveWorkLimit = 400;

/// 海报墙最近一次读取失败时，是否有成功快照可继续展示。
enum LibraryReadFailure { initial, refresh }

/// 媒体库海报墙与待复核队列状态控制器（零 `Riverpod` 纯构造注入）。
///
/// 职责边界：
/// - 实时监听数据库作品变更流与 `DomainEventBus` 跨模块事件；
/// - 聚合每部作品的视频变体、分集数、压制组标签与跨媒体源重复角标；
/// - 通过 `ScopedPrefsStore` 强类型切片读写排序与多维筛选偏好；
/// - 协调 `ChinesePinyinCollator` 拼音自然排序与 `LibrarySearchMatcher` 本地搜索；
/// - 暴露全屏播放态等低频性能协同状态，滚动冷却由界面叶子管理。
class LibraryController extends ChangeNotifier {
  /// 创建媒体库主视图控制器。
  LibraryController({
    required this.databases,
    required this.scopedPrefs,
    required this.eventBus,
    this.diagnosticLog,
    int Function()? nowMs,
    bool autoStart = true,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       _repository = StorageScrapeRepository(databases, nowMs: nowMs),
       _prefs = scopedPrefs.read(LibraryFilterPrefs.slice) {
    if (autoStart) {
      startWatching();
    }
  }

  /// 三库合一存储句柄。
  final KonataDatabaseBundle databases;

  /// 分作用域配置存储。
  final ScopedPrefsStore scopedPrefs;

  /// 跨模块低频领域事件总线。
  final DomainEventBus eventBus;

  /// 可选诊断日志端口。
  final DiagnosticLogPort? diagnosticLog;

  final int Function() _nowMs;
  final StorageScrapeRepository _repository;

  StreamSubscription<void>? _worksSub;
  StreamSubscription<LibraryWorkChangedEvent>? _workEventSub;
  StreamSubscription<MediaSourceChangedEvent>? _sourceEventSub;

  late final _scan = LibraryScanBatch(databases);
  StreamSubscription<String?>? _scanSub;
  Timer? _previewTimer;
  final _changedIds = <String>{};
  bool _scanDirty = false;
  bool _previewRequested = false;
  bool _wallVisible = true;
  bool _reviewVisible = false;

  LibraryPrefsState _prefs;
  String _searchQuery = '';
  bool _isLoading = true;
  bool _hasSuccessfulRead = false;
  LibraryReadFailure? _readFailure;
  bool _videoPlaybackActive = false;
  bool _disposed = false;
  bool _reloadRequested = false;
  Future<void>? _reloadFuture;
  ({Object catalog, Object cache})? _loadedSnapshot;

  List<WorkLibraryItem> _allVisibleItems = const <WorkLibraryItem>[];
  List<WorkLibraryItem> _displayedItems = const <WorkLibraryItem>[];
  List<WorkLibraryItem> _filteredSortedItems = const <WorkLibraryItem>[];
  // 仅严格按入库序排列的快照可反转。偏好写入或通知中断后，旧快照不能套用新筛选。
  LibraryPrefsState? _reversiblePrefs;
  LibrarySearchIndex<WorkLibraryItem>? _searchIndex;
  List<Work> _reviewWorks = const <Work>[];
  List<int>? _cachedYears;
  List<String>? _cachedReleaseGroups;
  List<MediaSource> _sources = const <MediaSource>[];
  Map<String, int> _insertionOrder = const <String, int>{};
  Map<String, int> _updatedAtByWorkId = const <String, int>{};

  /// 当前排序与筛选偏好配置。
  LibraryPrefsState get prefs => _prefs;

  /// 当前生效的实时搜索词（来自桌面顶栏或移动端内联搜索框）。
  String get searchQuery => _searchQuery;

  /// 是否仍处于首次快照载入中。
  bool get isLoading => _isLoading;

  /// 最近一次读取失败，成功读取后清除。
  LibraryReadFailure? get readFailure => _readFailure;

  /// 宿主当前是否正在进行全屏视频播放（用于释放桌面离屏卡片保活句柄）。
  bool get videoPlaybackActive => _videoPlaybackActive;

  /// 未经筛选的已上墙确认作品集合。
  List<WorkLibraryItem> get allVisibleItems => _allVisibleItems;

  /// 经过多维筛选、排序及搜索排序后的海报墙展示列表。
  List<WorkLibraryItem> get displayedItems => _displayedItems;

  /// 当前处于待人工复核状态的作品列表。
  List<Work> get reviewWorks => _reviewWorks;

  /// 当前所有可用媒体源列表（供来源筛选下拉框消费）。
  List<MediaSource> get sources => _sources;

  /// 全部可用发行年份（倒序去重）。
  List<int> get availableYears {
    if (_cachedYears case final cached?) return cached;
    final years = <int>{
      for (final item in _allVisibleItems)
        if (item.work.year != null && item.work.year! > 0) item.work.year!,
    }.toList(growable: false);
    years.sort((a, b) => b.compareTo(a));
    return _cachedYears = List<int>.unmodifiable(years);
  }

  /// 全部可用压制组 / 字幕组标签（按自然拼音排序）。
  List<String> get availableReleaseGroups {
    if (_cachedReleaseGroups case final cached?) return cached;
    final groups = <String>{for (final item in _allVisibleItems) ...item.releaseGroups}.toList(growable: false);
    groups.sort(ChinesePinyinCollator.compareNames);
    return _cachedReleaseGroups = List<String>.unmodifiable(groups);
  }

  /// 在桌面端非播放期且海报墙规模受控时启用有限离屏保活以优化滚动复用帧率。
  bool get shouldEnableDesktopKeepAlive => !_videoPlaybackActive && _displayedItems.length <= desktopKeepAliveWorkLimit;

  /// 开始监听本地数据库与领域事件总线，并立即执行首轮数据加载。
  void startWatching() {
    _worksSub ??= databases.library.works.watchChanges().listen((_) => _onChange());
    _workEventSub ??= eventBus.on<LibraryWorkChangedEvent>().listen((event) {
      if (event.reason == 'scraped' || event.reason == 'ongoing_auto_sync') {
        _onChange(event.workId.value);
      } else if (event.reason == 'scrape_batch_finished') {
        _onChange();
      } else {
        unawaited(reload());
      }
    });
    _sourceEventSub ??= eventBus.on<MediaSourceChangedEvent>().listen((event) {
      if (event.reason == 'scan_completed' || event.reason == 'scan_cancelled') {
        _onChange();
      } else {
        unawaited(reload());
      }
    });
    _scanSub ??= _scan.updates.listen((id) {
      if (id != null || _scanDirty) _onChange(id);
    });
    unawaited(reload());
  }

  /// 海报墙休眠时跳过中途预览。独立复核窗口仍需跟随入库变化。
  void setCatalogVisible(bool visible, {bool review = false}) {
    if (_disposed || (review ? _reviewVisible : _wallVisible) == visible) return;
    if (review) {
      _reviewVisible = visible;
    } else {
      _wallVisible = visible;
    }
    if (!_scanDirty) return;
    if (!_wallVisible && !_reviewVisible) {
      _cancelPreview();
    } else if (_previewTimer == null) {
      _requestPreview();
    }
  }

  void _onChange([String? workId]) {
    if (_disposed) return;
    if (!_scan.active) {
      unawaited(reload());
      return;
    }
    _scanDirty = true;
    if (workId != null) _changedIds.add(workId);
    if (_wallVisible || _reviewVisible) {
      // 只从本窗口的第一次提交开始计时，连续入库不会推迟到整个任务结束。
      _previewTimer ??= Timer(const Duration(milliseconds: 500), _requestPreview);
    }
  }

  void _cancelPreview() {
    _previewTimer?.cancel();
    _previewTimer = null;
    _previewRequested = false;
  }

  void _requestPreview() {
    _previewTimer = null;
    if (_disposed || _reloadRequested) return;
    _previewRequested = true;
    _reloadFuture ??= Future<void>.microtask(_drainReloads);
  }

  /// 核对存储变更，必要时重算可见作品墙与待复核列表。
  Future<void> reload() {
    if (_disposed) return Future<void>.value();
    _cancelPreview();
    _reloadRequested = true;
    // 同一轮请求共享一次加载；加载期间的新变更必须在下一轮重新读取。
    return _reloadFuture ??= Future<void>.microtask(_drainReloads);
  }

  /// 手动重试共享正在处理的请求。数据变更仍通过 [reload] 追读。
  Future<void> retryRead() => _reloadFuture ?? reload();

  Future<void> _drainReloads() async {
    try {
      while ((_reloadRequested || _previewRequested) && !_disposed) {
        final preview = _previewRequested && _scan.active && _hasSuccessfulRead && _readFailure == null;
        final scan = _scanDirty || _scan.active;
        final ids = preview ? Set<String>.of(_changedIds) : null;
        _changedIds.clear();
        _reloadRequested = false;
        _previewRequested = false;
        if (!_scan.active) _scanDirty = false;
        await _reloadOnce(scan: scan, changedIds: ids);
      }
    } finally {
      _reloadFuture = null;
    }
  }

  // 作品的徽标负缓存来自独立缓存库，任一连接处于事务中都不能复用。
  ({Object catalog, Object cache})? _readSnapshot() {
    final catalog = databases.library.engine.readSnapshotToken;
    if (catalog == null) return null;
    final cache = databases.cache.engine.readSnapshotToken;
    return cache == null ? null : (catalog: catalog, cache: cache);
  }

  // 缓存库只影响徽标负缓存，不改变作品归属、排序键或版本统计。
  void _applyLogoChanges(Map<String, Work> changes) {
    if (changes.isEmpty) return;
    if (_reviewWorks.any((work) => changes.containsKey(work.id))) {
      _reviewWorks = List<Work>.unmodifiable(_reviewWorks.map((work) => changes[work.id] ?? work));
    }
    if (_allVisibleItems.any((item) => changes.containsKey(item.work.id))) {
      _allVisibleItems = List<WorkLibraryItem>.unmodifiable(
        _allVisibleItems.map((item) {
          final updated = changes[item.work.id];
          return updated == null ? item : item.withUpdatedWork(updated);
        }),
      );
      _recomputeDisplayedItems();
    }
  }

  Future<void> _reloadOnce({required bool scan, required Set<String>? changedIds}) async {
    if (_disposed) return;
    try {
      final before = _readSnapshot();
      final previous = _loadedSnapshot;
      if (before != null && previous != null && before.catalog == previous.catalog) {
        // 让本轮排队的写入先执行，再核对快照。保持显式刷新时的界面通知。
        await Future<void>.value();
        if (_disposed) return;
        final changes = before.cache == previous.cache
            ? null
            : _repository.changedLogoNegatives(_allVisibleItems.map((item) => item.work).followedBy(_reviewWorks));
        if (before == _readSnapshot()) {
          if (changes != null) _applyLogoChanges(changes);
          _loadedSnapshot = before;
          notifyListeners();
          return;
        }
      }
      _loadedSnapshot = null;
      final (catalog, orderMetadata) = await _repository.readCommitted(
        () => (databases.library.engine.readSnapshotToken, databases.library.works.listOrderMetadata()),
      );
      final updated = {for (final rec in orderMetadata) rec.id.value: rec.updatedAtMs};
      final sources = await _repository.getMediaSources();
      if (_disposed) return;
      final sourcesById = <String, MediaSource>{for (final s in sources) s.id: s};
      final rawWall = <WorkLibraryItem>[];
      final review = <Work>[];
      if (changedIds != null) {
        // 拆分与合并可能同时改变其他作品，时间戳相同的覆盖写由提交回调补足。
        for (final entry in updated.entries) {
          if (_updatedAtByWorkId[entry.key] != entry.value) changedIds.add(entry.key);
        }
        bool keep(String id) => updated.containsKey(id) && !changedIds.contains(id);
        for (final item in _allVisibleItems) {
          if (!keep(item.work.id)) continue;
          rawWall.add(item.crossSourceBadgeLabel == null ? item : item.withCrossSourceBadge(null));
        }
        review.addAll(_reviewWorks.where((work) => keep(work.id)));
      }
      if (scan) {
        // 收尾必须覆盖没有单部通知的版本移动和删除。分批让出事件循环，最后一次性发布。
        final ids = (changedIds ?? updated.keys).toList(growable: false);
        const step = 12;
        final budget = Stopwatch()..start();
        for (var i = 0; i < ids.length; i += step) {
          if (i > 0 && budget.elapsedMilliseconds >= 4) {
            await Future<void>.delayed(Duration.zero);
            if (_disposed) return;
            budget.reset();
          }
          final slice = await _repository.getLibrarySlice(ids.sublist(i, (i + step).clamp(0, ids.length)));
          if (_disposed) return;
          final byWork = <String, List<MediaVariant>>{};
          for (final variant in slice.variants) {
            (byWork[variant.workId] ??= []).add(variant);
          }
          await _appendWorks(slice.works, byWork, slice.mainIdsByWork, sourcesById, rawWall, review);
          if (_disposed) return;
        }
        rawWall.sort((a, b) {
          final time = (updated[b.work.id] ?? 0).compareTo(updated[a.work.id] ?? 0);
          return time != 0 ? time : a.work.id.compareTo(b.work.id);
        });
      } else {
        // 先发起两次后台读取，让首帧有机会绘制加载状态，再在本连接取作品与徽标。
        final (byWork, mainIds, works) = await (
          _repository.getLibraryVariantsByWork(),
          _repository.getMainEpisodeIdsByWork(),
          databases.library.engine.filePath == null ? _repository.getAllWorks() : Future(_repository.getAllWorks),
        ).wait;
        if (_disposed) return;
        // 文件由独立只读连接读取。若期间主库发生提交，不发布拼接自两次快照的卡片。
        if (catalog != null && catalog != databases.library.engine.readSnapshotToken) {
          _reloadRequested = true;
          return;
        }
        await _appendWorks(works, byWork, mainIds, sourcesById, rawWall, review, yieldBetweenBatches: true);
      }
      if (_disposed) return;
      if (!ChinesePinyinCollator.isLoaded &&
          (rawWall.any(
                (item) =>
                    ChinesePinyinCollator.needsTable(item.work.title) ||
                    item.releaseGroups.any(ChinesePinyinCollator.needsTable),
              ) ||
              review.any((work) => ChinesePinyinCollator.needsTable(work.title)))) {
        await ChinesePinyinCollator.prepare();
        if (_disposed) return;
      }
      final reviewWorks = _sortWorksByTitle(review);
      final visibleItems = annotateCrossSourceBadges(rawWall);
      _insertionOrder = {for (var i = 0; i < orderMetadata.length; i++) orderMetadata[i].id.value: i};
      _updatedAtByWorkId = updated;
      _sources = List<MediaSource>.unmodifiable(sources);
      _reviewWorks = reviewWorks;
      _allVisibleItems = List<WorkLibraryItem>.unmodifiable(visibleItems);
      _cachedYears = null;
      _cachedReleaseGroups = null;
      _recomputeDisplayedItems();
      // 预览未重读未变作品的版本和徽标，不能用它代替完整快照。
      if (changedIds == null && before != null && before == _readSnapshot()) _loadedSnapshot = before;
      _hasSuccessfulRead = true;
      _readFailure = null;
    } catch (error) {
      if (_disposed) return;
      _loadedSnapshot = null;
      _readFailure = _hasSuccessfulRead ? LibraryReadFailure.refresh : LibraryReadFailure.initial;
      diagnosticLog?.logEvent(
        subsystem: DiagnosticSubsystem.ui,
        code: 'library_reload_failed',
        severity: DiagnosticSeverity.error,
        message: '加载媒体库海报墙数据失败: ${DiagnosticTextSanitizer.redactForExport('$error')}',
        source: 'LibraryController.reload',
        context: <String, Object?>{'errorType': error.runtimeType.toString()},
      );
    }
    _isLoading = false;
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// 更新当前实时搜索词并重新过滤排序海报墙结果。
  void setSearchQuery(String query) {
    if (_searchQuery == query) return;
    _searchQuery = query;
    _applySearch();
    notifyListeners();
  }

  /// 切换排序字段并写入 `ScopedPrefsStore`。
  void setSortMode(LibrarySortMode mode) {
    if (_prefs.sortMode == mode) return;
    _updatePrefs(_prefs.copyWith(sortMode: mode));
  }

  /// 切换排序升降序并持久化。
  void setSortOrder(LibrarySortOrder order) {
    if (_prefs.sortOrder == order) return;
    _updatePrefs(_prefs.copyWith(sortOrder: order), directionOnly: true);
  }

  /// 翻转当前排序升降方向。
  void toggleSortOrder() {
    final nextOrder = _prefs.sortOrder == LibrarySortOrder.ascending
        ? LibrarySortOrder.descending
        : LibrarySortOrder.ascending;
    setSortOrder(nextOrder);
  }

  /// 设置或清除按发行年份筛选条件。
  void setYearFilter(int? year) {
    final next = year == null ? _prefs.copyWith(clearYearFilter: true) : _prefs.copyWith(yearFilter: year);
    _updatePrefs(next);
  }

  /// 设置或清除按压制组筛选条件。
  void setReleaseGroupFilter(String? group) {
    final clean = group?.trim();
    final next = (clean == null || clean.isEmpty)
        ? _prefs.copyWith(clearReleaseGroupFilter: true)
        : _prefs.copyWith(releaseGroupFilter: clean);
    _updatePrefs(next);
  }

  /// 设置或清除按媒体源 ID 筛选条件。
  void setSourceIdFilter(String? sourceId) {
    final clean = sourceId?.trim();
    final next = (clean == null || clean.isEmpty)
        ? _prefs.copyWith(clearSourceIdFilter: true)
        : _prefs.copyWith(sourceIdFilter: clean);
    _updatePrefs(next);
  }

  /// 切换是否仅看多版本或跨来源存在重复卡片的作品。
  void setOnlyMultiSource(bool value) {
    if (_prefs.onlyMultiSource == value) return;
    _updatePrefs(_prefs.copyWith(onlyMultiSource: value));
  }

  /// 清除全部筛选项与搜索关键词，恢复全量海报墙视图。
  void resetFilters({bool clearSearch = false}) {
    final clearedPrefs = _prefs.clearFiltersOnly().copyWith(
      sortMode: LibrarySortMode.libraryOrder,
      sortOrder: LibrarySortOrder.ascending,
    );
    final prefsChanged =
        _prefs.hasActiveFilters ||
        _prefs.sortMode != LibrarySortMode.libraryOrder ||
        _prefs.sortOrder != LibrarySortOrder.ascending;
    final searchChanged = clearSearch && _searchQuery.isNotEmpty;
    if (!prefsChanged && !searchChanged) return;
    if (clearSearch) {
      _searchQuery = '';
    }
    _updatePrefs(clearedPrefs);
  }

  /// 通知宿主视频全屏播放状态变化（开播时关闭桌面卡片离屏保活）。
  void setVideoPlaybackActive(bool active) {
    if (_videoPlaybackActive == active) return;
    _videoPlaybackActive = active;
    notifyListeners();
  }

  void _updatePrefs(LibraryPrefsState next, {bool directionOnly = false}) {
    final previous = _prefs;
    _prefs = next;
    scopedPrefs.write(LibraryFilterPrefs.slice, next);
    eventBus.publish(PrefsSliceChangedEvent(namespace: LibraryFilterPrefs.slice.namespace, occurredAtMs: _nowMs()));
    if (directionOnly && identical(_prefs, next) && identical(previous, _reversiblePrefs)) {
      // 搜索相关性分层不随方向反转，需用反转后的候选重新匹配。
      _replaceFilteredItems(_filteredSortedItems.reversed, reversible: true);
    } else {
      _recomputeDisplayedItems();
    }
    notifyListeners();
  }

  void _recomputeDisplayedItems() {
    final filtered = <WorkLibraryItem>[
      for (final item in _allVisibleItems)
        if (_matchesPrefsFilters(item)) item,
    ];

    final byEntry = _prefs.sortMode == LibrarySortMode.libraryOrder;
    final placed = byEntry && _placeByEntryOrder(filtered);
    if (!placed) filtered.sort(_compareItems);
    _replaceFilteredItems(filtered, reversible: placed || (byEntry && _hasStrictOrder(filtered)));
  }

  // 缺失的入库序号可能与首项并列，此时仍按原比较器处理，不反转并列项。
  bool _hasStrictOrder(List<WorkLibraryItem> items) {
    for (var i = 1; i < items.length; i++) {
      if (_compareItems(items[i - 1], items[i]) == 0) return false;
    }
    return true;
  }

  void _replaceFilteredItems(Iterable<WorkLibraryItem> items, {required bool reversible}) {
    _filteredSortedItems = List<WorkLibraryItem>.unmodifiable(items);
    _reversiblePrefs = reversible ? _prefs : null;
    _searchIndex = null;
    _applySearch();
  }

  void _applySearch() {
    _displayedItems = _searchQuery.trim().isEmpty
        ? _filteredSortedItems
        : (_searchIndex ??= LibrarySearchIndex<WorkLibraryItem>(
            items: _filteredSortedItems,
            workOf: (item) => item.work,
            releaseGroupsOf: (item) => item.releaseGroups,
          )).search(_searchQuery);
  }

  // 入库序号来自同一次读取的有序行号。过滤结果稀疏或元数据缺失时仍走比较排序。
  bool _placeByEntryOrder(List<WorkLibraryItem> items) {
    final count = _insertionOrder.length;
    if (items.length < 2) return true;
    // 每个命中项最多分摊八个临时槽位，少量命中时直接比较排序。
    if (count > items.length * 8) return false;
    final slots = List<WorkLibraryItem?>.filled(count, null);
    final ascending = _prefs.sortOrder == LibrarySortOrder.ascending;
    for (final item in items) {
      final position = _insertionOrder[item.work.id];
      if (position == null || position >= count) return false;
      final slot = ascending ? position : count - 1 - position;
      if (slots[slot] != null) return false;
      slots[slot] = item;
    }
    var next = 0;
    for (final item in slots) {
      if (item != null) items[next++] = item;
    }
    return true;
  }

  bool _matchesPrefsFilters(WorkLibraryItem item) {
    if (_prefs.yearFilter != null && item.work.year != _prefs.yearFilter) {
      return false;
    }
    final targetGroup = _prefs.releaseGroupFilter;
    if (targetGroup != null && targetGroup.isNotEmpty && !item.releaseGroups.contains(targetGroup)) {
      return false;
    }
    final targetSource = _prefs.sourceIdFilter;
    if (targetSource != null && targetSource.isNotEmpty && !item.sourceIds.contains(targetSource)) {
      return false;
    }
    if (_prefs.onlyMultiSource && item.maxEpisodeVariantCount <= 1) {
      return false;
    }
    return true;
  }

  int _compareItems(WorkLibraryItem a, WorkLibraryItem b) {
    final asc = _prefs.sortOrder == LibrarySortOrder.ascending;
    int primary = 0;

    switch (_prefs.sortMode) {
      case LibrarySortMode.libraryOrder:
        final ai = _insertionOrder[a.work.id] ?? 0;
        final bi = _insertionOrder[b.work.id] ?? 0;
        return asc ? ai.compareTo(bi) : bi.compareTo(ai);
      case LibrarySortMode.title:
        primary = ChinesePinyinCollator.compareNames(a.work.title, b.work.title);
        return asc ? primary : -primary;
      case LibrarySortMode.year:
        final ya = a.work.year;
        final yb = b.work.year;
        if (ya == null && yb == null) {
          primary = 0;
        } else if (ya == null) {
          return 1;
        } else if (yb == null) {
          return -1;
        } else {
          primary = asc ? ya.compareTo(yb) : yb.compareTo(ya);
        }
      case LibrarySortMode.score:
        final sa = a.work.bangumiScore ?? a.work.voteAverage;
        final sb = b.work.bangumiScore ?? b.work.voteAverage;
        if (sa == null && sb == null) {
          primary = 0;
        } else if (sa == null) {
          return 1;
        } else if (sb == null) {
          return -1;
        } else {
          primary = asc ? sa.compareTo(sb) : sb.compareTo(sa);
        }
      case LibrarySortMode.recent:
        final ta = _updatedAtByWorkId[a.work.id] ?? 0;
        final tb = _updatedAtByWorkId[b.work.id] ?? 0;
        primary = asc ? ta.compareTo(tb) : tb.compareTo(ta);
    }

    if (primary != 0) return primary;
    return ChinesePinyinCollator.compareNames(a.work.title, b.work.title);
  }

  Future<void> _appendWorks(
    List<Work> works,
    Map<String, List<MediaVariant>> byWork,
    Map<String, Set<String>> mainIds,
    Map<String, MediaSource> sources,
    List<WorkLibraryItem> wall,
    List<Work> review, {
    bool yieldBetweenBatches = false,
  }) async {
    for (final (index, work) in works.indexed) {
      if (yieldBetweenBatches && index > 0 && index % 12 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (_disposed) return;
      }
      final files = byWork[work.id] ?? const <MediaVariant>[];
      if (!ReleaseGroups.isLoaded && files.any((v) => v.assetKind == AssetKind.video)) {
        await ReleaseGroups.prepare();
        if (_disposed) return;
      }
      if (work.scrapeStatus == ScrapeStatus.matched || work.isManualLocked) {
        wall.add(
          _buildLibraryItem(
            work: work,
            variants: files,
            mainEpisodeIds: mainIds[work.id] ?? const <String>{},
            sourcesById: sources,
          ),
        );
      } else if (work.scrapeStatus == ScrapeStatus.needsReview ||
          (work.scrapeStatus == ScrapeStatus.unmatched && files.any((v) => v.assetKind == AssetKind.video))) {
        review.add(work);
      }
    }
  }

  WorkLibraryItem _buildLibraryItem({
    required Work work,
    required List<MediaVariant> variants,
    required Set<String> mainEpisodeIds,
    required Map<String, MediaSource> sourcesById,
  }) {
    final groups = <String>[];
    final seenGroups = <String>{};
    final sourceIds = <String>[];
    final seenSources = <String>{};
    final mainVideos = <String, List<MediaVariant>>{};
    var videoCount = 0;

    for (final v in variants) {
      if (seenSources.add(v.sourceId)) {
        sourceIds.add(v.sourceId);
      }
      if (v.assetKind != AssetKind.video) continue;
      videoCount++;

      final epId = v.episodeId;
      if (epId != null && epId.isNotEmpty && mainEpisodeIds.contains(epId)) {
        (mainVideos[epId] ??= []).add(v);
      }
      final group = BdripParser.extractReleaseGroup(v.fileName)?.trim() ?? '';
      if (group.isNotEmpty && seenGroups.add(group.toLowerCase())) {
        groups.add(group);
      }
    }

    final episodeCount = mainEpisodeIds.isEmpty ? videoCount : mainEpisodeIds.length;
    var maxEpVariants = 1;
    for (final videos in mainVideos.values) {
      // 单文件不可能产生多版本，只有同集存在多个文件时才收集版本证据。
      if (videos.length < 2) continue;
      final versions = <(String, String, String), _EditionGroupEvidence>{};
      for (final v in videos) {
        // 只合并同源且身份明确的同一物理文件，播放列表保留所有原记录。
        final remoteId = v.remoteFileId;
        final identity = remoteId != null && remoteId.trim().isNotEmpty
            ? (v.sourceId, 'remote', remoteId)
            : v.relativePath.trim().isNotEmpty
            ? (v.sourceId, 'path', v.relativePath)
            : (v.sourceId, 'variant', v.id);
        versions.putIfAbsent(identity, _EditionGroupEvidence.new).add(v);
      }
      final provenCount = _minimumDistinctEditions(versions.values);
      if (provenCount > maxEpVariants) maxEpVariants = provenCount;
    }

    final primarySource = sourceIds.isNotEmpty ? sourcesById[sourceIds.first] : null;

    return WorkLibraryItem(
      work: work,
      variants: List<MediaVariant>.unmodifiable(variants),
      episodeCount: episodeCount,
      releaseGroups: List<String>.unmodifiable(groups),
      maxEpisodeVariantCount: maxEpVariants,
      sourceIds: List<String>.unmodifiable(sourceIds),
      primarySourceKind: primarySource?.kind,
      primarySourceLabel: primarySource?.label,
    );
  }

  static int _minimumDistinctEditions(Iterable<_EditionGroupEvidence> editions) {
    final both = <(String, String)>{};
    final releaseOnly = <String>{};
    final subtitleOnly = <String>{};
    for (final edition in editions) {
      final release = edition.releases.singleOrNull;
      final subtitle = edition.subtitles.singleOrNull;
      if (release != null && subtitle != null) {
        both.add((release, subtitle));
      } else if (release != null) {
        releaseOnly.add(release);
      } else if (subtitle != null) {
        subtitleOnly.add(subtitle);
      }
    }

    // 单字段记录可与已知组合相容；余下两类也无法直接互证为不同版。
    for (final (release, subtitle) in both) {
      releaseOnly.remove(release);
      subtitleOnly.remove(subtitle);
    }
    return both.length + (releaseOnly.length > subtitleOnly.length ? releaseOnly.length : subtitleOnly.length);
  }

  List<Work> _sortWorksByTitle(Iterable<Work> works) {
    final list = works.toList(growable: false)..sort((a, b) => ChinesePinyinCollator.compareNames(a.title, b.title));
    return List<Work>.unmodifiable(list);
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelPreview();
    unawaited(_scanSub?.cancel());
    unawaited(_worksSub?.cancel());
    unawaited(_workEventSub?.cancel());
    unawaited(_sourceEventSub?.cancel());
    super.dispose();
  }
}

final class _EditionGroupEvidence {
  static final _revisionSuffix = RegExp(r'\s*(?:\[(?:v\d+|rev|remux|repack)\]|[\s_-]v\d+)$');
  static final _separators = RegExp(r'[\s._\-‐‑‒–—·]+');
  static final _wrapped = RegExp(r'^\[([^\[\]]+)\]$');
  static const _unknown = {'', 'unknown', 'na', 'n/a', 'null', 'none', '未知', '未识别', '无'};
  static const _languageOnly = {
    'chs',
    'cht',
    'sc',
    'tc',
    'jpsc',
    'jptc',
    'zho',
    'chi',
    'zh',
    'zhcn',
    'zhtw',
    'zhhans',
    'zhhant',
    'cjk',
    'jpn',
    'eng',
    '简',
    '繁',
    '简体',
    '繁体',
    '简中',
    '繁中',
    '中文字幕',
  };

  final releases = <String>{};
  final subtitles = <String>{};

  void add(MediaVariant variant) {
    final release = _normalizedGroup(variant.releaseGroup);
    final subtitle = _normalizedGroup(variant.subtitleGroup);
    if (release != null) releases.add(release);
    if (subtitle != null && !_languageOnly.contains(subtitle)) {
      subtitles.add(subtitle);
    }
  }

  static String? _normalizedGroup(String? raw) {
    if (raw == null) return null;
    final folded = String.fromCharCodes(
      raw.runes.map((rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune),
    ).trim().toLowerCase();
    final stripped = folded.replaceFirst(_revisionSuffix, '').trim();
    final group = (_wrapped.firstMatch(stripped)?.group(1) ?? stripped).replaceAll(_separators, '');
    return _unknown.contains(group) ? null : group;
  }
}
