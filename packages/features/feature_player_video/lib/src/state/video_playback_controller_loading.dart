part of 'video_playback_controller.dart';

extension _VideoPlaybackControllerLoading on VideoPlaybackController {
  Future<void> _initialize(VideoLaunchRequest request, int epoch) async {
    final existingSession = _session;
    final hasLiveSession = existingSession != null && !existingSession.isDisposed;
    final canKeepCurrentMedia = hasLiveSession && _state.currentBundle != null;
    if (!canKeepCurrentMedia) {
      _setState(
        _state.copyWith(
          isInitializing: true,
          isBuffering: true,
          hasFirstFrame: false,
          isClosing: false,
          clearError: true,
          clearSkipWindow: true,
          clearHwdecReason: true,
        ),
      );
    }

    final cached = request.initialBundle;
    final bundle = cached != null && cached.work.id == request.workId
        ? VideoBundleLoader.refreshHistory(cached, env.databases.userState.playbackRecords)
        : await VideoBundleLoader.load(databases: env.databases, workId: request.workId);
    if (_disposed || epoch != _initEpoch) return;

    if (bundle == null || bundle.variants.isEmpty) {
      if (canKeepCurrentMedia) {
        showTransientNotice('目标作品暂无可播放的视频文件', isError: true);
        return;
      }
      _setState(_state.copyWith(isInitializing: false, isBuffering: false, errorMessage: '未找到可播放的视频物理文件'));
      return;
    }

    final resolved = VideoSeriesHelper.resolveInitialTarget(bundle, request);
    final episode = resolved.episode;
    final variant = resolved.variant;
    if (_ExternalVideoRelay.isActive(env, episode)) {
      if (canKeepCurrentMedia || _state.isExternalRelayActive) {
        showTransientNotice(_externalPlaybackMessage);
      } else {
        _setState(_state.copyWith(isInitializing: false, isBuffering: false, errorMessage: _externalPlaybackMessage));
      }
      return;
    }
    if (!request.matchesTarget(episode.workId, episode.id, variant.id) || !_validTarget(bundle, episode, variant)) {
      const message = '指定视频文件已不存在或与分集不符，请重新选择';
      if (canKeepCurrentMedia) {
        showTransientNotice(message, isError: true);
      } else {
        _setState(_state.copyWith(isInitializing: false, isBuffering: false, errorMessage: message));
      }
      return;
    }
    final source = bundle.sourcesById[variant.sourceId];

    // 未编排的单文件使用合成分集编号，不在按逻辑分集批量读取的历史快照中。
    final existingRecord = bundle.episodes.isEmpty
        ? _resumeRecord(bundle.work.id, episode.id, [variant])
        : bundle.playbackByEpisodeId[episode.id.value];
    final initialCompleted = existingRecord?.isCompleted ?? false;
    _hasCompletedCurrentEpisode = initialCompleted;
    if (initialCompleted) {
      _emittedCompletedEpisodes.add(episode.id.value);
    } else {
      _emittedCompletedEpisodes.remove(episode.id.value);
    }

    var startSec = (request.initialPositionSeconds ?? 0).toDouble();
    if (request.initialPositionSeconds == null &&
        existingRecord != null &&
        !existingRecord.isCompleted &&
        existingRecord.positionSeconds >= 6) {
      startSec = existingRecord.positionSeconds.toDouble();
    }

    final prefs = env.preferencesStore.read();
    final qualityConfig = prefs.qualityConfig;
    final safetyDecision = _evaluateVariantHwdecSafety(variant);
    final volume100 = (prefs.volume.clamp(0.0, 1.0)) * 100.0;

    // 新目标通过校验后，再结束旧媒体的定时保存与完播统计。
    _cancelAllTimers();
    _resetWatchMedia();
    _skipPlan = null;
    _autoSkippedOpeningForEpisode = false;
    _autoSkippedEndingForEpisode = false;
    _lastSavedPosSeconds = startSec;

    positionNotifier.value = Duration(milliseconds: (startSec * 1000).round());
    durationNotifier.value = existingRecord != null && existingRecord.durationSeconds > 0
        ? Duration(seconds: existingRecord.durationSeconds)
        : Duration.zero;
    bufferedNotifier.value = Duration.zero;

    final initialFullscreen = hasLiveSession ? _state.isFullscreen : await env.hostWindow.isFullScreen();
    if (_disposed || epoch != _initEpoch) return;
    _setState(
      VideoPlaybackState(
        isInitializing: false,
        isBuffering: env.libMpvClientFactory != null,
        hasFirstFrame: false,
        isPlaying: false,
        isClosing: false,
        miniMode: _state.miniMode,
        desktopMiniLayoutPending: _state.desktopMiniLayoutPending,
        currentWork: bundle.work,
        currentBundle: bundle,
        currentEpisode: episode,
        currentVariant: variant,
        textureId: _session?.textureId ?? _state.textureId,
        windowsUnderlayActive: _session?.underlayActive ?? _state.windowsUnderlayActive,
        renderBackend: _state.renderBackend,
        adapterName: _state.adapterName,
        durationSeconds: durationNotifier.value.inSeconds.toDouble(),
        speed: qualityConfig.defaultSpeed,
        volume: volume100,
        isMuted: prefs.isMuted,
        isFullscreen: initialFullscreen,
        audioOnlyMode: _state.audioOnlyMode,
        aspectMode: _state.aspectMode,
        windowBrightness: _state.windowBrightness,
        probeOverlayVisible: _state.probeOverlayVisible,
        sideSheetOpen: _state.sideSheetOpen,
        availableAudioDevices: _state.availableAudioDevices,
        availableShaders: env.shaderDiscoveryService.state.files,
        trackMemory: hasLiveSession
            ? _state.trackMemory
            : CrossEpisodeTrackMemory(
                audioLang: prefs.preferredAudioLangs.firstOrNull,
                subLang: prefs.preferredSubtitleLangs.firstOrNull,
              ),
        isCompletedCurrentEpisode: initialCompleted,
        hwdecForcedSoftwareReason: safetyDecision.allowHardwareDecode ? null : safetyDecision.reason,
      ),
    );

    if (!safetyDecision.allowHardwareDecode && safetyDecision.reason != null && safetyDecision.reason!.isNotEmpty) {
      showTransientNotice(safetyDecision.reason!);
    }

    // 着色器列表仅供设置面板展示，当前已选路径由 MPV 初始化独立核验。
    // 发现新文件不阻塞窗口和媒体装载。
    unawaited(env.shaderDiscoveryService.refresh());

    if (!hasLiveSession) {
      final previousWindowSetup = _windowSetup;
      if (previousWindowSetup != null) await previousWindowSetup;
      if (_disposed || epoch != _initEpoch) return;
      final setup = _preparePlaybackWindow();
      _windowSetup = setup;
      try {
        await setup;
      } finally {
        if (identical(_windowSetup, setup)) _windowSetup = null;
      }
      if (_disposed || epoch != _initEpoch) return;
      if (env.platform != KonataPlatform.windows) {
        _setState(_state.copyWith(isFullscreen: true));
      }
    }

    if (env.libMpvClientFactory == null && Platform.environment.containsKey('FLUTTER_TEST')) {
      _setState(_state.copyWith(isInitializing: false, isBuffering: false, hasFirstFrame: true));
      return;
    }

    await _startOrReloadSession(
      bundle: bundle,
      episode: episode,
      variant: variant,
      source: source?.toReadView(),
      qualityConfig: qualityConfig,
      startSeconds: startSec,
      volume100: volume100,
      startPlaying: request.initialPlaying,
    );
  }

