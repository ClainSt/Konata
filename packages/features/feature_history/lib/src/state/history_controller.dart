import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../data/history_timeline_models.dart';

/// 播放记录批量多选模式的目标动作分类。
enum HistorySelectionAction {
  /// 批量清理或软删除选中的播放记录。
  deleteRecords,

  /// 批量将选中的播放记录标记为已看完或已听完。
  markCompleted,
}

/// 播放记录时间轴业务控制器（状态层严格保持零 Riverpod）。
///
/// 监听播放记录与作品库变更，组装自然日作品时间轴，
/// 处理搜索过滤、点击续播路由跳转、作品详情跳转、标记完播与单条/批量/清空软删除墓碑。
final class HistoryController extends ChangeNotifier {
  static final _cueHistoryId = RegExp(r'^cd::(.+)(#cue:|::track_)(\d+)$');

  /// 创建播放记录控制器。
  HistoryController({
    required this._databases,
    required this._navigator,
    required this._diagnosticLog,
    this._sourceDeviceId = '',
    DateTime Function()? clock,
    int recentLimit = 500,
    HistoryMediaFilter initialFilter = HistoryMediaFilter.all,
  }) : _clock = clock ?? DateTime.now,
       _filter = initialFilter {
    // 首屏同步加载，两张表订阅时的初始通知无需重复构建时间轴。
    refresh(limit: recentLimit);
    _recentSub = _databases.userState.playbackRecords
        .watchChanges()
        .skip(1)
        .listen((_) => _onStorageChange());
    _worksSub = _databases.library.engine
        .watchQuery<void>(
          tables: const {
            WorksSchema.table,
            EpisodesSchema.table,
            MediaVariantsSchema.table,
          },
          query: (_) {},
        )
        .skip(1)
        .listen((_) => _onStorageChange());
  }

  final KonataDatabaseBundle _databases;
  final AppNavigator _navigator;
  final DiagnosticLogPort _diagnosticLog;
  final String _sourceDeviceId;
  late int _recentLimit;
  bool _hasOlderRecords = false;

  /// 当前窗口外是否仍有播放记录，按需扩展，避免首屏加载全部历史。
  bool get hasOlderRecords => _hasOlderRecords;

  void loadOlderRecords() {
    if (_hasOlderRecords && !_disposed) refresh(limit: _recentLimit + 500);
  }

  final DateTime Function() _clock;

  late final StreamSubscription<void> _recentSub;
  late final StreamSubscription<void> _worksSub;
  bool _disposed = false;
  bool _visible = true;
  bool _refreshPending = false;
  int _recordsRevision = -1;
  int _libraryRevision = -1;

  /// 标签休眠期间只记录变动。页面恢复时合并其间的播放进度和媒体库更新。
  void setTimelineVisible(bool visible) {
    if (_disposed || visible == _visible) return;
    _visible = visible;
    if (visible && _refreshPending) {
      // 让页面先完成依赖切换，避免在布局阶段通知其他监听者。
      scheduleMicrotask(_onStorageChange);
    }
  }

  void _onStorageChange() {
    if (_disposed) return;
    _refreshPending = !_visible;
    if (!_visible) return;
    // 连续事务会排队投递多个通知。首次重读已包含后续提交，避免对同一份数据重复分组。
    if (_recordsRevision != _databases.userState.engine.changeBus.revision) {
      refresh(limit: _recentLimit);
    } else if (_libraryRevision !=
        _databases.library.engine.changeBus.revision) {
      _rebuildGroups();
    }
  }

  List<PlaybackRecordEntity> _latestRecords = const <PlaybackRecordEntity>[];
  Map<WorkId, WorkRecord> _worksById = const <WorkId, WorkRecord>{};
  Map<EpisodeId, EpisodeRecord> _episodesById =
      const <EpisodeId, EpisodeRecord>{};
  Map<VariantId, MediaVariantRecord> _variantsById =
      const <VariantId, MediaVariantRecord>{};
  Map<WorkId, int> _mainEpisodeCounts = const <WorkId, int>{};

