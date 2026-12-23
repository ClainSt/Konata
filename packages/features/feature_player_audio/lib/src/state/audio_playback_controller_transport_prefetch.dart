part of 'audio_playback_controller.dart';

extension _AudioPlaybackControllerPrefetch on AudioPlaybackController {
  Future<_PreparedAudioTarget?> _prepareAudioTarget({
    required AudioQueueItem item,
    required bool Function() isCurrent,
  }) async {
    final physicalPath = AudioPlaybackQueueBuilder.resolvePhysicalMediaPath(item);
    final gateway = await _gatewayFactory.create(item.source);
    // 注册成功前网关由本次准备任务持有，成功后由流会话负责释放。
    var transferred = false;
    var preparationFailed = false;
    try {
      if (!isCurrent()) return null;
      if (gateway is LocalSourceGateway) {
        return (uri: gateway.resolveAbsolutePath(physicalPath), token: null);
      }
      if (gateway is! ByteRangeReadableGateway) {
        throw StateError('媒体源网关不支持按区间流式读取: ${item.source.label}');
      }
      if (gateway is PlaybackConnectionWarmupGateway) {
        await (gateway as PlaybackConnectionWarmupGateway).warmupPlayback(physicalPath);
      }
      if (!isCurrent()) return null;
      final registered = await _streamBridge.registerSession(
        gateway: gateway as ByteRangeReadableGateway,
        relativePath: physicalPath,
        fileName: item.fileName,
        knownLength: item.knownFileSize,
        ownsGateway: true,
        sourceKind: item.source.kind,
      );
      transferred = true;
      if (!isCurrent()) {
        await _streamBridge.unregisterSession(registered.token);
        return null;
      }
      return (uri: registered.url.toString(), token: registered.token);
    } catch (_) {
      preparationFailed = true;
      rethrow;
    } finally {
      if (!transferred) {
        try {
          await gateway.close();
        } catch (error, stack) {
          if (!preparationFailed && isCurrent()) rethrow;
          // 清理失败不得覆盖连接或路径解析的原始异常；过期任务仍保留诊断。
          _recordError(code: 'AUDIO_GATEWAY_RELEASE_FAILURE', message: '释放音频媒体网关失败', error: error, stackTrace: stack);
        }
      }
    }
  }

  void _bindPreparedAudioTarget(_PreparedAudioTarget target, {required bool isPrefetch}) {
    final token = target.token;
    if (token == null) {
      if (!isPrefetch) _replaceMainStreamToken(null);
      return;
    }
    if (isPrefetch) {
      _prefetchedStreamToken = token;
      final oldPrefetch = _engine.bindPrefetchStreamLease(token);
      if (oldPrefetch != null && oldPrefetch != token) {
        unawaited(_streamBridge.unregisterSession(oldPrefetch));
      }
    } else {
      _engine.bindMainStreamLease(token);
      _replaceMainStreamToken(token);
    }
  }

  Future<String?> _resolveMediaTargetAndBindLease({
    required AudioQueueItem item,
    required bool isPrefetch,
    required bool Function() isCurrent,
  }) async {
    final target = await _prepareAudioTarget(item: item, isCurrent: isCurrent);
    if (target == null) return null;
    if (!isCurrent()) {
      final token = target.token;
      if (token != null) await _streamBridge.unregisterSession(token);
      return null;
    }
    _bindPreparedAudioTarget(target, isPrefetch: isPrefetch);
    return target.uri;
  }

