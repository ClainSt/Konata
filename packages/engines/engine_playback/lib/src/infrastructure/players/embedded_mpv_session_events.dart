part of 'embedded_mpv_session.dart';

extension _EmbeddedMpvSessionEvents on EmbeddedMpvSession {
  void _handleMpvEvent(MpvClientEvent event) {
    if (_disposed || _closingSilenced || _loadFailed) return;
    // 远程建联期间新文件尚未提交，连开始事件也不可能属于本次选择。
    if (_submittedGeneration != _loadGeneration) return;
    // 切集后到下一次明确的开始事件之前，队列中残留的时间、文件结束和解码错误都属于旧文件。
    if (_waitingForReplacement && event is! MpvStartFileEvent) return;
    switch (event) {
      case MpvStartFileEvent():
        // 替换命令已提交时，队列中仍可能留有上一文件尚未投递的开始事件。
        if (_waitingForReplacement && event.playlistEntryId > 0) {
          final current = _client?.getPropertyInt64('playlist/0/id');
          if (current != null && current > 0 && current != event.playlistEntryId) {
            return;
          }
        }
        _waitingForReplacement = false;
        _activePlaylistEntryId = event.playlistEntryId > 0 ? event.playlistEntryId : null;
        onPlaylistEntryStarted?.call(event.playlistEntryId);
        onBufferingChanged?.call(true);
      case MpvFileLoadedEvent():
        if (onValidatePhysicalEvent != null && !onValidatePhysicalEvent!(playlistEntryId: _activePlaylistEntryId)) {
          return;
        }
        _fileLoadedForCurrentGen = true;
        onFileLoaded?.call();
        _enforceHwdecSafetyPolicy();
        _syncDynamicHdrPipeline();
        final pendingSeek = _pendingInitialSeekSeconds;
        _pendingInitialSeekSeconds = null;
        _client?.setPropertyString('start', 'none');
        if (pendingSeek != null && pendingSeek > 0) {
          final currentPos = _client?.getPropertyDouble('time-pos');
          if (currentPos != null && (currentPos - pendingSeek).abs() > 2.5) {
            _queueSeek(['seek', pendingSeek.toStringAsFixed(1), 'absolute', 'exact'], targetForReload: pendingSeek);
          }
        }
        _mountSidecarsAndResolveTracks();
        if (_useAndroidSurfaceSession && _videoTrackEnabled) {
          _scheduleFirstFrameWatchdog();
        }
        final activeClient = _client;
        if (activeClient != null && !activeClient.isDisposed) {
          onTriggerMicroFadeIn?.call(activeClient, targetVolume: _desiredVolume, isMuted: _isMuted);
        }
        final sidecarJob = _pendingRemoteSidecarJob;
        if (sidecarJob != null && sidecarJob.generation == _loadGeneration) {
          _pendingRemoteSidecarJob = null;
          unawaited(_discoverAndAttachRemoteSidecars(sidecarJob.request, generation: sidecarJob.generation));
        }
      case MpvPlaybackRestartEvent():
        if (onValidatePhysicalEvent != null && !onValidatePhysicalEvent!(playlistEntryId: _activePlaylistEntryId)) {
          return;
        }
        if (_seekStarted && _client?.getPropertyFlag('seeking') != true) {
          _seekAwaitingRestart = false;
          _seekStarted = false;
          final position = _client?.getPropertyDouble('time-pos');
          if (position != null && position.isFinite && position >= 0) {
            _lastPositionSeconds = position;
            if (_positionObserved) onPositionChanged?.call(position);
          }
        }
        // 每次跳转和缓冲恢复都会发 restart。轨道、设备和硬解变化均有独立观察事件。
        if (_hasRestartedFirstFrame) {
          _suppressBufferingUntil = null;
          onBufferingChanged?.call(false);
          return;
        }
        if (_hasDecodedVideoFrame()) {
          _hasRestartedFirstFrame = true;
          _firstFrameWatchdogTimer?.cancel();
          _suppressBufferingUntil = null;
          onFirstFrameRendered?.call();
          onBufferingChanged?.call(false);
        } else if (_hwdecWasEnabled && !_hwdecFallbackAttempted) {
          // 音频已起播但硬件解码尚未产出任何像素帧，缩短看门狗以便迅速回落软解。
          _scheduleFirstFrameWatchdog(delay: const Duration(milliseconds: 450));
        }
        _syncHwdecCurrent();
        _scheduleMediaMetadataSnapshot();
      case MpvVideoReconfigEvent():
        _enforceHwdecSafetyPolicy();
        _syncDynamicHdrPipeline();
        if (_hasDecodedVideoFrame()) {
          _firstFrameWatchdogTimer?.cancel();
          if (!_hasRestartedFirstFrame && _fileLoadedForCurrentGen) {
            _hasRestartedFirstFrame = true;
            _suppressBufferingUntil = null;
            onFirstFrameRendered?.call();
            onBufferingChanged?.call(false);
          }
        }
        _syncHwdecCurrent();
        _scheduleMediaMetadataSnapshot();
      case MpvAudioReconfigEvent():
        _scheduleMediaMetadataSnapshot();
      case MpvPropertyChangeEvent():
        _handlePropertyEvent(event);
      case MpvLogMessageEvent():
        _inspectLogForHwdecFailure(event);
      case MpvEndFileEvent():
        _handleEndFile(event);
      case MpvCommandFailedEvent():
        if (_seekAwaitingRestart && event.requestId == _seekRequestId) {
          _recoverSeekPosition(fallback: _positionBeforeSeek);
          onNotice?.call('跳转失败，已恢复播放位置');
        }
      case MpvSeekEvent():
        if (_seekAwaitingRestart &&
            _fileLoadedForCurrentGen &&
            (onValidatePhysicalEvent?.call(playlistEntryId: _activePlaylistEntryId) ?? true)) {
          _seekStarted = true;
        }
      case MpvQueueOverflowEvent():
        if (!_seekAwaitingRestart ||
            !canSeek ||
            !(onValidatePhysicalEvent?.call(playlistEntryId: _activePlaylistEntryId) ?? true)) {
          return;
        }
        // 队列溢出可能丢掉跳转开始或重启事件。仍在定位时不能用旧时钟覆盖目标。
        if (_client?.getPropertyFlag('seeking') == true) {
          _seekStarted = true;
        } else {
          _recoverSeekPosition();
        }
      case MpvShutdownEvent():
        break;
    }
  }

