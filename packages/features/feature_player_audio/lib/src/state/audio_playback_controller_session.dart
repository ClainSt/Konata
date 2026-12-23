part of 'audio_playback_controller.dart';

extension _AudioPlaybackControllerSession on AudioPlaybackController {
  Future<void> _setDesktopMiniWindow(bool enabled) async {
    if (_desktopWindowTransition != null) throw StateError('窗口正在切换，请重试');
    final snapshot = _snapshotNotifier.value;
    if (enabled && snapshot.desktopMiniLayoutPending) {
      throw StateError('请先恢复桌面窗口');
    }
    if (snapshot.layoutDesktopMiniWindow == enabled) return;
    final transition = Completer<void>();
    _desktopWindowTransition = transition;
    try {
      if (enabled) {
        _updateSnapshot(_snapshotNotifier.value.copyWith(desktopMiniLayoutPending: true));
        try {
          await _enterDesktopAudioMiniWindow(width: 72, height: 72);
        } catch (error, stackTrace) {
          _recordError(
            code: 'desktop_audio_mini_enter_failed',
            message: '进入桌面音频小窗失败',
            error: error,
            stackTrace: stackTrace,
          );
          try {
            await _windowPort.exitDesktopMiniWindow();
            if (!_disposed) {
              _updateSnapshot(_snapshotNotifier.value.copyWith(desktopMiniLayoutPending: false));
            }
          } catch (restoreError, restoreStack) {
            _recordError(
              code: 'desktop_audio_mini_restore_failed',
              message: '桌面音频小窗恢复失败',
              error: restoreError,
              stackTrace: restoreStack,
            );
          }
          Error.throwWithStackTrace(error, stackTrace);
        }
      } else {
        await _windowPort.exitDesktopMiniWindow();
      }
      if (!_disposed) {
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(isDesktopMiniWindow: enabled, desktopMiniLayoutPending: false),
        );
      }
    } finally {
      _desktopWindowTransition = null;
      transition.complete();
    }
  }

  Future<void> _enterDesktopAudioMiniWindow({required double width, required double height}) {
    final port = _windowPort;
    if (port is DesktopAudioMiniWindowPort) {
      return (port as DesktopAudioMiniWindowPort).enterDesktopAudioMiniWindow(width: width, height: height);
    }
    return port.enterDesktopMiniWindow(width: width, height: height);
  }

  Future<void> _finishClose(Completer<void> operation) async {
    try {
      await _stopAndClose();
      operation.complete();
    } catch (error, stackTrace) {
      operation.completeError(error, stackTrace);
    } finally {
      _closeOperation = null;
    }
  }

  Future<void> _stopAndClose() async {
    await _desktopWindowTransition?.future;
    if (_disposed) return;
    if (_snapshotNotifier.value.layoutDesktopMiniWindow) {
      await _setDesktopMiniWindow(false);
    }
    await _persistPlaybackHistory(force: true);
    _cueBoundaryTimer?.cancel();
    _cueBoundaryTimer = null;
    _microFadeDriver.cancel();
    _mediaOpenSeq++;
    for (final domain in PlaybackTaskDomain.values) {
      _engine.cancelTaskDomain(domain);
    }
    _clearPrefetchTracking(releaseBridge: true);
    await _releaseCurrentClient();
    _engine.resetSession(stage: PlaybackStageKind.audio);
    _assets.releaseCueHeader();

    _collectionEpoch++;
    _activeWork = null;
    _binding = null;
    _loadedPhysicalItem = null;
    _rawDurationSeconds = 0.0;
    _lastConfirmedAudioPosSeconds = 0.0;
    _lastSyncedLyricSignature = null;

    _playingNotifier.value = false;
    _activeNotifier.value = false;
    _positionNotifier.value = Duration.zero;
    _durationNotifier.value = Duration.zero;
    _updateSnapshot(
      AudioPlaybackSnapshot(
        loopMode: _preferences.read().loopMode,
        volume: _preferences.read().defaultVolume,
        isMuted: _preferences.read().isMuted,
        audiophileSafetyState: _safetyCoordinator.deviceSafetyState,
        audiophilePlan: _safetyCoordinator.compilePlan(
          _effectiveAudiophilePrefs(_preferences.read()),
          upstreamDspFilters: _buildUpstreamDspFilters(_preferences.read()),
        ),
      ),
    );
    _clearLyrics();
    await _androidMediaSessionPort?.stopSession();
  }

  void _updateSnapshot(AudioPlaybackSnapshot next, {_StageRefresh refresh = _StageRefresh.full}) {
    if (_disposed) return;
    final previous = _snapshotNotifier.value;
    // 建队和分轨变更产生新布局，只有控制器内部的标签补全保留布局标识。
    if (next.queue is! _PublishedAudioQueue && next.queue.isNotEmpty) {
      next = next.copyWith(queue: _PublishedAudioQueue(next.queue));
    }
    if (!identical(previous.expandedCuePaths, next.expandedCuePaths)) {
      next = next.copyWith(expandedCuePaths: Set.unmodifiable(next.expandedCuePaths));
    }
    if (previous.currentItem?.variantId != next.currentItem?.variantId && identical(previous.cover, next.cover)) {
      // 切换物理音轨时不可沿用上一张专辑图；等待当前曲目的封面解析。
      next = next.copyWith(cover: const EmptyAudioCover(), clearCoverVariantTag: true);
    }
    _snapshotNotifier.value = next;
    if (_disposed) return;
    _volumeNotifier.value = (volume: snapshot.volume, isMuted: snapshot.isMuted);
    _desktopMiniLayoutNotifier.value = snapshot.layoutDesktopMiniWindow;
    if (refresh != _StageRefresh.none) {
      _stageRevision.value++;
      if (_disposed) return;
    }
    if (refresh == _StageRefresh.full) {
      _stageContentRevision.value++;
      if (_disposed) return;
      if (previous.currentItem?.itemId != next.currentItem?.itemId ||
          previous.currentItem?.title != next.currentItem?.title ||
          !identical(previous.cover, next.cover) ||
          previous.coverVariantTag != next.coverVariantTag ||
          previous.layoutDesktopMiniWindow != next.layoutDesktopMiniWindow) {
        _miniBarRevision.value++;
      }
    }
    if (_disposed) return;
    _notifyIfActive();
  }
}