  Future<void> _prefetchNextTrackIfPossible() async {
    final snap = _snapshotNotifier.value;
    if (!_hasCurrentAudioFile ||
        snap.status == AudioPlaybackStatus.loading ||
        snap.loopMode == AudioLoopMode.loopOne ||
        snap.queue.length <= 1) {
      return;
    }
    final nextOrderPos = _resolveNextPlayOrderPos(manual: false);
    if (nextOrderPos == null) return;
    final nextIdx = snap.playOrder[nextOrderPos];
    final nextItem = snap.queue[nextIdx];
    final currentItem = snap.currentItem;
    if (currentItem == null ||
        _binding?.accepts(nextItem) == false ||
        nextItem.isUnexpandedCueManifest ||
        nextItem.startSeconds > 0 ||
        AudioPlaybackQueueBuilder.isSamePhysicalStream(currentItem, nextItem)) {
      return;
    }
    // 跨本地与远程的曲目切换须先更新缓冲策略，不能由旧配置自动接管。
    if (MediaSourceLocation.usesDirectPath(currentItem.source.kind, currentItem.source.location) !=
        MediaSourceLocation.usesDirectPath(nextItem.source.kind, nextItem.source.location)) {
      return;
    }
    if (_prefetchedItemId == nextItem.itemId) return;

    final client = _client;
    if (client == null || client.isDisposed || !client.isInitialized) return;

    _clearPrefetchTracking(releaseBridge: true);
    _prefetchedItemId = nextItem.itemId;

    final generation = _prefetchGeneration;
    final epoch = _engine.physicalMediaEpoch;
    bool ownsPrefetch() =>
        !_disposed &&
        generation == _prefetchGeneration &&
        identical(_client, client) &&
        !client.isDisposed &&
        _engine.matchesPhysicalEvent(physicalMediaEpoch: epoch);
    final binding = _binding;
    bool isCurrent() => ownsPrefetch() && binding?.accepts(nextItem) != false;
    // 已追加的下一曲可由原生端直接播放，移除文件时必须一并撤回原生队列和流租约。
    _prefetchChanges = binding?.library.engine.changeBus.stream.listen((_) {
      if (!ownsPrefetch() || binding.accepts(nextItem)) return;
      if (_expectedAppendPlaylistEntryId != null) {
        _removedAppendPlaylistEntryId = _expectedAppendPlaylistEntryId;
        client.command(<String>['playlist-clear']);
      }
      _clearPrefetchTracking(releaseBridge: true);
    });
    try {
      final targetUri = await _resolveMediaTargetAndBindLease(item: nextItem, isPrefetch: true, isCurrent: isCurrent);
      if (targetUri == null || !isCurrent()) return;
      final token = _prefetchedStreamToken;
      if (token != null) {
        unawaited(_streamBridge.prewarmSessionMetadata(token, headBytes: 256 * 1024, tailBytes: 128 * 1024));
      }
      if (_snapshotNotifier.value.currentItem?.endSeconds == null) {
        final appendRc = client.command(<String>['loadfile', targetUri, 'append']);
        if (appendRc >= 0) {
          // 播放列表项 ID 由内核分配，清空及替换队列后不保证连续。
          final count = client.getPropertyInt64('playlist-count') ?? 0;
          final entryId = count > 1 ? client.getPropertyInt64('playlist/${count - 1}/id') : null;
          if (entryId != null && entryId > 0) {
            _expectedAppendPlaylistEntryId = entryId;
          } else {
            // 无法确认原生队列归属时，保留控制器曲终推进路径，不让未知条目自动播放。
            client.command(<String>['playlist-clear']);
            _clearPrefetchTracking(releaseBridge: true);
          }
        } else {
          _clearPrefetchTracking(releaseBridge: true);
        }
      }
    } catch (_) {
      if (isCurrent()) _clearPrefetchTracking(releaseBridge: true);
    }
  }

  /// 媒体库移除的曲目已开始进入原生播放时，先阻断后续时钟与旧曲历史的关联。
  void _rejectStaleTrack() {
    _loadedPhysicalItem = null;
    _playOnLoad = null;
    _clearPrefetchTracking(releaseBridge: true);
    _client?.setPropertyFlag('pause', true);
    _client?.command(<String>['playlist-clear']);
    _client?.command(<String>['stop']);
    _playingNotifier.value = false;
    _reconcileClockObservation();
    _updateSnapshot(
      snapshot.copyWith(
        status: AudioPlaybackStatus.error,
        isBuffering: false,
        audioTrackEndActionPending: false,
        errorMessage: '音频文件或媒体源已更改，请重新选择',
      ),
    );
    _syncAndroidMediaSession(forcePosition: true);
  }

  void _promotePrefetchedTrack({required int playlistEntryId}) {
    final snap = _snapshotNotifier.value;
    final prefetchedId = _prefetchedItemId;
    if (prefetchedId == null) return;
    final targetIdx = snap.queue.indexWhere((q) => q.itemId == prefetchedId);
    if (targetIdx < 0 || _binding?.accepts(snap.queue[targetIdx]) == false) {
      _rejectStaleTrack();
      return;
    }

    _engine.promotePrefetchLeaseToMain(playlistEntryId: playlistEntryId);
    _replaceMainStreamToken(_prefetchedStreamToken);
    _clearPrefetchTracking(releaseBridge: false);

    final nextItem = snap.queue[targetIdx];
    _loadedPhysicalItem = nextItem;
    _rawDurationSeconds = nextItem.durationSeconds;
    _lastConfirmedAudioPosSeconds = nextItem.startSeconds;
    final playOrderPos = AudioPlaybackQueueBuilder.playOrderPosition(
      snap.playOrder,
      targetIdx,
      hint: _resolveNextPlayOrderPos(manual: false),
    );
    _positionNotifier.value = Duration.zero;
    _applyLogicalTrackDuration(nextItem);

    _updateSnapshot(
      snap.copyWith(
        currentIndex: targetIdx,
        playOrderPos: playOrderPos >= 0 ? playOrderPos : snap.playOrderPos,
        isBuffering: true,
        audioTrackEndActionPending: false,
        clearVerifiedSourceBitDepth: true,
        clearErrorMessage: true,
      ),
    );
    _syncLyricsForActiveTrack();
    _scheduleAuxiliaryLoad(nextItem);
    _syncAndroidMediaSession(forcePosition: true);
  }

  void _replaceMainStreamToken(String? token) {
    final previous = _mainStreamToken;
    _mainStreamToken = token;
    if (previous != null && previous != token) {
      unawaited(_streamBridge.unregisterSession(previous));
    }
  }

  void _clearPrefetchTracking({required bool releaseBridge}) {
    _prefetchGeneration++;
    _detachPrefetchObserver();
    final token = _prefetchedStreamToken;
    if (releaseBridge && token != null) {
      // 仅释放自身持有的租约，切换舞台后不触碰其他播放器的预取流。
      if (_engine.prefetchStreamLease?.leaseToken == token) {
        _engine.releasePrefetchLease();
      }
      unawaited(_streamBridge.unregisterSession(token));
    }
    _prefetchedItemId = null;
    _prefetchedStreamToken = null;
    _expectedAppendPlaylistEntryId = null;
  }
}
