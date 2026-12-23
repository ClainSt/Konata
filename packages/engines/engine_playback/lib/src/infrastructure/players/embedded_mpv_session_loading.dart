part of 'embedded_mpv_session.dart';

extension _EmbeddedMpvSessionLoading on EmbeddedMpvSession {
  Future<void> _initializeNativeForMedia({
    required EmbeddedVideoLoadRequest request,
    required PlaybackQualityConfig qualityConfig,
    CrossEpisodeTrackMemory trackMemory = const CrossEpisodeTrackMemory(),
    TrackPreferences trackPreferences = const TrackPreferences(),
    double initialVolume = 100.0,
    Future<AndroidVideoSurfacePort> Function()? androidSurfaceSupplier,
  }) async {
    if (_disposed) return;
    _trackMemory = trackMemory;
    _trackPreferences = trackPreferences;
    _lastQualityConfig = qualityConfig;
    _desiredVolume = initialVolume.clamp(0.0, 100.0);
    final effectiveSurfaceSupplier =
        androidSurfaceSupplier ?? (androidSurfacePort != null ? () async => androidSurfacePort! : null);
    _useAndroidSurfaceSession = _isAndroid || effectiveSurfaceSupplier != null;
    // 首个文件可能必须软解，保留原始偏好供后续兼容文件恢复。
    _hwdecFallbackAttempted = !_preLoadHwdecSafety(request.variant).allowHardwareDecode;
    final useDesktopSurface = _isWindows && !_useAndroidSurfaceSession;
    final isRemote =
        request.source != null && !MediaSourceLocation.usesDirectPath(request.source!.kind, request.source!.location);
    _currentMediaIsRemote = isRemote;

    // 并行创建配置沙箱、着色器/ICC 缓存与作品截图目录，将启动期 4 次串行磁盘往返收敛为单次并发等待。
    final dirResults = await Future.wait<Directory>([
      PlaybackStoragePaths.ensureMpvConfigDir(storageRoot),
      PlaybackStoragePaths.ensureMpvShaderCacheDir(storageRoot),
      PlaybackStoragePaths.ensureMpvIccCacheDir(storageRoot),
      _resolveScreenshotDir(request.workId),
    ]);
    final mpvDir = dirResults[0];
    final gpuShaderCacheDir = dirResults[1];
    final iccCacheDir = dirResults[2];
    final workPhotoDir = dirResults[3];
    _defaultSubFontsDir = p.join(mpvDir.path, 'fonts');
    _baselineSubFontsDir = _defaultSubFontsDir;
    _activeSubFontsDir = _defaultSubFontsDir;
    final shaderCheck = MpvQualityProfile.filterExistingShaderPaths(qualityConfig.activeShaderPaths);
    final (verifiedShaders, _) = await (
      shaderCheck,
      _isAndroid
          ? AndroidCjkFontHelper.preparePortableCjkFontSymlinks(mpvDir, isAndroidOverride: _isAndroid)
          : Future<void>.value(),
    ).wait;
    if (_disposed) return;

    final ctrl = await effectiveSurfaceSupplier?.call();
    if (_disposed || _closingSilenced) {
      if (ctrl != null && !identical(ctrl, androidSurfacePort)) {
        await ctrl.dispose();
      }
      return;
    }
    _androidSurface = ctrl;
    final supportsRgb10A2 = await ctrl?.supportsRgb10A2() ?? false;
    if (_disposed || _closingSilenced) return;
    final initResult = await _initializeMpvClientAndDesktopBackend(
      androidRgb10A2Supported: supportsRgb10A2,
      request: request,
      qualityConfig: _hwdecFallbackAttempted ? qualityConfig.copyWith(hardwareDecode: false) : qualityConfig,
      mpvDir: mpvDir,
      workPhotoDir: workPhotoDir,
      gpuShaderCacheDir: gpuShaderCacheDir,
      iccCacheDir: iccCacheDir,
      verifiedShaders: verifiedShaders,
      isRemote: isRemote,
      useDesktopSurface: useDesktopSurface,
    );
    if (initResult == null || _disposed || _closingSilenced) return;
    final client = initResult.client;
    final effectiveQualityConfig = initResult.effectiveConfig;

    MpvQualityProfile.applyPostInitVideoProperties(
      client,
      config: effectiveQualityConfig,
      hudLiftPercent: _subtitleHudLiftPercent,
      isWindowsOverride: useDesktopSurface,
      desktopDelegate: desktopProfileDelegate,
      onExclusiveFallbackNotice: onNotice,
      logStore: logStore,
    );
    onApplyAudiophileSafetyChain?.call(client);
    // 存在微淡入斜坡钩子时先以静音起点装载，待首帧/重启动后再平滑拉起目标音量，防止启播瞬间爆音。
    client.setPropertyDouble('volume', onTriggerMicroFadeIn != null ? 0.0 : _desiredVolume);

    if (_positionObserved) {
      client.observeProperty(EmbeddedMpvSession._propTimePos, 'time-pos', MpvFormat.double_);
    }
    client.observeProperty(EmbeddedMpvSession._propDuration, 'duration', MpvFormat.double_);
    client.observeProperty(EmbeddedMpvSession._propPause, 'pause', MpvFormat.flag);
    client.observeProperty(EmbeddedMpvSession._propCoreIdle, 'core-idle', MpvFormat.flag);
    client.observeProperty(EmbeddedMpvSession._propSpeed, 'speed', MpvFormat.double_);
    client.observeProperty(EmbeddedMpvSession._propVolume, 'volume', MpvFormat.double_);
    client.observeProperty(EmbeddedMpvSession._propMute, 'mute', MpvFormat.flag);
    client.observeProperty(EmbeddedMpvSession._propAid, 'aid', MpvFormat.string);
    client.observeProperty(EmbeddedMpvSession._propSid, 'sid', MpvFormat.string);
    client.observeProperty(EmbeddedMpvSession._propTrackListCount, 'track-list/count', MpvFormat.int64);
    client.observeProperty(EmbeddedMpvSession._propHwdecCurrent, 'hwdec-current', MpvFormat.string);
    if (useDesktopSurface) {
      client.observeProperty(EmbeddedMpvSession._propAudioDeviceList, 'audio-device-list', MpvFormat.string);
      client.observeProperty(EmbeddedMpvSession._propAudioDevice, 'audio-device', MpvFormat.string);
    }

    _eventSub = client.events.listen(_handleMpvEvent);

    if (ctrl != null) {
      _bindAndroidSurfaceController(ctrl);
      await _awaitAndroidSurface(ctrl, const Duration(milliseconds: 350));
      if (_disposed || _closingSilenced) return;
    }
    // 原生句柄创建早于渲染表面、安全音量链和事件监听，三者就绪后才能复用。
    _nativeReady = true;
  }