  Future<void> _startOrReloadSession({
    required VideoWorkBundle bundle,
    required EpisodeRecord episode,
    required MediaVariantRecord variant,
    required MediaSourceView? source,
    required PlaybackQualityConfig qualityConfig,
    required double startSeconds,
    required double volume100,
    bool startPlaying = true,
  }) async {
    final existingSession = _session;
    _retryRequest = VideoLaunchRequest(
      workId: bundle.work.id,
      episodeId: episode.id,
      variantId: variant.id,
      initialPositionSeconds: startSeconds.round(),
      initialPlaying: startPlaying,
    );
    final loadReq = EmbeddedVideoLoadRequest(
      workId: bundle.work.id.value,
      variant: variant,
      source: source,
      startSeconds: startSeconds,
      startPlaying: startPlaying,
    );

    if (existingSession != null) {
      _ensureSubtitleMemoryEngine().resetForPhysicalMediaEpoch();
      _beginWatchMedia(existingSession, episode, variant);
      final media = _watchMedia;
      try {
        await existingSession.loadMediaVariant(
          loadReq,
          trackMemory: _state.trackMemory,
          trackPreferences: env.preferencesStore.read().trackPreferences,
        );
      } catch (error, stack) {
        if (_watchMedia != media || _disposed || _closing) return;
        await _handleLoadException(existingSession, error, stack);
        return;
      }
      if (media == null || !_matchesWatchMedia(media) || _state.errorMessage != null) {
        return;
      }
      _warmUpThumbnails(variant, source);
      return;
    }

    final session = EmbeddedMpvSession(
      storageRoot: env.storageRoot,
      streamBridge: env.streamBridge,
      logStore: env.diagnosticLog,
      clientFactory: env.libMpvClientFactory,
      nativeClientAcquirer: ({onEvicted}) async {
        final acquired = await env.playbackEngine.acquireExclusiveNativeClient(
          stage: PlaybackStageKind.video,
          factoryOverride: env.libMpvClientFactory,
          onEvicted: onEvicted,
        );
        _ownedNativeInstanceId = acquired.nativeInstanceId;
        return acquired.client;
      },
      nativeClientReleaser: (client) => env.playbackEngine.releaseNativeClient(client),
      desktopSurfaceBridge: env.desktopSurfaceBridge,
      desktopProfileDelegate: env.desktopProfileDelegate,
      gatewayFactory: env.gatewayFactory,
      subtitleDirectoryIndex: env.subtitleDirectoryIndex,
      androidSurfacePort: env.androidSurfacePort,
      mediaStorePublisher: env.mediaStorePublisher,
      fontPoolManager: env.fontPoolManager,
      isWindowsOverride: env.platform == KonataPlatform.windows,
      isAndroidOverride: env.platform != KonataPlatform.windows,
    );

    _session = session;
    _bindSessionCallbacks(session);

    _beginWatchMedia(session, episode, variant);
    final media = _watchMedia;

    session.setMute(_state.isMuted);
    // 首次载入前传入已有布局，后续切集沿用有效位置，避免首帧复位再抬升。
    session.setSubtitleHudLiftPercent(_currentSubtitleHudLiftPercent);
    try {
      await session.initializeAndLoad(
        request: loadReq,
        qualityConfig: qualityConfig,
        trackMemory: _state.trackMemory,
        trackPreferences: env.preferencesStore.read().trackPreferences,
        initialVolume: volume100 * _audioFocusGain,
      );
    } catch (error, stack) {
      if (_watchMedia != media || _disposed || _closing) return;
      await _handleLoadException(session, error, stack);
      return;
    }

    if (media == null || !_matchesWatchMedia(media) || _state.errorMessage != null) {
      return;
    }
    _warmUpThumbnails(variant, source);
  }

