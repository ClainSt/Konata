part of 'work_detail_controller.dart';

extension _WorkDetailControllerLoading on WorkDetailController {
  void _invalidateCatalog() {
    _catalogToken = null;
    _catalogGeneration++;
  }

  Future<WorkDetailBundle?> _readDetail([WorkDetailBundle? reuse]) => DetailBundleLoader.loadBundle(
    workId: workId,
    repository: _repository,
    platform: _platform,
    detailTabs: _detailTabs,
    detailActions: _detailActions,
    isCancelled: () => _disposed,
    unchangedCatalog: reuse,
  );

  Future<WorkDetailBundle?> _load() async {
    if (_disposed) return null;
    if (_isLoadingNow) {
      _reloadPending = true;
      return _bundle;
    }
    _isLoadingNow = true;
    final manual = _manualRequested;
    _manualRequested = false;
    try {
      final engine = _catalogEngine;
      WorkDetailBundle? nextBundle;
      var canRetry = manual;
      while (true) {
        var token = engine?.readSnapshotToken;
        if (manual && engine != null && token == null) {
          token = await engine.readCommittedSnapshot(() => engine.readSnapshotToken);
          if (_disposed) return null;
        }
        if (engine != null && token == null) {
          _scheduleReload(playbackOnly: true);
          return _bundle;
        }
        final generation = _catalogGeneration;
        final reuse = token != null && token == _catalogToken ? _bundle : null;
        nextBundle = await _readDetail(reuse);
        if (_disposed) return null;
        if (engine == null || (generation == _catalogGeneration && token == engine.readSnapshotToken)) {
          _catalogToken = nextBundle == null ? null : token;
          break;
        }

        // 手动刷新遇到并发改名或删除时立即重读一次。连续写入则等到防抖结束。
        _catalogToken = null;
        if (_reloadPending) return _bundle;
        if (!canRetry) {
          _scheduleReload(playbackOnly: true);
          return _bundle;
        }
        canRetry = false;
        _reloadDebounceTimer?.cancel();
      }
      _bundle = nextBundle;
      _isLoading = false;
      _loadError = null;
      _notifyIfActive();

      _refreshBackground();
      return nextBundle;
    } catch (error, stackTrace) {
      developer.log('加载作品详情聚合包失败', name: 'konata.work_detail_controller', error: error, stackTrace: stackTrace);
      if (!_disposed) {
        _catalogToken = null;
        _isLoading = false;
        _loadError = error;
        _notifyIfActive();
      }
      return null;
    } finally {
      _isLoadingNow = false;
      if (_reloadPending && !_disposed) {
        _reloadPending = false;
        _reloadDebounceTimer?.cancel();
        unawaited(_load());
      }
    }
  }

  void _refreshBackground() {
    if (_disposed || !autoStartWarmupAndBackfill) return;
    _background.refresh(_bundle, _displayPreferences, selectingFrames: _frameSelections > 0);
    final current = _bundle;
    if (current != null && current.seriesMembers.length > 1 && _displayPreferences.showMainHeroBackdrop) {
      unawaited(_resolveSeriesBackdrop(current, _catalogGeneration));
    }
  }

  Future<void> _resolveSeriesBackdrop(WorkDetailBundle target, int generation) async {
    final path = await _artworkOptionsService.resolveSeriesBackdrop(target.work, target.seriesMembers);
    if (_disposed ||
        !identical(_bundle, target) ||
        generation != _catalogGeneration ||
        !_displayPreferences.showMainHeroBackdrop ||
        path == null) {
      return;
    }
    if (target.applySeriesBackdrop(path)) _notifyIfActive();
  }

  Future<bool> _backfill(WorkDetailBundle current, bool Function() obsolete) async {
    if (_disposed || _frameSelections > 0 || !_displayPreferences.showEpisodeStillThumbnails || obsolete()) {
      return false;
    }
    if (!MainEpisodeFrameBackfillService.shouldBackfillMainEpisodeFrames(
      work: current.work,
      episodes: current.episodes,
      variants: current.variants,
      sourcesById: current.sourcesById,
    )) {
      return false;
    }
    return _frameBackfillService.backfillMissingMainVisuals(
      work: current.work,
      episodes: current.episodes,
      variants: current.variants,
      sourcesById: current.sourcesById,
      isCancelled: () =>
          _disposed || _frameSelections > 0 || !_displayPreferences.showEpisodeStillThumbnails || obsolete(),
    );
  }

  void _scheduleRescrapeAutoDismiss() {
    if (_disposed) return;
    _rescrapeDismissTimer?.cancel();
    _rescrapeDismissTimer = Timer(const Duration(seconds: 4), () {
      if (!_disposed && (_rescrapeState is WorkRescrapeSucceeded || _rescrapeState is WorkRescrapeFailed)) {
        _setRescrapeState(const WorkRescrapeIdle());
      }
    });
  }

  void _setRescrapeState(WorkRescrapeState next) {
    if (_disposed) return;
    _rescrapeState = next;
    _notifyIfActive();
  }

  /// 仅从当前可见的正片和特典中选取视频，按原归属作品解析共享项。
  List<DetailFrameSource> _episodeSources(Iterable<String> ids) {
    final current = _bundle;
    if (_disposed || current == null || !_displayPreferences.showEpisodeStillThumbnails) return [];
    final owners = {for (final w in current.seriesMembers) w.id: w, current.work.id: current.work};
    final episodes = {for (final e in current.episodes) e.id: e};
    return [
      for (final id in ids.toSet())
        if (episodes[id] case final ep?)
          if (ep.category == EpisodeCategory.extra || ep.workId == current.work.id)
            if (owners[ep.workId] case final work?)
              ...DetailFrameSource.select(
                work,
                [ep],
                current.variantsForEpisode(id),
                current.sourcesById,
                category: ep.category,
              ),
    ];
  }

  Work _artworkTarget(Work? expected) {
    final work = expected ?? _bundle?.work;
    if (work == null) throw StateError('作品信息尚未加载');
    if (work.id != workId.value) throw ScrapeWorkConflict(workId.value);
    return work;
  }

  void _scheduleReload({bool playbackOnly = false}) {
    if (_disposed) return;
    // 通知到达时立即失效，后续进度事件即使重置防抖或排队也不能覆盖完整刷新。
    if (!playbackOnly) _invalidateCatalog();
    _reloadDebounceTimer?.cancel();
    _reloadDebounceTimer = Timer(const Duration(milliseconds: 80), () {
      if (!_disposed) {
        unawaited(_load());
      }
    });
  }
}
