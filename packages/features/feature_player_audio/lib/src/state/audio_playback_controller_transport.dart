part of 'audio_playback_controller.dart';

typedef _PreparedAudioTarget = ({String uri, String? token});

extension _AudioPlaybackControllerTransport on AudioPlaybackController {
  Future<void> _playQueueIndexInternal(
    int index, {
    double? initialTrackSeconds,
    required bool manualSelection,
  }) async {
    if (_disposed || _closeOperation != null) return;
    var snap = _snapshotNotifier.value;
    if (index < 0 || index >= snap.queue.length) return;
    // 选曲从点击时开始计序。读取清单期间的另一次点击、换专辑或关闭优先。
    final openSeq = ++_mediaOpenSeq;

    final current = snap.currentItem;
    if (manualSelection &&
        current != null &&
        current.itemId != snap.queue[index].itemId &&
        current.workId == _loadedPhysicalItem?.workId &&
        current.itemId == _loadedPhysicalItem?.itemId) {
      unawaited(_persistPlaybackHistory(force: false));
    }
    if (manualSelection) {
      _engine.recordManualSelection();
    }

    // 若目标条目属于尚未展开的 `.cue` 清单头或伴随 `.cue` 索引，先解析扩展后再装载真实物理流。
    var targetItem = snap.queue[index];
    if (_binding?.accepts(targetItem) == false) {
      _updateSnapshot(snap.copyWith(errorMessage: '音频文件或媒体源已更改，请重新选择'));
      return;
    }
    if (targetItem.cueSheetPath != null && !targetItem.isCueTrack) {
      await expandCueAtQueueIndex(index, playbackRequest: openSeq);
      if (_disposed || openSeq != _mediaOpenSeq || _closeOperation != null) {
        return;
      }
      snap = _snapshotNotifier.value;
      // 其他分组可能已展开或折叠，原下标不再指向点击的条目。
      final original = targetItem;
      index = snap.queue.indexWhere(
        (item) =>
            item.sourceId == original.sourceId &&
            item.entryVariantId == original.entryVariantId &&
            item.cueSheetPath == original.cueSheetPath,
      );
      if (index < 0) return;
      targetItem = snap.queue[index];
    }
    if (_binding?.accepts(targetItem) == false) return;

    if (AudioPlaybackQueueBuilder.isCueManifestPath(targetItem.relativePath) &&
        targetItem.isUnexpandedCueManifest) {
      _updateSnapshot(
        snap.copyWith(
          status: AudioPlaybackStatus.error,
          isBuffering: false,
          errorMessage: '未能在同目录定位到 .cue 清单对应的音频物理文件',
        ),
      );
      return;
    }

    final seekOffset = math.max(0.0, initialTrackSeconds ?? 0.0);
    final absStart = targetItem.startSeconds + seekOffset;

    // 1. 若与当前原生句柄已装载的物理流属于同一个 `.cue` 整轨物理文件（同源且同路径），仅推进逻辑轨代数并无感定位。
    final client = _client;
    final loadedPhysical = _loadedPhysicalItem;
    final samePhysicalCue =
        client != null &&
        !client.isDisposed &&
        client.isInitialized &&
        loadedPhysical != null &&
        (loadedPhysical.isCueTrack || targetItem.isCueTrack) &&
        AudioPlaybackQueueBuilder.isSamePhysicalStream(
          loadedPhysical,
          targetItem,
        );

    if (samePhysicalCue && manualSelection) {
      _engine.advanceLogicalTrack(resetLyricsDomain: true);
      _loadedPhysicalItem = targetItem;
      _microFadeDriver.cancel();
      final prefs = _preferences.read();
      final plan = _safetyCoordinator.compilePlan(
        _effectiveAudiophilePrefs(prefs),
        upstreamDspFilters: _buildUpstreamDspFilters(prefs),
      );
      if (!plan.safetyLimiterEngaged && plan.microFadeInDurationMs > 0) {
        client.setPropertyDouble('volume', 0.0);
      }
      client.command(<String>['seek', absStart.toStringAsFixed(3), 'absolute']);
      client.setPropertyFlag('pause', false);
      _positionNotifier.value = Duration(
        milliseconds: (seekOffset * 1000.0).round(),
      );
      _playingNotifier.value = true;
      _applyLogicalTrackDuration(
        targetItem,
        probedTotalSeconds: _rawDurationSeconds,
      );

      final playOrderPos = AudioPlaybackQueueBuilder.playOrderPosition(
        snap.playOrder,
        index,
        hint: snap.playOrderPos,
      );
      _updateSnapshot(
        snap.copyWith(
          status: AudioPlaybackStatus.playing,
          isActive: true,
          isBuffering: false,
          currentIndex: index,
          playOrderPos: playOrderPos >= 0 ? playOrderPos : snap.playOrderPos,
          audiophilePlan: plan,
          clearErrorMessage: true,
        ),
      );
      _applyVolumeWithSafetyFade(
        client: client,
        plan: plan,
        useMicroFade: true,
      );
      _reconcileClockObservation();
      _armCueBoundaryWatchdog();
      _syncLyricsForActiveTrack();
      _scheduleAuxiliaryLoad(targetItem);
      _syncAndroidMediaSession(forcePosition: true);
      return;
    }

    // 2. 新物理媒体装载：推进物理代数并注册网关流/本地文件。
    _cueBoundaryTimer?.cancel();
    _cueBoundaryTimer = null;
    _microFadeDriver.cancel();

    final prefs = _preferences.read();
    final effectiveAudiophile = _effectiveAudiophilePrefs(prefs);
    final upstreamDsp = _buildUpstreamDspFilters(prefs);
    _PreparedAudioTarget? prepared;
    Object? prepareError;
    StackTrace? prepareStack;
    var ownsPrepared = true;
    bool openingCurrent() => !_disposed && openSeq == _mediaOpenSeq;
    // 媒体地址准备与原生内核初始化并行，过期请求必须释放其独立流租约。
    final prepareTask =
        _prepareAudioTarget(
          item: targetItem,
          isCurrent: openingCurrent,
        ).then<void>(
          (value) {
            prepared = value;
          },
          onError: (Object error, StackTrace stack) {
            prepareError = error;
            prepareStack = stack;
          },
        );
    try {
      final activeClient = await _ensureExclusiveClient(
        isRemoteStream: !MediaSourceLocation.usesDirectPath(
          targetItem.source.kind,
          targetItem.source.location,
        ),
        prefs: prefs,
      );
      if (!openingCurrent() || activeClient == null) return;
      if (_binding?.accepts(targetItem) == false) {
        _updateSnapshot(
          snapshot.copyWith(
            isBuffering: false,
            status: AudioPlaybackStatus.error,
            errorMessage: '音频文件或媒体源已更改，请重新选择',
          ),
        );
        return;
      }

      // 原生端已经开始旧曲时，换曲命令返回后仍可能收到属于旧曲的无编号报告。
      _awaitingReplacementStart |=
          _loadedPhysicalItem != null && _engine.currentPlaylistEntryId != null;
      final epoch = _engine.beginPhysicalMedia(
        stage: PlaybackStageKind.audio,
        nativeInstanceId: _clientNativeInstanceId,
        preservePrefetchLease: false,
      );
      _pendingReplacementEntryId = null;
      _clearPrefetchTracking(releaseBridge: true);
      // 切曲后至新地址就绪前，旧文件仍可能发出进度、标签与载入回报。
      if (_loadedPhysicalItem != null) {
        activeClient.setPropertyFlag('pause', true);
      }
      _loadedPhysicalItem = null;
      _playOnLoad = true;
      _reconcileClockObservation();

      final playOrderPos = AudioPlaybackQueueBuilder.playOrderPosition(
        snap.playOrder,
        index,
        hint: snap.playOrderPos,
      );
      _rawDurationSeconds = targetItem.durationSeconds;
      _lastConfirmedAudioPosSeconds = absStart;
      _positionNotifier.value = Duration(
        milliseconds: (seekOffset * 1000.0).round(),
      );
      _applyLogicalTrackDuration(targetItem);

      _updateSnapshot(
        snap.copyWith(
          status: AudioPlaybackStatus.loading,
          isActive: true,
          isBuffering: true,
          currentIndex: index,
          playOrderPos: playOrderPos >= 0 ? playOrderPos : snap.playOrderPos,
          audioTrackEndActionPending: false,
          clearVerifiedSourceBitDepth: true,
          clearErrorMessage: true,
        ),
      );

      bool isCurrent() =>
          !_disposed &&
          openSeq == _mediaOpenSeq &&
          identical(_client, activeClient) &&
          _engine.matchesPhysicalEvent(physicalMediaEpoch: epoch);
      try {
        await prepareTask;
        if (!isCurrent()) return;
        if (_binding?.accepts(targetItem) == false) {
          _updateSnapshot(
            snapshot.copyWith(
              status: AudioPlaybackStatus.error,
              isBuffering: false,
              errorMessage: '音频文件或媒体源已更改，请重新选择',
            ),
          );
          return;
        }
        final failure = prepareError;
        if (failure != null) Error.throwWithStackTrace(failure, prepareStack!);
        final target = prepared;
        if (target == null) return;
        _bindPreparedAudioTarget(target, isPrefetch: false);
        ownsPrepared = false;
        final targetUri = target.uri;
        MpvQualityProfile.applyRuntimeStreamProfile(
          activeClient,
          isRemoteStream: !MediaSourceLocation.usesDirectPath(
            targetItem.source.kind,
            targetItem.source.location,
          ),
          isAudio: true,
          config: prefs.toAudiophilePreferences().qualityConfig,
          logStore: _logPort,
        );

        final appliedPlan = _safetyCoordinator.applyToClient(
          activeClient,
          prefs: effectiveAudiophile,
          upstreamDspFilters: upstreamDsp,
        );
        _applyReplayGainOptions(
          client: activeClient,
          prefs: prefs,
          plan: appliedPlan,
        );

        if (absStart > 0.05) {
          // MPV 的 start 为相对媒体起点的时间选项，使用与视频一致的字符串格式。
          final formattedStart = absStart == absStart.roundToDouble()
              ? absStart.toInt().toString()
              : absStart.toStringAsFixed(3);
          final startRc = activeClient.setPropertyString(
            'start',
            '+$formattedStart',
          );
          if (startRc < 0) {
            final fallbackRc = activeClient.setPropertyDouble(
              'start',
              absStart,
            );
            if (fallbackRc < 0) {
              throw StateError(
                '设置音频起播断点失败：${activeClient.errorString(fallbackRc)}',
              );
            }
          }
        } else {
          activeClient.setPropertyString('start', 'none');
        }
        if (!appliedPlan.safetyLimiterEngaged &&
            appliedPlan.microFadeInDurationMs > 0) {
          activeClient.setPropertyDouble('volume', 0.0);
        }

        activeClient.command(<String>['playlist-clear']);
        final loadArgs = <String>['loadfile', targetUri, 'replace'];
        final rc = activeClient is LibMpvSourceAudioPrecision
            ? (activeClient as LibMpvSourceAudioPrecision)
                  .loadFileReplaceTracked(physicalEpoch: epoch, args: loadArgs)
            : activeClient.command(loadArgs);
        if (rc < 0) {
          throw StateError(
            '音频文件装载命令返回异常 ($rc: ${activeClient.errorString(rc)})',
          );
        }

        if (!isCurrent()) return;
        // 原生事件可能延后送达，替换后先记录新项编号，避免旧开始事件重新绑定旧项。
        final replacementEntryId = activeClient.getPropertyInt64(
          'playlist/0/id',
        );
        if (replacementEntryId != null && replacementEntryId > 0) {
          _pendingReplacementEntryId = replacementEntryId;
        }
        _loadedPhysicalItem = targetItem;
        final play = _playOnLoad == true;
        _playOnLoad = null;
        activeClient.setPropertyFlag('pause', !play);
        _playingNotifier.value = play;
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(
            status: play
                ? AudioPlaybackStatus.playing
                : AudioPlaybackStatus.paused,
            audiophilePlan: appliedPlan,
            audiophileSafetyState: _safetyCoordinator.deviceSafetyState,
          ),
        );
        if (play) {
          _applyVolumeWithSafetyFade(
            client: activeClient,
            plan: appliedPlan,
            useMicroFade: true,
          );
        }
        _reconcileClockObservation();
        _armCueBoundaryWatchdog();
        _syncLyricsForActiveTrack();
        _scheduleAuxiliaryLoad(targetItem);
        _syncAndroidMediaSession(forcePosition: true);
      } catch (error, stackTrace) {
        if (!isCurrent()) return;
        _playOnLoad = null;
        await _handlePhysicalLoadFailure(
          message: '加载音频流失败：${targetItem.title}',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } finally {
      await prepareTask;
      final token = prepared?.token;
      if (ownsPrepared && token != null) {
        await _streamBridge.unregisterSession(token);
      }
    }
  }

  /// 解析并展开指定下标处的 `.cue` 分轨清单，返回新增后的子轨数量。
  Future<int> expandCueAtQueueIndex(int index, {int? playbackRequest}) async {
    if (_disposed || _closeOperation != null) return 0;
    final collection = _collectionEpoch;
    bool isCurrent() =>
        !_disposed &&
        _closeOperation == null &&
        collection == _collectionEpoch &&
        (playbackRequest == null || playbackRequest == _mediaOpenSeq);
    final snap = _snapshotNotifier.value;
    if (index < 0 || index >= snap.queue.length) return 0;
    final item = snap.queue[index];
    final cuePath = item.cueSheetPath;
    final work = _activeWork;
    if (cuePath == null || work == null || item.isCueTrack) return 0;
    if (_binding?.accepts(item) == false) return 0;

    CueSheet? sheet;
    try {
      sheet = await _assets.loadCueSheet(
        source: item.source,
        cueRelativePath: cuePath,
        gatewayFactory: _gatewayFactory,
        knownFileSize:
            AudioPlaybackQueueBuilder.isCueManifestPath(item.relativePath)
            ? item.knownFileSize
            : null,
      );
    } catch (error, stackTrace) {
      if (isCurrent()) {
        _recordError(
          code: 'AUDIO_CUE_LOAD_FAIL',
          message: '读取 .cue 分轨清单失败',
          error: error,
          stackTrace: stackTrace,
        );
      }
      return 0;
    }
    if (!isCurrent() || sheet == null || sheet.tracks.isEmpty) return 0;

    final currentSnap = _snapshotNotifier.value;
    final resolvedIndex =
        AudioPlaybackController.sharesQueueLayout(snap.queue, currentSnap.queue)
        ? index
        : currentSnap.queue.indexWhere(
            (q) =>
                q.itemId == item.itemId &&
                q.sourceId == item.sourceId &&
                q.cueSheetPath == item.cueSheetPath &&
                !q.isCueTrack,
          );
    if (resolvedIndex < 0) return 0;

    final hostItem = currentSnap.queue[resolvedIndex];
    final expanded = AudioPlaybackQueueBuilder.expandCueTracksInQueue(
      queue: currentSnap.queue,
      targetIndex: resolvedIndex,
      work: work,
      resolvedAudioHost: hostItem,
      sheet: sheet,
      cueRelativePath: cuePath,
    );
    if (expanded.insertedCount <= 0) return 0;

    final updatedExpandedPaths = Set<String>.from(
      currentSnap.expandedCuePaths,
    )..add(AudioPlaybackQueueBuilder.normalizeQueuePath(cuePath).toLowerCase());
    final nextCurrentIndex = currentSnap.currentIndex > resolvedIndex
        ? currentSnap.currentIndex + expanded.insertedCount - 1
        : currentSnap.currentIndex;
    final nextOrder = AudioPlaybackQueueBuilder.buildPlayOrder(
      length: expanded.queue.length,
      currentIndex: nextCurrentIndex,
      shuffle: currentSnap.loopMode == AudioLoopMode.shuffle,
    );
    final nextOrderPos = AudioPlaybackQueueBuilder.playOrderPosition(
      nextOrder,
      nextCurrentIndex,
    );

    _updateSnapshot(
      currentSnap.copyWith(
        queue: expanded.queue,
        currentIndex: nextCurrentIndex,
        playOrder: nextOrder,
        playOrderPos: nextOrderPos,
        expandedCuePaths: updatedExpandedPaths,
      ),
    );
    return expanded.insertedCount;
  }

  /// 将已展开的 `.cue` 分轨群组重新折叠为单条清单代表行。
  Future<void> collapseCueGroup(String cueRelativePath, int groupIndex) async {
    final currentSnap = _snapshotNotifier.value;
    final norm = AudioPlaybackQueueBuilder.normalizeQueuePath(
      cueRelativePath,
    ).toLowerCase();
    if (!currentSnap.expandedCuePaths.contains(norm)) return;

    final activeItem = currentSnap.currentItem;
    final activeInThisCue =
        activeItem != null &&
        AudioPlaybackQueueBuilder.sameCueGroup(
          activeItem,
          currentSnap.queue[groupIndex],
        );
    if (activeInThisCue) {
      return;
    }

    final collapsed = AudioPlaybackQueueBuilder.collapseCueTracksInQueue(
      queue: currentSnap.queue,
      currentIndex: currentSnap.currentIndex,
      cueRelativePath: cueRelativePath,
      groupIndex: groupIndex,
    );
    if (identical(collapsed.queue, currentSnap.queue)) return;
    final stillExpanded = collapsed.queue.any(
      (item) =>
          item.isCueTrack &&
          AudioPlaybackQueueBuilder.normalizeQueuePath(
                item.cueSheetPath ?? '',
              ).toLowerCase() ==
              norm,
    );
    final updatedExpanded = stillExpanded
        ? currentSnap.expandedCuePaths
        : (Set<String>.of(currentSnap.expandedCuePaths)..remove(norm));
    final nextOrder = AudioPlaybackQueueBuilder.buildPlayOrder(
      length: collapsed.queue.length,
      currentIndex: collapsed.newCurrentIndex,
      shuffle: currentSnap.loopMode == AudioLoopMode.shuffle,
    );
    final nextOrderPos = AudioPlaybackQueueBuilder.playOrderPosition(
      nextOrder,
      collapsed.newCurrentIndex,
    );

    _updateSnapshot(
      currentSnap.copyWith(
        queue: collapsed.queue,
        currentIndex: collapsed.newCurrentIndex,
        playOrder: nextOrder,
        playOrderPos: nextOrderPos,
        expandedCuePaths: updatedExpanded,
      ),
    );
  }

  Future<void> _handleNaturalTrackCompletion({
    required bool fromCueBoundary,
  }) async {
    var snap = _snapshotNotifier.value;
    if (snap.audioTrackEndActionPending || snap.queue.isEmpty) return;
    final physicalEpoch = _engine.physicalMediaEpoch;
    final logicalEpoch = _engine.logicalTrackEpoch;
    final openSeq = _mediaOpenSeq;
    bool isCurrent() =>
        !_disposed &&
        openSeq == _mediaOpenSeq &&
        physicalEpoch == _engine.physicalMediaEpoch &&
        logicalEpoch == _engine.logicalTrackEpoch;
    _updateSnapshot(
      snap.copyWith(audioTrackEndActionPending: true),
      refresh: _StageRefresh.none,
    );
    try {
      await _persistPlaybackHistory(force: true, markCompleted: true);
      if (!isCurrent()) return;
      snap = _snapshotNotifier.value;

      if (snap.loopMode == AudioLoopMode.loopOne) {
        final item = snap.currentItem;
        if (item != null) {
          if (fromCueBoundary) {
            // 分轨边界仍有存活物理流，直接定位以避免重复装载。
            await seekRelativeTrackSeconds(0.0);
            if (!_playingNotifier.value) {
              await setPlaying(true);
            }
          } else {
            // 音频内核 keep-open=no，物理 EOF 后必须重新装载，不能只移动界面时钟。
            await _playQueueIndexInternal(
              snap.currentIndex,
              manualSelection: false,
            );
          }
        }
        return;
      }

      final nextOrderPos = _resolveNextPlayOrderPos(manual: false);
      if (nextOrderPos == null) {
        _cueBoundaryTimer?.cancel();
        _cueBoundaryTimer = null;
        _microFadeDriver.cancel();
        _client?.setPropertyFlag('pause', true);
        _playingNotifier.value = false;
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(
            status: AudioPlaybackStatus.paused,
            isBuffering: false,
            audioTrackEndActionPending: false,
          ),
          refresh: _StageRefresh.none,
        );
        _reconcileClockObservation();
        _syncAndroidMediaSession(forcePosition: true);
        return;
      }

      final nextQueueIdx = snap.playOrder[nextOrderPos];
      final currentItem = snap.currentItem;
      final nextItem = snap.queue[nextQueueIdx];

      // 物理连续的同整轨 `.cue` 下一分轨：仅推进逻辑轨代数并刷新标题/时长/歌词，不重开文件流。
      final isContiguousCueStep =
          fromCueBoundary &&
          currentItem != null &&
          AudioPlaybackQueueBuilder.isSamePhysicalStream(
            currentItem,
            nextItem,
          ) &&
          (nextItem.startSeconds - (currentItem.endSeconds ?? 0.0)).abs() <=
              0.6;

      if (_binding?.accepts(nextItem) == false) {
        _rejectStaleTrack();
        return;
      }
      if (isContiguousCueStep) {
        _loadedPhysicalItem = nextItem;
        _engine.advanceLogicalTrack(resetLyricsDomain: true);
        _positionNotifier.value = Duration.zero;
        _applyLogicalTrackDuration(
          nextItem,
          probedTotalSeconds: _rawDurationSeconds,
        );
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(
            currentIndex: nextQueueIdx,
            playOrderPos: nextOrderPos,
            audioTrackEndActionPending: false,
            clearErrorMessage: true,
          ),
        );
        _armCueBoundaryWatchdog();
        _syncLyricsForActiveTrack();
        _scheduleAuxiliaryLoad(nextItem);
        _syncAndroidMediaSession(forcePosition: true);
        return;
      }

      _updateSnapshot(
        _snapshotNotifier.value.copyWith(
          playOrderPos: nextOrderPos,
          audioTrackEndActionPending: false,
        ),
        refresh: _StageRefresh.none,
      );
      await _playQueueIndexInternal(nextQueueIdx, manualSelection: false);
    } finally {
      if (isCurrent() && _snapshotNotifier.value.audioTrackEndActionPending) {
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(audioTrackEndActionPending: false),
          refresh: _StageRefresh.none,
        );
      }
    }
  }

  Future<void> _handlePhysicalLoadFailure({
    required String message,
    required Object error,
    StackTrace? stackTrace,
  }) async {
    _recordError(
      code: 'AUDIO_PLAYBACK_FAILURE',
      message: message,
      error: error,
      stackTrace: stackTrace,
    );
    final shouldBreak = _engine.recordPhysicalMediaFailure();
    if (!shouldBreak) {
      final nextPos = _resolveNextPlayOrderPos(manual: false);
      if (nextPos != null) {
        final nextQueueIdx = _snapshotNotifier.value.playOrder[nextPos];
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(
            playOrderPos: nextPos,
            errorMessage: '$message，正在尝试下一曲…',
          ),
        );
        await _playQueueIndexInternal(nextQueueIdx, manualSelection: false);
        return;
      }
    }
    _playingNotifier.value = false;
    _reconcileClockObservation();
    _updateSnapshot(
      _snapshotNotifier.value.copyWith(
        status: AudioPlaybackStatus.error,
        isBuffering: false,
        errorMessage: shouldBreak
            ? '连续 ${UnifiedPlaybackEngine.maxConsecutiveBadFiles} 首曲目读取失败，已熔断自动切歌：$message'
            : message,
      ),
    );
  }

  Future<_PreparedAudioTarget?> _prepareAudioTarget({
    required AudioQueueItem item,
    required bool Function() isCurrent,
  }) async {
    final physicalPath = AudioPlaybackQueueBuilder.resolvePhysicalMediaPath(
      item,
    );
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
        await (gateway as PlaybackConnectionWarmupGateway).warmupPlayback(
          physicalPath,
        );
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
          _recordError(
            code: 'AUDIO_GATEWAY_RELEASE_FAILURE',
            message: '释放音频媒体网关失败',
            error: error,
            stackTrace: stack,
          );
        }
      }
    }
  }

  void _bindPreparedAudioTarget(
    _PreparedAudioTarget target, {
    required bool isPrefetch,
  }) {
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
    if (MediaSourceLocation.usesDirectPath(
          currentItem.source.kind,
          currentItem.source.location,
        ) !=
        MediaSourceLocation.usesDirectPath(
          nextItem.source.kind,
          nextItem.source.location,
        )) {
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
      final targetUri = await _resolveMediaTargetAndBindLease(
        item: nextItem,
        isPrefetch: true,
        isCurrent: isCurrent,
      );
      if (targetUri == null || !isCurrent()) return;
      final token = _prefetchedStreamToken;
      if (token != null) {
        unawaited(
          _streamBridge.prewarmSessionMetadata(
            token,
            headBytes: 256 * 1024,
            tailBytes: 128 * 1024,
          ),
        );
      }
      if (_snapshotNotifier.value.currentItem?.endSeconds == null) {
        final appendRc = client.command(<String>[
          'loadfile',
          targetUri,
          'append',
        ]);
        if (appendRc >= 0) {
          // 播放列表项 ID 由内核分配，清空及替换队列后不保证连续。
          final count = client.getPropertyInt64('playlist-count') ?? 0;
          final entryId = count > 1
              ? client.getPropertyInt64('playlist/${count - 1}/id')
              : null;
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

  int? _resolveNextPlayOrderPos({required bool manual}) {
    final snap = _snapshotNotifier.value;
    if (snap.playOrder.isEmpty) return null;
    final currentPos = snap.playOrderPos >= 0 ? snap.playOrderPos : 0;
    if (snap.loopMode == AudioLoopMode.loopOne && manual) {
      return (currentPos + 1) % snap.playOrder.length;
    }
    if (currentPos + 1 < snap.playOrder.length) {
      return currentPos + 1;
    }
    if (snap.loopMode == AudioLoopMode.loopAll ||
        snap.loopMode == AudioLoopMode.shuffle ||
        (manual && snap.loopMode == AudioLoopMode.loopOne)) {
      return 0;
    }
    return null;
  }

  int? _resolvePreviousPlayOrderPos() {
    final snap = _snapshotNotifier.value;
    if (snap.playOrder.isEmpty) return null;
    final currentPos = snap.playOrderPos >= 0 ? snap.playOrderPos : 0;
    if (currentPos - 1 >= 0) {
      return currentPos - 1;
    }
    if (snap.loopMode == AudioLoopMode.loopAll ||
        snap.loopMode == AudioLoopMode.shuffle) {
      return snap.playOrder.length - 1;
    }
    return null;
  }

  void _applyVolumeWithSafetyFade({
    required LibMpvClient client,
    required AudioSafetyChainPlan plan,
    required bool useMicroFade,
  }) {
    final targetVolume = _effectiveVolume;
    final isMuted = _snapshotNotifier.value.isMuted;
    client.setPropertyFlag('mute', isMuted);
    if (isMuted) return;

    if (useMicroFade &&
        !plan.safetyLimiterEngaged &&
        plan.microFadeInDurationMs > 0) {
      final aliveEpoch = _engine.physicalMediaEpoch;
      _microFadeDriver.start(
        client: client,
        plan: plan,
        targetVolume: targetVolume,
        isMuted: isMuted,
        isAlive: () =>
            !_disposed &&
            _playingNotifier.value &&
            _engine.physicalMediaEpoch == aliveEpoch,
      );
      return;
    }
    _microFadeDriver.cancel();
    client.setPropertyDouble('volume', targetVolume);
  }

  void _applyReplayGainOptions({
    required LibMpvClient client,
    required AudioPlaybackPrefsData prefs,
    required AudioSafetyChainPlan plan,
  }) {
    if (plan.routeMode == AudioOutputRouteMode.bitstreamPassthrough) {
      client.setPropertyString('replaygain', 'no');
      return;
    }
    final rgMode = switch (prefs.replayGainMode) {
      AudioReplayGainMode.none => 'no',
      AudioReplayGainMode.track => 'track',
      AudioReplayGainMode.album => 'album',
    };
    client.setPropertyString('replaygain', rgMode);
    final clampedPreamp =
        (prefs.audiophileSafetyLimiterEnabled && !plan.safetyLimiterEngaged)
        ? math.min(0.0, prefs.replayGainPreampDb)
        : prefs.replayGainPreampDb;
    client.setPropertyDouble('replaygain-preamp', clampedPreamp);
  }

  void _applyLogicalTrackDuration(
    AudioQueueItem item, {
    double? probedTotalSeconds,
  }) {
    double dur = item.durationSeconds;
    if (item.endSeconds != null && item.endSeconds! > item.startSeconds) {
      dur = item.endSeconds! - item.startSeconds;
    } else if (probedTotalSeconds != null && probedTotalSeconds > 0) {
      dur = math.max(0.0, probedTotalSeconds - item.startSeconds);
    }
    _durationNotifier.value = dur > 0 && dur.isFinite
        ? Duration(milliseconds: (dur * 1000.0).round())
        : Duration.zero;
  }

  void _refreshAudioStreamMetadataFromClient() {
    final client = _client;
    if (client == null || client.isDisposed || !client.isInitialized) return;
    final sr = client.getPropertyInt64('audio-params/samplerate') ?? 0;
    final fmt = client.getPropertyString('audio-params/format') ?? '';
    final depth = _parseAudioBitDepthFromFormat(fmt);
    final ch = client.getPropertyInt64('audio-params/channel-count') ?? 0;
    final codec = client.getPropertyString('audio-codec-name') ?? '';
    final bps = client.getPropertyInt64('audio-bitrate') ?? 0;
    final current = snapshot;
    // 播控规格只展示编码、采样率和单独核实的源位深。解码位宽与声道数仍写入快照。
    final labelChanged =
        (sr > 0 && sr != current.sampleRateHz) ||
        (codec.isNotEmpty && codec != current.audioCodecName);
    final decoderChanged =
        (depth > 0 && depth != current.bitDepth) ||
        (ch > 0 && ch != current.channelCount);
    final kbps = bps > 0 ? (bps / 1000.0).round() : current.bitrateKbps;
    if (!labelChanged && !decoderChanged && kbps == current.bitrateKbps) return;
    _updateSnapshot(
      current.copyWith(
        sampleRateHz: sr > 0 ? sr : null,
        bitDepth: depth > 0 ? depth : null,
        channelCount: ch > 0 ? ch : null,
        audioCodecName: codec.isNotEmpty ? codec : null,
        bitrateKbps: kbps,
      ),
      refresh: labelChanged ? _StageRefresh.specification : _StageRefresh.none,
    );
  }
}