  HistoryMediaFilter _filter;
  String _searchQuery = '';
  List<HistoryDayGroup> _dayGroups = const <HistoryDayGroup>[];
  final Set<String> _expandedGroupKeys = <String>{};
  bool _isSelectionMode = false;
  HistorySelectionAction _selectionAction =
      HistorySelectionAction.deleteRecords;
  final Set<String> _selectedRecordIds = <String>{};

  /// 当前激活的媒体类型筛选标签。
  HistoryMediaFilter get filter => _filter;

  /// 当前搜索关键词。
  String get searchQuery => _searchQuery;

  /// 当前按自然日及作品聚合后的时间轴分组列表。
  List<HistoryDayGroup> get dayGroups => _dayGroups;

  /// 全部未删除的原始记录条数。
  int get totalCount => _latestRecords.length;

  /// 未删除视频记录条数。
  int get videoCount => _latestRecords
      .where(
        (rec) => !HistoryTimelineGrouper.resolveIsAudio(
          rec,
          _variantsById[rec.variantId],
        ),
      )
      .length;

  /// 未删除音频记录条数。
  int get audioCount => _latestRecords
      .where(
        (rec) => HistoryTimelineGrouper.resolveIsAudio(
          rec,
          _variantsById[rec.variantId],
        ),
      )
      .length;

  /// 当前所有已展开的复合作品卡片分组键。
  Set<String> get expandedGroupKeys =>
      Set<String>.unmodifiable(_expandedGroupKeys);

  /// 是否处于批量多选编辑模式。
  bool get isSelectionMode => _isSelectionMode;

  /// 当前多选模式的主动作倾向（删除记录或标记完播）。
  HistorySelectionAction get selectionAction => _selectionAction;

  /// 当前多选状态下勾选的记录主键集合。
  Set<String> get selectedRecordIds =>
      Set<String>.unmodifiable(_selectedRecordIds);

  /// 所有未删除记录集合是否为空（未过滤前）。
  bool get hasAnyRecords => _latestRecords.isNotEmpty;

  /// 查询指定聚合卡片是否处于展开状态。
  bool isGroupExpanded(String groupKey) =>
      _expandedGroupKeys.contains(groupKey);

  /// 更新媒体筛选类型。
  void setFilter(HistoryMediaFilter next) {
    if (_filter == next) {
      return;
    }
    _filter = next;
    _isSelectionMode = false;
    _selectedRecordIds.clear();
    _rebuildGroups(refreshMetadata: false);
  }

  /// 更新搜索关键词。
  void setSearchQuery(String next) {
    if (_searchQuery == next) {
      return;
    }
    _searchQuery = next;
    _rebuildGroups(refreshMetadata: false);
  }

  /// 切换指定作品聚合分组卡片的展开或收起状态。
  void toggleGroupExpanded(String groupKey) {
    if (!_expandedGroupKeys.add(groupKey)) {
      _expandedGroupKeys.remove(groupKey);
    }
    _safeNotify();
  }

  /// 进入批量多选模式，可选同时预选中一条记录并指定动作类型。
  void enterSelectionMode({
    String? initialRecordId,
    HistorySelectionAction action = HistorySelectionAction.deleteRecords,
  }) {
    _isSelectionMode = true;
    _selectionAction = action;
    _selectedRecordIds.clear();
    if (initialRecordId != null && initialRecordId.isNotEmpty) {
      _selectedRecordIds.add(initialRecordId);
    }
    _safeNotify();
  }

  /// 退出批量多选模式并清空勾选状态。
  void exitSelectionMode() {
    if (!_isSelectionMode && _selectedRecordIds.isEmpty) {
      return;
    }
    _isSelectionMode = false;
    _selectionAction = HistorySelectionAction.deleteRecords;
    _selectedRecordIds.clear();
    _safeNotify();
  }

  /// 切换单条记录在多选状态下的勾选标记。
  void toggleRecordSelected(String recordId) {
    if (!_selectedRecordIds.add(recordId)) {
      _selectedRecordIds.remove(recordId);
    }
    _safeNotify();
  }

  /// 勾选当前时间轴展示中的所有记录。
  void selectAllVisible() {
    if (!_isSelectionMode) {
      _isSelectionMode = true;
    }
    for (final day in _dayGroups) {
      for (final work in day.works) {
        for (final item in work.items) {
          _selectedRecordIds.add(item.record.id);
        }
      }
    }
    _safeNotify();
  }