  void _recoverSeekPosition({double? fallback}) {
    _seekAwaitingRestart = false;
    _seekStarted = false;
    _suppressBufferingUntil = null;
    final pos = _client?.getPropertyDouble('time-pos');
    final restored = pos != null && pos.isFinite && pos >= 0 ? pos : fallback;
    if (restored == null) return;
    _lastPositionSeconds = restored;
    onSeekPositionRecovered?.call(restored);
  }

  void _syncHwdecCurrent() {
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    final current = client.getPropertyString('hwdec-current');
    if (current != null) {
      onHwdecChanged?.call(current);
    }
  }

  void _handlePropertyEvent(MpvPropertyChangeEvent e) {
    switch (e.replyUserdata) {
      case EmbeddedMpvSession._propTimePos:
        if (_seekAwaitingRestart) return;
        final pos = e.doubleValue;
        if (pos != null && pos.isFinite) {
          _lastPositionSeconds = pos;
          if (_positionObserved) {
            onPositionChanged?.call(pos);
          }
        }
      case EmbeddedMpvSession._propDuration:
        final dur = e.doubleValue;
        if (dur != null && dur.isFinite && dur > 0 && dur != _totalDurationSeconds) {
          _totalDurationSeconds = dur;
          onDurationChanged?.call(dur);
          _scheduleMediaMetadataSnapshot();
        }
      case EmbeddedMpvSession._propPause:
        final paused = e.boolValue;
        if (paused != null) {
          onPlayingChanged?.call(!paused);
        }
      case EmbeddedMpvSession._propCoreIdle:
        final idle = e.boolValue ?? false;
        final isPaused = _client?.getPropertyFlag('pause') ?? false;
        final suppressed = _suppressBufferingUntil != null && DateTime.now().isBefore(_suppressBufferingUntil!);
        if (suppressed && idle) {
          onBufferingChanged?.call(false);
        } else {
          onBufferingChanged?.call(!isPaused && idle);
        }
      case EmbeddedMpvSession._propSpeed:
        final spd = e.doubleValue;
        if (spd != null && spd.isFinite) {
          onSpeedChanged?.call(spd);
        }
      case EmbeddedMpvSession._propAid:
      case EmbeddedMpvSession._propSid:
      case EmbeddedMpvSession._propTrackListCount:
        _scheduleMediaMetadataSnapshot();
      case EmbeddedMpvSession._propHwdecCurrent:
        onHwdecChanged?.call(e.stringValue ?? '');
      case EmbeddedMpvSession._propAudioDeviceList:
      case EmbeddedMpvSession._propAudioDevice:
        final client = _client;
        if (client != null && !client.isDisposed && client.isInitialized) {
          final devices = client.readAudioDeviceList();
          final currentDev = client.getPropertyString('audio-device');
          onAudioDeviceListChanged?.call(devices, currentDev);
          _scheduleMediaMetadataSnapshot();
        }
    }
  }