  Future<void> _handleLoadException(EmbeddedMpvSession session, Object error, StackTrace stack) async {
    _logWindowFailure('video_load_failed', '视频装载失败', error, stack);
    if (!identical(_session, session)) return;
    if (!session.isInitialized) {
      _session = null;
      _resetWatchMedia();
      env.audiophileCoordinator.detachSession(this);
      _failPlayback('无法初始化播放会话，请重试');
      await session.dispose();
      return;
    }
    _failPlayback('无法装载视频，请检查媒体源后重试');
  }

  // 健康时不增加请求。仅在首帧前路径失效时核对一次，不在原件与副本间反复跳转。
  Future<void> _tryEquivalentCopy() async {
    final epoch = _initEpoch;
    final request = _retryRequest;
    final binding = _videoBinding;
    final factory = env.gatewayFactory;
    final media = _watchMedia;
    if (request == null ||
        binding == null ||
        factory == null ||
        media == null ||
        _copyRetryTarget == (epoch, binding.variant.id)) {
      return;
    }
    bool active() =>
        _matchesWatchMedia(media) &&
        identical(_retryRequest, request) &&
        _initEpoch == epoch &&
        _state.errorMessage != null &&
        binding.isCurrent;
    if (!active() || (_state.currentBundle?.equivalentCopies(binding.variant).isEmpty ?? true)) return;
    final path = binding.variant.relativePath.replaceAll('\\', '/');
    try {
      final gateway = await factory.create(binding.source.toReadView());
      final List<RemoteEntry> entries;
      try {
        if (!active()) return;
        entries = await gateway.listDirectory(SourcePathRules.parentDirOf(path)).timeout(const Duration(seconds: 5));
      } finally {
        await gateway.close();
      }
      if (!active()) return;
      final files = {
        for (final e in entries)
          if (!e.isDirectory) e.relativePath.replaceAll('\\', '/'): e,
      };
      if (files.containsKey(path)) return;
      // 读取目录期间可能重新刮削或手动锁定，按最新记录再次确认。
      final bundle = await VideoBundleLoader.load(databases: env.databases, workId: request.workId);
      if (bundle == null || !active()) return;
      final original = bundle.variants.where((v) => v.id == binding.variant.id).firstOrNull;
      if (original == null) return;
      final target = bundle.equivalentCopies(original).where((v) {
        final file = files[v.relativePath.replaceAll('\\', '/')];
        return file != null &&
            file.size == v.fileSize &&
            (v.remoteFileId == null || v.remoteFileId == file.remoteFileId);
      }).firstOrNull;
      if (target == null) return;
      _copyRetryTarget = (epoch + 1, target.id);
      await initialize(
        VideoLaunchRequest(
          workId: request.workId,
          episodeId: request.episodeId,
          variantId: target.id,
          initialPositionSeconds: request.initialPositionSeconds,
          initialPlaying: request.initialPlaying,
          initialBundle: bundle,
        ),
      );
      if (!_disposed &&
          !_closing &&
          _initEpoch == epoch + 1 &&
          _state.currentVariant.id == target.id &&
          _state.errorMessage == null) {
        showTransientNotice('原路径不可用，已切换到同集的另一份文件');
      }
    } catch (error, stack) {
      if (active()) _logWindowFailure('video_copy_check_failed', '同集副本核对失败', error, stack);
    }
  }