  /// 点击续播，按记录类型跳转至对应播放器路由。
  Future<void> resumePlayback(HistoryEntryView entry) async {
    try {
      if (entry.isAudio) {
        final record = entry.record;
        final match = _cueHistoryId.firstMatch(record.episodeId.value);
        final track = match == null ? null : int.tryParse(match.group(3)!);
        var variantId = record.variantId;
        // 旧版把清单主键写进历史标识，物理版本字段可能指向另一音频入口。
        if (match != null && match.group(2) == '::track_' && track != null) {
          final cue = _databases.library.mediaVariants.findById(
            VariantId.trusted(match.group(1)!),
          );
          if (cue != null &&
              cue.workId == record.workId &&
              cue.assetKind == AssetKind.cdAlbum &&
              KonataMediaExtensions.isCueSheetFile(cue.fileName)) {
            variantId = cue.id;
          }
        }
        await _navigator.openAudioPlayer(
          workId: record.workId,
          variantId: variantId,
          initialCueTrackIndex: track,
          initialPositionSeconds: record.isCompleted
              ? 0
              : record.positionSeconds,
        );
        return;
      }
      await _navigator.openVideoPlayer(
        workId: entry.record.workId,
        episodeId: entry.record.episodeId,
        variantId: entry.record.variantId,
      );
    } catch (error, stackTrace) {
      _diagnosticLog.logError(
        subsystem: DiagnosticSubsystem.ui,
        code: 'HISTORY_RESUME_NAVIGATION_FAILED',
        message: '打开续播页面失败',
        error: error,
        stackTrace: stackTrace,
        severity: DiagnosticSeverity.warn,
        source: 'HistoryController',
      );
      rethrow;
    }
  }

  /// 跳转至关联作品详情页。
  Future<void> openWorkDetail(WorkId workId) async {
    await _navigator.openWorkDetail(workId);
  }

  /// 将单条播放记录标记为已看完或已听完（同步写回数据库更新时间）。
  void markRecordCompleted(String recordId) {
    _markRecordIdsCompleted(<String>{recordId});
  }

  /// 将作品分组下的全部记录批量标记为已看完或已听完。
  void markGroupCompleted(HistoryWorkGroupEntry group) {
    final ids = group.items
        .map((e) => e.record.id)
        .where((id) => id.isNotEmpty)
        .toSet();
    if (ids.isEmpty) return;
    _markRecordIdsCompleted(ids);
  }

  /// 将当前多选勾选的全部播放记录批量标记为已完成并退出多选模式。
  void markSelectedCompleted() {
    if (_selectedRecordIds.isEmpty) {
      exitSelectionMode();
      return;
    }
    final targets = Set<String>.of(_selectedRecordIds);
    _isSelectionMode = false;
    _selectionAction = HistorySelectionAction.deleteRecords;
    _selectedRecordIds.clear();
    _markRecordIdsCompleted(targets);
  }

  void _markRecordIdsCompleted(Set<String> targetIds) {
    final nowMs = _clock().toUtc().millisecondsSinceEpoch;
    final records = _databases.userState.playbackRecords;
    // 写入使用选中的稳定主键，最近记录窗口只用于重新呈现时间轴。
    final (nextRecords, changedCount) = _databases.userState.engine
        .runTransaction((tx) {
          final count = records.markCompletedInTx(
            tx,
            recordIds: targetIds,
            updatedAtMs: nowMs,
            sourceDeviceId: _sourceDeviceId,
          );
          return (records.listRecent(limit: _recentLimit + 1), count);
        });
    _acceptWindow(nextRecords);
    _rebuildGroups();
    _diagnosticLog.logEvent(
      subsystem: DiagnosticSubsystem.ui,
      code: 'HISTORY_MARK_COMPLETED',
      message: '已标记 $changedCount 条播放记录为已完播',
      source: 'HistoryController',
    );
  }

  /// 软删除单条播放记录（写入带时间戳墓碑，支持跨设备同步）。
  void softDeleteRecord(String recordId) {
    _softDeleteIds({recordId});
  }