  void _inspectLogForHwdecFailure(MpvLogMessageEvent event) {
    final level = event.level.toLowerCase();
    if (level != 'error' && level != 'fatal') return;
    final trimmedText = event.text.trim();
    // Android 预编译 libplacebo 未启用 LittleCMS 2 时会在起播期打印能力提示，保留为信息日志而非误报播放故障。
    final isBenignCapabilityNotice = trimmedText.toLowerCase().contains('compiled without littlecms 2 support');
    PlaybackLogHelper.record(
      logStore,
      'mpv-video',
      '[${event.prefix}] $trimmedText',
      isError: !isBenignCapabilityNotice,
    );

    if (!_hwdecWasEnabled || _hwdecFallbackAttempted) return;
    final msg = '${event.prefix} ${event.text}'.toLowerCase();
    final isDesktopHwdecWarn = desktopProfileDelegate?.isDesktopHardwareDecodeWarning(msg) ?? false;
    final isFatalHwdecError =
        level == 'fatal' &&
        (msg.contains('hwdec') ||
            isDesktopHwdecWarn ||
            msg.contains('mediacodec') ||
            msg.contains('hardware decoding'));
    final isExplicitUnrecoverable = msg.contains('hardware decoding failed') || isDesktopHwdecWarn;
    final isAndroidRuntimeHwdecBreak =
        _useAndroidSurfaceSession &&
        !_closingSilenced &&
        _boundAndroidWid > 0 &&
        !_hasRestartedFirstFrame &&
        !msg.contains('both surface and native_window are null') &&
        (msg.contains('acquirelatestimage failed') ||
            (msg.contains('mediacodec') && (msg.contains('failed') || msg.contains('configure'))));
    if (isFatalHwdecError || isExplicitUnrecoverable || isAndroidRuntimeHwdecBreak) {
      _triggerSoftwareDecodeFallback();
    }
  }

  bool _hasDecodedVideoFrame() {
    if (!_useAndroidSurfaceSession || !_videoTrackEnabled) {
      return true;
    }
    final client = _client;
    if (client == null || client.isDisposed) return false;
    final pixfmt =
        client.getPropertyString('video-out-params/pixelformat') ??
        client.getPropertyString('video-params/pixelformat') ??
        '';
    final width = client.getPropertyInt64('video-out-params/w') ?? client.getPropertyInt64('video-params/w') ?? 0;
    return pixfmt.isNotEmpty && width > 0;
  }

  void _handleEndFile(MpvEndFileEvent event) {
    if (_activePlaylistEntryId != null &&
        event.playlistEntryId > 0 &&
        event.playlistEntryId != _activePlaylistEntryId) {
      return;
    }
    if (onValidatePhysicalEvent != null && !onValidatePhysicalEvent!(playlistEntryId: event.playlistEntryId)) {
      return;
    }
    final isSilentHwdecDrop = _useAndroidSurfaceSession && _videoTrackEnabled && event.reason == MpvEndFileReason.eof;
    // MPV_ERROR_LOADING_FAILED 表示媒体未能加载，切换解码器只会重复打开同一失败地址。
    final mayBeDecodeFailure = event.reason == MpvEndFileReason.error && event.errorCode != -13;
    if ((mayBeDecodeFailure || isSilentHwdecDrop) &&
        _hwdecWasEnabled &&
        !_hwdecFallbackAttempted &&
        !_hasRestartedFirstFrame) {
      _triggerSoftwareDecodeFallback();
      return;
    }
    if (event.reason == MpvEndFileReason.error) {
      _loadFailed = true;
      _firstFrameWatchdogTimer?.cancel();
    }
    onEndOfFile?.call(event.reason, event.errorCode);
  }

  void _triggerSoftwareDecodeFallback() {
    final client = _client;
    if (_disposed ||
        _closingSilenced ||
        client == null ||
        client.isDisposed ||
        _hwdecFallbackAttempted ||
        _currentMediaTarget.isEmpty) {
      return;
    }
    _hwdecFallbackAttempted = true;
    _usingSoftwareFallback = true;
    _firstFrameWatchdogTimer?.cancel();
    _lastPositionSeconds = readPositionForPersistence() ?? _lastPositionSeconds;
    _waitingForReplacement = true;
    _fileLoadedForCurrentGen = false;
    _hasRestartedFirstFrame = false;
    _seekAwaitingRestart = false;
    _seekStarted = false;
    onSoftwareReload?.call();
    _applySoftwareDecodeTransition(client, reloadFile: true);
    if (_loadFailed) return;
    onHwdecChanged?.call('no');
    onNotice?.call('硬件解码受限，已保留当前进度无缝切回软件解码');
  }
}