  void _failPlayback(String message) {
    if (_disposed || _closing || _state.errorMessage != null) return;
    final position = _positionForPersistence();
    final hadFirstFrame = _state.hasFirstFrame;
    final work = _state.currentWork;
    if (work != null && _state.hasPlayableMedia) {
      _retryRequest = VideoLaunchRequest(
        workId: work.id,
        episodeId: _state.currentEpisode.id,
        variantId: _state.currentVariant.id,
        initialPositionSeconds: position.round(),
        initialPlaying: _state.hasFirstFrame ? _state.isPlaying : _retryRequest?.initialPlaying ?? true,
      );
    }
    _cancelAllTimers();
    _microFadeDriver.cancel();
    _watchFirstFrame = false;
    _session?.setPlaying(false);
    _session?.setPositionObservationEnabled(false);
    positionNotifier.value = Duration(milliseconds: (position * 1000).round());
    _setState(
      _state.copyWith(
        isInitializing: false,
        isPlaying: false,
        isBuffering: false,
        hasFirstFrame: false,
        clearTransientNotice: true,
        errorMessage: message,
      ),
    );
    if (hadFirstFrame) unawaited(persistProgressNow(positionSeconds: position));
    if (systemPipActive) unawaited(persistPipRecoverySnapshot());
  }

  void _warmUpThumbnails(MediaVariantRecord variant, MediaSourceView? source) {
    unawaited(
      thumbnailService.warmUp(
        variant: variant,
        source: source,
        chapters: _state.chapters,
        durationSeconds: _state.durationSeconds > 0 ? _state.durationSeconds : null,
      ),
    );
  }
}