  /// 软删除同一自然日内某作品分组下的全部记录。
  void softDeleteGroup(HistoryWorkGroupEntry group) {
    _softDeleteIds({
      for (final item in group.items) item.record.id,
    }, groupKey: group.groupKey);
  }

  /// 批量软删除当前选中的所有播放记录并退出多选模式。
  void softDeleteSelected() {
    if (_selectedRecordIds.isEmpty) {
      exitSelectionMode();
      return;
    }
    _softDeleteIds(Set.of(_selectedRecordIds), exitSelection: true);
  }

  void _softDeleteIds(
    Set<String> targets, {
    String? groupKey,
    bool exitSelection = false,
  }) {
    final count = _databases.userState.playbackRecords.softDeleteActiveIds(
      targets,
      deletedAtMs: _clock().toUtc().millisecondsSinceEpoch,
      sourceDeviceId: _sourceDeviceId,
    );
    _selectedRecordIds.removeAll(targets);
    if (groupKey != null) _expandedGroupKeys.remove(groupKey);
    if (exitSelection) _isSelectionMode = false;
    // 未命中有效行时不会收到变更通知，仍需同步当前窗口。
    if (count == 0) {
      refresh(limit: _recentLimit);
      return;
    }
    _latestRecords = _latestRecords
        .where((rec) => !targets.contains(rec.id))
        .toList(growable: false);
    _rebuildGroups(refreshMetadata: false);
  }

  /// 清空全部播放记录（写入全量软删除墓碑，绝不删减物理媒体文件）。
  void clearAllHistory() {
    final nowMs = _clock().toUtc().millisecondsSinceEpoch;
    _databases.userState.playbackRecords.clearAll(
      deletedAtMs: nowMs,
      sourceDeviceId: _sourceDeviceId,
    );
    _isSelectionMode = false;
    _selectedRecordIds.clear();
    _expandedGroupKeys.clear();
    _hasOlderRecords = false;
    _latestRecords = const <PlaybackRecordEntity>[];
    _rebuildGroups(refreshMetadata: false);
    _diagnosticLog.logEvent(
      subsystem: DiagnosticSubsystem.ui,
      code: 'HISTORY_CLEARED_TOMBSTONE',
      message: '已软删除清空全部播放记录',
      source: 'HistoryController',
    );
  }

  /// 主动从数据库重新拉取最新播放记录与作品元数据。
  void refresh({int limit = 500}) {
    _recentLimit = RangeError.checkNotNegative(limit, 'limit');
    _acceptWindow(
      _databases.userState.playbackRecords.listRecent(limit: limit + 1),
    );
    _rebuildGroups();
  }

  void _acceptWindow(List<PlaybackRecordEntity> rows) {
    _recordsRevision = _databases.userState.engine.changeBus.revision;
    _hasOlderRecords = rows.length > _recentLimit;
    _latestRecords = _hasOlderRecords ? rows.sublist(0, _recentLimit) : rows;
  }

  @override
  void dispose() {
    _disposed = true;
    _recentSub.cancel();
    _worksSub.cancel();
    super.dispose();
  }

  void _rebuildGroups({bool refreshMetadata = true}) {
    if (_disposed) {
      return;
    }

    if (refreshMetadata) {
      final library = _databases.library;
      final neededWorkIds = _latestRecords.map((r) => r.workId).toSet();
      _worksById = library.works.findByIds(neededWorkIds, includeDeleted: true);
      _episodesById = library.episodes.findByIds(
        _latestRecords.map((r) => r.episodeId),
      );
      _variantsById = library.mediaVariants.findByIds(
        _latestRecords.map((r) => r.variantId),
      );
      _mainEpisodeCounts = library.episodes.countMainByWorkIds(neededWorkIds);
      _libraryRevision = library.engine.changeBus.revision;
    }

    _dayGroups = HistoryTimelineGrouper.buildGroups(
      records: _latestRecords,
      worksById: _worksById,
      episodesById: _episodesById,
      variantsById: _variantsById,
      mainEpisodeCounts: _mainEpisodeCounts,
      filter: _filter,
      query: _searchQuery,
      now: _clock(),
    );

    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }
}