  Future<void> _loadMediaVariant(
    EmbeddedVideoLoadRequest request, {
    CrossEpisodeTrackMemory? trackMemory,
    TrackPreferences? trackPreferences,
    _PreparedVideoMedia? prepared,
  }) async {
    // 先登记选择再等原生就绪，避免快速切集被首次装载覆盖。
    final generation = ++_loadGeneration;
    _audioMounts.clear();
    _audioSelection = 0;
    final startup = _nativeStartup;
    if (startup != null) await startup;
    final client = _client;
    if (_disposed || _closingSilenced || generation != _loadGeneration) {
      final token = prepared?.streamToken;
      if (token != null) await _unregisterTokens([token]);
      return;
    }
    if (!isInitialized || client == null) {
      final token = prepared?.streamToken;
      if (token != null) await _unregisterTokens([token]);
      throw StateError('播放器原生会话尚未就绪');
    }

    if (trackMemory != null) {
      _trackMemory = trackMemory;
    }
    if (trackPreferences != null) {
      _trackPreferences = trackPreferences;
    }

    _waitingForReplacement = _submittedGeneration != 0;
    _loadFailed = false;
    _activePlaylistEntryId = null;
    _pendingRemoteSidecarJob = null;
    _fileLoadedForCurrentGen = false;
    _seekAwaitingRestart = false;
    _seekStarted = false;
    _hasRestartedFirstFrame = false;
    _firstFrameWatchdogReboundOnce = false;
    _firstFrameWatchdogTimer?.cancel();
    _hwdecFallbackAttempted = false;
    _lastDynamicHdrActive = null;
    _applyPreLoadHwdecPolicy(client, request.variant);
    _lastPositionSeconds = request.startSeconds > 0 ? request.startSeconds.toDouble() : 0.0;
    _totalDurationSeconds = 0.0;

    final resolved = prepared ?? await _prepareMediaAndSidecars(request);
    var adopted = false;
    try {
      if (_disposed || _closingSilenced || generation != _loadGeneration) {
        return;
      }

      _currentMediaTarget = resolved.mediaTarget;
      _pendingExternalSubtitles = resolved.subtitlePaths;
      _pendingExternalAudioPaths = resolved.audioTargets;
      _suppressBufferingUntil = null;

      final isRemote =
          request.source != null && !MediaSourceLocation.usesDirectPath(request.source!.kind, request.source!.location);
      _currentMediaIsRemote = isRemote;
      // 本地媒体先执行零阻塞的同级 Fonts/ 原位直挂检测；若无原位目录，则与 loadfile 并行异步解包 Fonts.zip。
      var asyncLocalFontZip = false;
      if (!isRemote) {
        final inPlaceDir = await _resolveLocalInPlaceFontsDir(resolved.mediaTarget);
        if (_disposed || _closingSilenced || generation != _loadGeneration) {
          return;
        }
        final targetFontsDir = inPlaceDir ?? _defaultSubFontsDir;
        if (targetFontsDir.isNotEmpty) {
          applySubFontsDir(targetFontsDir);
        }
        asyncLocalFontZip = inPlaceDir == null;
      } else if (_defaultSubFontsDir.isNotEmpty) {
        applySubFontsDir(_defaultSubFontsDir);
      }

      MpvQualityProfile.applyRuntimeStreamProfile(
        client,
        isRemoteStream: isRemote,
        isAudio: false,
        config: _lastQualityConfig,
        isAndroidOverride: _useAndroidSurfaceSession,
        logStore: logStore,
      );
      if (isRemote) {
        client.setPropertyInt64(
          'demuxer-readahead-secs',
          MpvQualityProfile.resolveDemuxerReadaheadSecs(
            playbackSpeed: _currentSpeed,
            isRemoteStream: true,
            isAndroid: _useAndroidSurfaceSession,
          ),
        );
      }
      onApplyAudiophileSafetyChain?.call(client);

      if (request.startSeconds > 0) {
        final formattedStart = request.startSeconds == request.startSeconds.roundToDouble()
            ? request.startSeconds.toInt().toString()
            : request.startSeconds.toStringAsFixed(3);
        final startRc = client.setPropertyString('start', '+$formattedStart');
        if (startRc < 0) {
          client.setPropertyDouble('start', request.startSeconds);
        }
        _pendingInitialSeekSeconds = request.startSeconds;
      } else {
        client.setPropertyString('start', 'none');
        _pendingInitialSeekSeconds = null;
      }
      if (_disposed || _closingSilenced || generation != _loadGeneration) {
        return;
      }
      client.setPropertyDouble('sub-delay', 0.0);
      client.setPropertyDouble('audio-delay', 0.0);
      client.setPropertyString('vid', _videoTrackEnabled ? 'auto' : 'no');
      _applyAspectModeToClient(client, _aspectMode);
      client.setPropertyFlag('mute', _isMuted);
      if (onTriggerMicroFadeIn != null) {
        client.setPropertyDouble('volume', _isMuted ? _desiredVolume : 0.0);
      }
      client.setPropertyFlag('pause', !request.startPlaying);

      final previousTokens = List<String>.from(_activeStreamTokens);
      _activeStreamTokens.clear();
      final mainToken = resolved.streamToken;
      if (mainToken != null) {
        _activeStreamTokens.add(mainToken);
        final displaced = onBindMainStreamLease?.call(mainToken);
        if (displaced != null &&
            displaced.isNotEmpty &&
            displaced != mainToken &&
            !previousTokens.contains(displaced)) {
          previousTokens.add(displaced);
        }
        previousTokens.remove(mainToken);
      }
      adopted = true;
      _submittedGeneration = generation;
      final rc = client.commandAsync(0, ['loadfile', resolved.mediaTarget, 'replace']);
      await _unregisterTokens(previousTokens);
      if (_disposed || _closingSilenced || generation != _loadGeneration) {
        return;
      }
      if (rc < 0) {
        _reportLoadFailure(client, rc);
        return;
      }

      if (asyncLocalFontZip) {
        unawaited(_extractLocalFontZipInBackground(resolved.mediaTarget, generation: generation));
      }

      if (request.source != null &&
          !MediaSourceLocation.usesDirectPath(request.source!.kind, request.source!.location)) {
        if ((Platform.environment.containsKey('FLUTTER_TEST') || Platform.environment.containsKey('DART_TEST'))) {
          unawaited(_discoverAndAttachRemoteSidecars(request, generation: generation));
        } else {
          // 优先让主视频流独占远程通道完成首帧建联，待 FileLoaded 后再异步补扫目录与下载外挂字幕。
          _pendingRemoteSidecarJob = (request: request, generation: generation);
        }
      }
    } finally {
      final token = resolved.streamToken;
      if (!adopted && token != null) await _unregisterTokens([token]);
    }
  }

  void _reportLoadFailure(LibMpvClient client, int code) {
    _loadFailed = true;
    _firstFrameWatchdogTimer?.cancel();
    onFatalError?.call('视频装载失败（${client.errorString(code)}）');
  }
}
