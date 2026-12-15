part of 'video_playback_controller.dart';

/// 视频控制器进度落盘、完播事件发布、宿主窗口与外置播放器接力扩展。
extension VideoPlaybackControllerWindowAndPersistence
    on VideoPlaybackController {
  void _recordWatchedCompletion(double position, _WatchCompletion completion) {
    _watchCompletion = completion;
    _hasCompletedCurrentEpisode = true;
    _syncWatchTimer();
    unawaited(persistProgressNow(positionSeconds: position));
  }

  double _positionForPersistence() {
    final relay = _relayPosition;
    if (relay != null) return relay;
    final session = _session;
    if (_state.hasFirstFrame && session != null) {
      final position = session.readPositionForPersistence();
      if (!session.isPositionObservationEnabled) {
        // 退订后界面时钟停在旧帧。原生时间短暂不可用时沿用本片最近一次有效采样。
        if (position != null) _hiddenSampleSeconds = position;
        final sampled = _hiddenSampleSeconds;
        if (sampled != null) return sampled;
      } else if (position != null) {
        return position;
      }
    }
    return positionNotifier.value.inMilliseconds / 1000.0;
  }

  /// 持久化当前播放位置与完播状态，仅在完播状态首次达成时发布领域事件。
  Future<void> persistProgressNow({double? positionSeconds}) =>
      _persistProgressSnapshot(
        positionSeconds: positionSeconds ?? _positionForPersistence(),
      );

  /// 系统退出或转入后台前只采样正在播放的会话，准备中的零时钟不能覆盖原断点。
  Future<void> persistBeforeSuspend() async {
    if (_disposed ||
        _closing ||
        !_state.isPlaying ||
        !_state.hasFirstFrame ||
        _state.isInitializing ||
        _state.errorMessage != null) {
      return;
    }
    try {
      await persistProgressNow();
    } catch (error, stack) {
      _logWindowFailure(
        'video_suspend_save_failed',
        '离开应用时保存视频断点失败',
        error,
        stack,
      );
    }
  }

  Future<void> _persistProgressSnapshot({
    required double positionSeconds,
    _WatchCompletion? closingCompletion,
  }) async {
    final work = _state.currentWork;
    if (work == null || !_state.hasPlayableMedia) return;

    final episode = _state.currentEpisode;
    final variant = _state.currentVariant;
    final source = _state.currentBundle?.sourcesById[variant.sourceId];

    final posInt = positionSeconds.round();
    final computedCompleted = _hasCompletedCurrentEpisode;
    // 同一物理媒体已有实测完播时长时，未知或旧界面时长不能覆盖它。
    final completion = _closing
        ? closingCompletion
        : _verifiedWatchCompletion();
    final durInt =
        (computedCompleted &&
                    completion != null &&
                    completion == _watchCompletion
                ? completion.durationSeconds
                : _state.durationSeconds)
            .round();
    // 已存过的完播也须去重，避免后台清空历史后由静止会话重新写回。
    if (computedCompleted == _state.isCompletedCurrentEpisode &&
        (_lastSavedPosSeconds - posInt).abs() < 1.0) {
      return;
    }
    final now = (env.nowMs ?? () => DateTime.now().millisecondsSinceEpoch)();
    final bundle = _state.currentBundle;
    if (bundle == null || !_validTarget(bundle, episode, variant)) return;
    final dao = env.databases.userState.playbackRecords;
    final existing = dao.findLatestByEpisode(episode.id, workId: work.id);
    final entity = PlaybackRecordEntity(
      id:
          existing?.id ??
          dao.availableRecordId(
            '${work.id.value}::${episode.id.value}',
            workId: work.id,
            episodeId: episode.id,
          ),
      canonicalKey: existing?.canonicalKey ?? episode.canonicalKey,
      workId: work.id,
      episodeId: episode.id,
      variantId: variant.id,
      seasonNumber: episode.seasonNumber,
      episodeNumber: episode.episodeNumber,
      episodeTitle: EpisodeTitleFormatter.formatCardTitle(
        episode: episode.toSummaryView(),
        workTitle: work.title,
        workMediaType: work.tmdbMediaType,
        mainEpisodeCount: _state.currentBundle?.mainEpisodes.length,
      ),
      sourceKind: source?.kind ?? MediaSourceKind.local,
      playedAtMs: now,
      positionSeconds: posInt < 0 ? 0 : posInt,
      durationSeconds: durInt < 0 ? 0 : durInt,
      isCompleted: computedCompleted,
      updatedAtMs: now,
      sourceDeviceId: env.sourceDeviceId,
    );

    env.databases.userState.playbackRecords.upsert(entity);
    _lastSavedPosSeconds = posInt.toDouble();

    if (computedCompleted && _emittedCompletedEpisodes.add(episode.id.value)) {
      _hasCompletedCurrentEpisode = true;
      if (!_state.isCompletedCurrentEpisode) {
        _setState(
          _state.copyWith(
            currentBundle: _state.currentBundle?.withPlayback(entity),
            isCompletedCurrentEpisode: true,
          ),
        );
      }
      env.domainEventBus.publish(
        EpisodeCompletionChangedEvent(
          workId: work.id,
          episodeId: episode.id,
          completed: true,
          occurredAtMs: now,
        ),
      );
    }
  }

  /// 手动标记指定分集的看完或未看完状态，并向领域总线发布同步事件。
  Future<void> markEpisodeCompleted(
    EpisodeId episodeId, {
    bool completed = true,
  }) async {
    final work = _state.currentWork;
    final bundle = _state.currentBundle;
    if (_disposed || _closing || work == null || bundle == null) return;
    final isCurrent = episodeId == _state.currentEpisode.id;
    final targetEp = isCurrent
        ? _state.currentEpisode
        : bundle.episodes.where((ep) => ep.id == episodeId).firstOrNull;
    if (targetEp == null) return;
    final dao = env.databases.userState.playbackRecords;
    final existing = dao.findLatestByEpisode(episodeId, workId: work.id);
    final now = (env.nowMs ?? () => DateTime.now().millisecondsSinceEpoch)();

    final variants = bundle.variantsForEpisode(episodeId);
    final targetVariant = isCurrent
        ? _state.currentVariant
        : variants.where((v) => v.id == existing?.variantId).firstOrNull ??
              variants.firstOrNull;
    if (targetVariant == null) {
      final current = env.databases.library.episodes.findById(episodeId);
      if (current == null ||
          current.workId != work.id ||
          current.seasonNumber != targetEp.seasonNumber ||
          current.episodeNumber != targetEp.episodeNumber ||
          current.episodeNumberEnd != targetEp.episodeNumberEnd ||
          current.category != targetEp.category) {
        return;
      }
    } else if (!_validTarget(bundle, targetEp, targetVariant)) {
      showTransientNotice('分集或文件已变更，请刷新后重试', isError: true);
      return;
    }
    final posInt = isCurrent
        ? _positionForPersistence().round()
        : (existing?.positionSeconds ?? 0);
    final durInt = isCurrent
        ? (_verifiedWatchCompletion()?.durationSeconds ??
                  _state.durationSeconds)
              .round()
        : (existing?.durationSeconds ?? 0);

    final entity = PlaybackRecordEntity(
      id:
          existing?.id ??
          dao.availableRecordId(
            '${work.id.value}::${episodeId.value}',
            workId: work.id,
            episodeId: episodeId,
          ),
      canonicalKey: existing?.canonicalKey ?? targetEp.canonicalKey,
      workId: work.id,
      episodeId: episodeId,
      variantId:
          targetVariant?.id ??
          existing?.variantId ??
          VariantId.trusted('pending:${episodeId.value}'),
      seasonNumber: targetEp.seasonNumber,
      episodeNumber: targetEp.episodeNumber,
      episodeTitle: EpisodeTitleFormatter.formatCardTitle(
        episode: targetEp.toSummaryView(),
        workTitle: work.title,
        workMediaType: work.tmdbMediaType,
        mainEpisodeCount: _state.currentBundle?.mainEpisodes.length,
      ),
      sourceKind:
          bundle.sourcesById[targetVariant?.sourceId]?.kind ??
          existing?.sourceKind ??
          MediaSourceKind.local,
      playedAtMs: now,
      positionSeconds: posInt,
      durationSeconds: durInt,
      isCompleted: completed,
      updatedAtMs: now,
      sourceDeviceId: env.sourceDeviceId,
    );
    env.databases.userState.playbackRecords.upsert(entity);

    if (completed) {
      _emittedCompletedEpisodes.add(episodeId.value);
    } else {
      _emittedCompletedEpisodes.remove(episodeId.value);
    }

    if (isCurrent) {
      _lastSavedPosSeconds = posInt.toDouble();
      _hasCompletedCurrentEpisode = completed;
      if (!completed) _resetWatchTimeline();
      _syncWatchTimer();
    }
    _setState(
      _state.copyWith(
        currentBundle: _state.currentBundle?.withPlayback(entity),
        isCompletedCurrentEpisode: _hasCompletedCurrentEpisode,
      ),
    );

    env.domainEventBus.publish(
      EpisodeCompletionChangedEvent(
        workId: work.id,
        episodeId: episodeId,
        completed: completed,
        occurredAtMs: now,
      ),
    );
  }

  /// 单一窗口切换车道：关闭请求优先，在途宿主操作必须先结束。
  Future<void> _runWindowTransition(Future<void> Function() operation) async {
    if (_disposed ||
        _closing ||
        _windowCloseRequest != null ||
        _windowTransition != null ||
        _windowSetup != null) {
      return;
    }
    final transition = Completer<void>();
    _windowTransition = transition;
    try {
      await operation();
    } finally {
      _windowTransition = null;
      transition.complete();
    }
  }

  /// 切换桌面全屏与窗口还原状态（一律委托宿主窗口控制端口执行）。
  Future<void> toggleFullscreen() => _runWindowTransition(() async {
    if (_state.layoutMiniMode != VideoMiniMode.stage) return;
    try {
      final next = !await env.hostWindow.isFullScreen();
      if (_disposed || _closing || _windowCloseRequest != null) return;
      await _setConfirmedFullscreen(next);
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(isFullscreen: next));
      }
    } catch (error, stack) {
      _logWindowFailure('video_fullscreen_failed', '全屏切换失败', error, stack);
      if (_disposed || _closing) return;
      try {
        // 原生调用可能在改变窗口后才报错，重新读取实际状态而非猜测回滚结果。
        final actual = await env.hostWindow.isFullScreen();
        if (!_disposed && !_closing) {
          _setState(_state.copyWith(isFullscreen: actual));
        }
      } catch (error, stack) {
        _logWindowFailure(
          'video_fullscreen_query_failed',
          '读取全屏状态失败',
          error,
          stack,
        );
      }
      if (!_disposed && !_closing) {
        showTransientNotice('无法切换全屏，请重试', isError: true);
      }
    }
  });

  /// 进入可拖拽悬浮小窗或桌面迷你窗口模式并保存画中画断点恢复快照。
  ///
  /// [desktopAlwaysOnTop] 为 `true` 时同步将桌面窗口收拢为置顶迷你窗；
  /// 为 `false` 时仅在应用窗口内部挂载跨页可拖拽 16:9 悬浮视频小窗，不缩放宿主窗口。
  Future<void> enterMiniPlayer({
    double width = 360.0,
    double height = 202.5,
    bool desktopAlwaysOnTop = true,
  }) => _runWindowTransition(() async {
    if (_state.layoutMiniMode != VideoMiniMode.stage) return;
    final desktop =
        desktopAlwaysOnTop && env.platform == KonataPlatform.windows;
    final previousSideSheetOpen = _state.sideSheetOpen;
    try {
      await persistPipRecoverySnapshot();
      if (_disposed || _closing || _windowCloseRequest != null) return;
      if (desktop) {
        // 原生缩窗可能先于宿主调用返回，先切换小窗布局，避免全屏控制层挤入小视口。
        _setState(
          _state.copyWith(desktopMiniLayoutPending: true, sideSheetOpen: false),
        );
        await env.hostWindow.enterDesktopMiniWindow(
          width: width,
          height: height,
        );
        if (_disposed || _closing) {
          await env.hostWindow.exitDesktopMiniWindow();
        } else {
          _setState(
            _state.copyWith(
              miniMode: VideoMiniMode.desktop,
              desktopMiniLayoutPending: false,
              isFullscreen: false,
            ),
          );
        }
      } else if (env.platform != KonataPlatform.windows) {
        await _applyMobileWindow(stage: false, fullscreen: false);
      }
      if (!desktop && !_disposed && !_closing) {
        _setState(
          _state.copyWith(
            miniMode: VideoMiniMode.floating,
            sideSheetOpen: false,
            isFullscreen:
                env.platform == KonataPlatform.windows && _state.isFullscreen,
          ),
        );
      }
    } catch (error, stack) {
      _logWindowFailure('video_mini_enter_failed', '进入视频小窗失败', error, stack);
      var restored = true;
      var fullscreen = _state.isFullscreen;
      if (desktop && _state.desktopMiniLayoutPending) {
        try {
          await env.hostWindow.exitDesktopMiniWindow();
        } catch (error, stack) {
          restored = false;
          _logWindowFailure(
            'video_mini_enter_recovery_failed',
            '小窗进入失败后无法恢复窗口',
            error,
            stack,
          );
        }
        try {
          fullscreen = await env.hostWindow.isFullScreen();
        } catch (error, stack) {
          _logWindowFailure(
            'video_fullscreen_query_failed',
            '读取全屏状态失败',
            error,
            stack,
          );
        }
      }
      if (!_disposed && !_closing) {
        if (desktop && _state.desktopMiniLayoutPending) {
          _setState(
            _state.copyWith(
              desktopMiniLayoutPending: !restored,
              sideSheetOpen: restored && previousSideSheetOpen,
              isFullscreen: fullscreen,
            ),
          );
        }
        showTransientNotice(
          restored ? '无法进入小窗，请重试' : '窗口恢复失败，请回弹或关闭重试',
          isError: true,
        );
      }
      if (restored) await env.pipRecoveryStore.clear();
    }
  });

  /// 从悬浮小窗或桌面迷你窗回弹恢复至正常全屏播放舞台。
  Future<void> exitMiniPlayerToStage({bool enterFullscreen = false}) =>
      _runWindowTransition(
        () => _restoreMiniPlayerStage(enterFullscreen: enterFullscreen),
      );

  Future<void> _restoreMiniPlayerStage({required bool enterFullscreen}) async {
    if (_state.layoutMiniMode == VideoMiniMode.stage) return;
    var restored = false;
    var fullscreen = _state.isFullscreen;
    try {
      if (env.platform == KonataPlatform.windows) {
        if (_state.layoutMiniMode == VideoMiniMode.desktop) {
          await env.hostWindow.exitDesktopMiniWindow();
        }
      } else {
        await _applyMobileWindow(stage: true, fullscreen: true);
        fullscreen = true;
      }
      // 舞台已恢复，后续全屏或快照清理失败不能让界面退回小窗。
      restored = true;
      await _runWindowCleanup([
        if (env.platform == KonataPlatform.windows && enterFullscreen)
          () => _setConfirmedFullscreen(true),
        () async {
          fullscreen = await env.hostWindow.isFullScreen();
        },
        env.pipRecoveryStore.clear,
      ]);
    } catch (error, stack) {
      _logWindowFailure('video_mini_exit_failed', '恢复视频舞台失败', error, stack);
      if (!_disposed && !_closing) {
        showTransientNotice('无法恢复播放器，请重试', isError: true);
      }
    } finally {
      if (restored && !_disposed && !_closing) {
        _setState(
          _state.copyWith(
            miniMode: VideoMiniMode.stage,
            desktopMiniLayoutPending: false,
            isFullscreen: fullscreen,
          ),
        );
      }
    }
  }

  /// 所有全屏请求共享宿主确认，不能把静默拒绝视作成功。
  Future<void> _setConfirmedFullscreen(bool requested) async {
    await env.hostWindow.setFullScreen(requested);
    if (await env.hostWindow.isFullScreen() != requested) {
      throw StateError('宿主未确认全屏切换');
    }
  }

  /// 移动端方向与系统栏按同一意图切换；失败时恢复原会话窗口。
  Future<void> _applyMobileWindow({
    required bool stage,
    required bool fullscreen,
  }) async {
    final previousStage = _windowLandscape;
    final previousFullscreen = await env.hostWindow.isFullScreen();
    try {
      await env.hostWindow.setPreferredLandscape(stage);
      _windowLandscape = stage;
      await _setConfirmedFullscreen(fullscreen);
    } catch (error, stack) {
      try {
        await _runWindowCleanup([
          () async {
            await env.hostWindow.setPreferredLandscape(previousStage);
            _windowLandscape = previousStage;
          },
          () => _setConfirmedFullscreen(previousFullscreen),
        ]);
      } catch (_) {
        // 各回滚步骤的失败已单独记录，保留首次操作异常。
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _preparePlaybackWindow() async {
    if (env.platform == KonataPlatform.windows) {
      await env.hostWindow.setPreferredLandscape(true);
      _windowLandscape = true;
      await env.hostWindow.setKeepScreenOn(true);
    } else {
      await _applyMobileWindow(stage: true, fullscreen: true);
    }
  }

  bool _needsMobileScreenOn(VideoPlaybackState state) =>
      env.platform != KonataPlatform.windows &&
      state.isPlaying &&
      state.hasFirstFrame &&
      !state.audioOnlyMode &&
      !state.isClosing &&
      state.errorMessage == null;

  void _logWindowFailure(
    String code,
    String message,
    Object error,
    StackTrace stack,
  ) {
    env.diagnosticLog?.logError(
      subsystem: DiagnosticSubsystem.playback,
      code: code,
      message: message,
      error: error,
      stackTrace: stack,
    );
  }

  /// 清理阶段每项独立执行，首个异常不得阻断后续系统状态恢复。
  Future<void> _runWindowCleanup(
    List<Future<void> Function()> operations,
  ) async {
    Object? firstError;
    StackTrace? firstStack;
    for (final operation in operations) {
      try {
        await operation();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
        _logWindowFailure(
          'video_window_cleanup_failed',
          '恢复播放窗口状态失败',
          error,
          stack,
        );
      }
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }

  Future<void> _restorePlaybackWindow() => _runWindowCleanup([
    () => env.hostWindow.setKeepScreenOn(false),
    if (env.platform != KonataPlatform.windows)
      () => _setConfirmedFullscreen(false),
    () async {
      await env.hostWindow.setPreferredLandscape(false);
      _windowLandscape = false;
    },
  ]);

  /// 写入当前进度的画中画可恢复快照。
  Future<void> persistPipRecoverySnapshot() async {
    final work = _state.currentWork;
    if (_disposed || _closing || work == null || !_state.hasPlayableMedia) {
      return;
    }
    final posInt = _positionForPersistence().round();
    final now = (env.nowMs ?? () => DateTime.now().millisecondsSinceEpoch)();
    await env.pipRecoveryStore.saveSnapshot(
      PipPlaybackRecoverySnapshot(
        workId: work.id.value,
        episodeId: _state.currentEpisode.id.value,
        variantId: _state.currentVariant.id.value,
        positionSeconds: posInt < 0 ? 0 : posInt,
        isPlaying: _state.isPlaying,
        updatedAtMs: now,
      ),
    );
  }

  /// 检查并读取最近有效的画中画异常中断恢复快照。
  Future<PipPlaybackRecoverySnapshot?> checkRecoverablePipSnapshot() =>
      env.pipRecoveryStore.readFreshSnapshot(
        now: env.nowMs != null
            ? DateTime.fromMillisecondsSinceEpoch(env.nowMs!())
            : null,
      );

  /// 控制技术探针浮层开关，关闭时立即终止后台轮询定时器。
  void setProbeOverlayVisible(bool visible) {
    if (_state.probeOverlayVisible == visible) return;
    _setState(_state.copyWith(probeOverlayVisible: visible));
    if (visible) {
      refreshProbeOnce();
    }
    _syncTimersForActivity();
  }

  /// 打开或收起右侧毛玻璃参数侧栏。
  void setSideSheetOpen(bool open) {
    if (_state.sideSheetOpen == open) return;
    _setState(_state.copyWith(sideSheetOpen: open));
  }

  /// 调整移动端虚拟亮度预览值（0.0 到 1.0）。
  void setWindowBrightness(double brightness) {
    final clamped = brightness.clamp(0.05, 1.0).toDouble();
    _setState(_state.copyWith(windowBrightness: clamped));
  }

  /// 以当前视口所有者协调跨路由交接，已卸载视口不能隐藏新视口。
  Future<void> updateHardwareViewport({
    required Object owner,
    required int leftPx,
    required int topPx,
    required int rightPx,
    required int bottomPx,
    required double cornerRadiusPx,
    required bool visible,
  }) async {
    if (_disposed) return;
    if (visible) {
      if (_closing || _state.audioOnlyMode || _state.errorMessage != null) {
        return;
      }
      _hardwareViewportOwner = owner;
    } else {
      if (!identical(_hardwareViewportOwner, owner)) return;
      _hardwareViewportOwner = null;
    }
    if (env.platform == KonataPlatform.windows) {
      await syncWindowsUnderlayViewport(
        leftPx: leftPx,
        topPx: topPx,
        rightPx: rightPx,
        bottomPx: bottomPx,
        cornerRadiusPx: cornerRadiusPx,
        visible: visible,
      );
    } else {
      final port = env.androidSurfacePort;
      if (port == null || port.isDisposed) return;
      if (visible) {
        await port.syncViewportRect(
          leftPx: leftPx,
          topPx: topPx,
          rightPx: rightPx,
          bottomPx: bottomPx,
          cornerRadiusPx: cornerRadiusPx,
        );
      } else {
        await port.hideViewport();
      }
    }
  }

  /// 同步桌面端底层直通视频输出宿主的物理像素矩形视口与圆角裁切。
  Future<void> syncWindowsUnderlayViewport({
    required int leftPx,
    required int topPx,
    required int rightPx,
    required int bottomPx,
    double cornerRadiusPx = 0.0,
    bool visible = true,
  }) async {
    await _session?.setWindowsUnderlayViewport(
      leftPx: leftPx,
      topPx: topPx,
      rightPx: rightPx,
      bottomPx: bottomPx,
      cornerRadiusPx: cornerRadiusPx,
      visible: visible,
    );
  }

  /// 动态调整桌面共享纹理目标分辨率（在悬浮小窗收放期间节流缩降像素负载）。
  Future<void> resizeDesktopSurfaceTarget(int width, int height) async {
    await _session?.resizeDesktopSurfaceTarget(width, height);
  }

  /// 在运行期动态绑定或热重绑移动平台视频硬件表面控制端口。
  Future<void> attachAndroidSurface(AndroidVideoSurfacePort surfacePort) async {
    await _session?.attachOrRebindAndroidSurface(surfacePort);
  }

  /// 移动平台画中画状态切换后原地重绑当前视频表面。
  Future<void> rebindAndroidSurface() async {
    await _session?.rebindCurrentAndroidSurface();
  }

  /// 通过外部桌面播放器网关接力播放当前视频分集并回写观看进度。
  Future<LaunchPlaybackResult> launchExternalVideoPlayer({
    String? targetId,
    String? preferredKindKey,
  }) async {
    final relay = env.desktopRelayGateway;
    final work = _state.currentWork;
    if (_disposed ||
        _closing ||
        relay == null ||
        work == null ||
        !_state.hasPlayableMedia) {
      return const LaunchPlaybackResult(
        launched: false,
        message: '当前平台未配置桌面外部播放器接力服务',
      );
    }
    final epoch = ++_relayEpoch;
    bool stillCurrent() => !_disposed && !_closing && epoch == _relayEpoch;
    final posSec = _positionForPersistence().round();
    await setPlaying(false);
    if (!stillCurrent()) {
      return const LaunchPlaybackResult(launched: false, message: '播放目标已变更');
    }
    final variant = _state.currentVariant;
    final episode = _state.currentEpisode;
    final bundle = _state.currentBundle;
    if (bundle == null || !_validTarget(bundle, episode, variant)) {
      return const LaunchPlaybackResult(
        launched: false,
        message: '播放目标已变更，请刷新后重试',
      );
    }
    final source = bundle.sourcesById[variant.sourceId];
    final progress = VideoRelayProgress((
      positionSeconds,
      durationSeconds, {
      required isFinal,
    }) async {
      if (!stillCurrent() || !_validTarget(bundle, episode, variant)) return;
      // 接力期间原生播放器停在交接点，不能用旧时间覆盖外部播放器回报。
      _hiddenSampleSeconds = null;
      _relayPosition = positionSeconds.toDouble();
      handleDurationUpdate(durationSeconds.toDouble());
      positionNotifier.value = Duration(seconds: positionSeconds);
      if (isFinal) {
        await persistProgressNow(positionSeconds: _relayPosition);
      }
    });
    final result = await relay.launchVideo(
      work: work,
      episode: episode.toSummaryView(),
      variant: variant,
      source: source?.toReadView(),
      targetId: targetId,
      preferredKindKey: preferredKindKey,
      startSeconds: posSec,
      mainEpisodeCount: bundle.mainEpisodes.length,
      onProgressUpdate: progress.receive,
    );
    await progress.confirm(result.launched && stillCurrent());
    if (stillCurrent()) {
      showTransientNotice(result.message, isError: !result.launched);
    }
    return result;
  }

  /// 安全停止全部定时器、释放渲染表面与原生播放器会话（退出页面时调用）。
  Future<void> closeSession() {
    final pending = _windowCloseRequest;
    if (pending != null) return pending.future;
    if (_disposed || _closing) return Future<void>.value();
    final request = Completer<void>();
    _windowCloseRequest = request;
    unawaited(_finishCloseRequest(request));
    return request.future;
  }

  Future<void> _finishCloseRequest(Completer<void> request) async {
    try {
      final transition = _windowTransition;
      if (transition != null) await transition.future;
      if (!_disposed) await _closeSession();
      request.complete();
    } catch (error, stack) {
      request.completeError(error, stack);
    } finally {
      _windowCloseRequest = null;
    }
  }

  Future<void> _closeSession() async {
    // 先确认桌面窗口恢复成功，再销毁播放实例，失败时仍可重试。
    if (_state.layoutMiniMode == VideoMiniMode.desktop) {
      await _restoreMiniPlayerStage(enterFullscreen: false);
      if (_state.layoutMiniMode != VideoMiniMode.stage) {
        throw StateError('窗口恢复失败，请重试');
      }
    }
    final closingPosition = _positionForPersistence();
    final closingCompletion = _verifiedWatchCompletion();
    _closing = true;
    ++_initEpoch;
    env.cloudSubsetCoordinator?.cancelAllCloudSubsetTasks();
    _cancelAllTimers();
    _currentSubtitleHudLiftPercent = 0.0;
    _session?.setSubtitleHudLiftPercent(0.0);
    _setState(_state.copyWith(isClosing: true, isPlaying: false));
    final session = _session;
    _session = null;
    session?.silenceAndDetachForClose();
    env.audiophileCoordinator.detachSession(this);
    try {
      await Future.wait([
        _persistProgressSnapshot(
          positionSeconds: closingPosition,
          closingCompletion: closingCompletion,
        ),
        thumbnailService.release(),
        if (session != null) session.dispose(),
      ]);
    } finally {
      env.playbackEngine.resetSession(
        stage: PlaybackStageKind.video,
        nativeInstanceId: _ownedNativeInstanceId,
      );
      final setup = _windowSetup;
      await _runWindowCleanup([
        if (setup != null) () => setup,
        env.pipRecoveryStore.clear,
        _restorePlaybackWindow,
      ]);
    }
  }
}
