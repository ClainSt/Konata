part of 'video_playback_controller.dart';

/// 视频控制器分集导航、版本切换、系列切换与智能跳过扩展。
extension VideoPlaybackControllerEpisodes on VideoPlaybackController {
  /// 当前作品排好序的可播剧集清单。
  List<EpisodeRecord> get orderedEpisodes => _state.currentBundle?.episodes ?? const <EpisodeRecord>[];

  int get _currentEpisodeIndex {
    final list = orderedEpisodes;
    for (var i = 0; i < list.length; i++) {
      if (list[i].id == _state.currentEpisode.id) {
        return i;
      }
    }
    return -1;
  }

  /// 是否存在上一话可切换剧集。
  bool get hasPreviousEpisode => _currentEpisodeIndex > 0;

  /// 是否存在下一话可切换剧集。
  bool get hasNextEpisode {
    final idx = _currentEpisodeIndex;
    return idx >= 0 && idx + 1 < orderedEpisodes.length;
  }

  /// 切换播放上一话剧集。
  Future<void> playPreviousEpisode() async {
    final idx = _currentEpisodeIndex;
    if (idx <= 0) return;
    await switchEpisode(orderedEpisodes[idx - 1]);
  }

  /// 切换播放下一话剧集。
  Future<void> playNextEpisode() async {
    final idx = _currentEpisodeIndex;
    if (idx < 0 || idx + 1 >= orderedEpisodes.length) return;
    await switchEpisode(orderedEpisodes[idx + 1]);
  }

  /// 切换至当前作品的指定剧集及可选指定物理版本。
  Future<void> switchEpisode(EpisodeRecord episode, {MediaVariantRecord? preferredVariant}) async {
    final bundle = _state.currentBundle;
    if (_disposed || _closing || bundle == null) return;
    if (_ExternalVideoRelay.isActive(env, episode)) {
      showTransientNotice(_externalPlaybackMessage);
      return;
    }

    await persistProgressNow(positionSeconds: _positionForPersistence());
    if (_disposed || _closing) return;

    final variants = bundle.variantsForEpisode(episode.id);
    if (variants.isEmpty) {
      showTransientNotice('该分集暂无关联视频文件', isError: true);
      return;
    }

    final record = _resumeRecord(bundle.work.id, episode.id, variants);
    final cached = bundle.playbackByEpisodeId[episode.id.value];
    final historyChanged = cached?.isCompleted != record?.isCompleted;
    final preferredId = preferredVariant?.id ?? record?.variantId;
    final variant = variants.firstWhere((v) => v.id == preferredId, orElse: () => variants.first);
    if (!_validTarget(bundle, episode, variant)) {
      showTransientNotice('播放目标已变更，请刷新后重试', isError: true);
      return;
    }
    final source = bundle.sourcesById[variant.sourceId];
    final completed = record?.isCompleted ?? false;
    final startSec = (record != null && !completed && record.positionSeconds >= 6)
        ? record.positionSeconds.toDouble()
        : 0.0;

    _cancelAutoNext();
    _hasCompletedCurrentEpisode = completed;
    if (completed) {
      _emittedCompletedEpisodes.add(episode.id.value);
    } else {
      _emittedCompletedEpisodes.remove(episode.id.value);
    }
    _resetWatchMedia();
    _skipPlan = null;
    _syncPositionObservation();
    _autoSkippedOpeningForEpisode = false;
    _autoSkippedEndingForEpisode = false;
    _lastSavedPosSeconds = startSec;

    positionNotifier.value = Duration(milliseconds: (startSec * 1000).round());
    durationNotifier.value = (record != null && record.durationSeconds > 0)
        ? Duration(seconds: record.durationSeconds)
        : Duration.zero;
    bufferedNotifier.value = Duration.zero;

    final prefs = env.preferencesStore.read();
    final safety = _evaluateVariantHwdecSafety(variant);

    _setState(
      _state.copyWith(
        currentBundle: historyChanged
            ? VideoBundleLoader.refreshHistory(bundle, env.databases.userState.playbackRecords)
            : bundle,
        currentEpisode: episode,
        isExternalRelayActive: false,
        currentVariant: variant,
        clearError: true,
        isBuffering: env.libMpvClientFactory != null,
        hasFirstFrame: env.libMpvClientFactory == null,
        durationSeconds: durationNotifier.value.inSeconds.toDouble(),
        chapters: const <PlaybackChapter>[],
        subtitles: const <SubtitleChoice>[],
        audioTracks: const <AudioTrackChoice>[],
        clearSkipWindow: true,
        clearActiveSubtitleSubsetState: true,
        subtitleDelaySeconds: 0.0,
        audioDelaySeconds: 0.0,
        subtitleOpenCcMode: SubtitleOpenCcMode.none,
        isApplyingCloudSubset: false,
        isCompletedCurrentEpisode: completed,
        hwdecForcedSoftwareReason: safety.allowHardwareDecode ? null : safety.reason,
        clearHwdecReason: safety.allowHardwareDecode,
      ),
    );

    if (env.libMpvClientFactory == null && Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }

    await _startOrReloadSession(
      bundle: bundle,
      episode: episode,
      variant: variant,
      source: source?.toReadView(),
      qualityConfig: prefs.qualityConfig,
      startSeconds: startSec,
      volume100: _state.volume,
    );
  }

  /// 原地切换同一分集下的不同压制组或清晰度物理版本，尽量接续当前进度。
  Future<void> switchVariant(MediaVariantRecord variant) async {
    final bundle = _state.currentBundle;
    if (_disposed || _closing || _state.isExternalRelayActive || bundle == null) return;
    if (variant.id == _state.currentVariant.id ||
        !bundle.variantsForEpisode(_state.currentEpisode.id).any((v) => v.id == variant.id)) {
      return;
    }

    if (!_validTarget(bundle, _state.currentEpisode, variant)) {
      showTransientNotice('视频版本已变更，请刷新后重试', isError: true);
      return;
    }

    _cancelAutoNext();
    final currentSec = _positionForPersistence();
    if (_state.hasFirstFrame) {
      unawaited(persistProgressNow(positionSeconds: currentSec));
    }
    positionNotifier.value = Duration(milliseconds: (currentSec * 1000).round());
    bufferedNotifier.value = Duration.zero;
    final source = bundle.sourcesById[variant.sourceId];
    final prefs = env.preferencesStore.read();
    final safety = _evaluateVariantHwdecSafety(variant);

    _resetWatchMedia();
    // 同一集的不同版本也可能有完全不同的章节时间轴。
    _skipPlan = null;
    _syncPositionObservation();
    _setState(
      _state.copyWith(
        currentVariant: variant,
        chapters: const <PlaybackChapter>[],
        subtitles: const <SubtitleChoice>[],
        clearActiveSubtitleSubsetState: true,
        subtitleOpenCcMode: SubtitleOpenCcMode.none,
        isApplyingCloudSubset: false,
        hwdecForcedSoftwareReason: safety.reason,
        clearHwdecReason: safety.allowHardwareDecode,
        clearSkipWindow: true,
        clearError: true,
        isBuffering: env.libMpvClientFactory != null,
        hasFirstFrame: env.libMpvClientFactory == null,
      ),
    );

    if (env.libMpvClientFactory == null && Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }

    await _startOrReloadSession(
      bundle: bundle,
      episode: _state.currentEpisode,
      variant: variant,
      source: source?.toReadView(),
      qualityConfig: prefs.qualityConfig,
      startSeconds: currentSec,
      volume100: _state.volume,
    );
  }

  /// 在播放器内直接切换至同系列另一季或剧场版作品。
  Future<void> switchSeriesWork(WorkId workId) async {
    if (_disposed || _closing || workId == _state.currentWork?.id) return;
    await persistProgressNow(positionSeconds: _positionForPersistence());
    if (_disposed || _closing) return;
    await initialize(VideoLaunchRequest(workId: workId));
  }

  /// 跳转至指定章节的起始时间点。
  Future<void> seekToChapter(PlaybackChapter chapter) async {
    await seekToSeconds(chapter.startSeconds);
  }

  /// 执行当前激活的跳过片头或片尾章节动作。
  Future<void> triggerActiveSkipWindow() async {
    final window = _state.activeSkipWindow;
    if (window == null || _state.isExternalRelayActive) return;
    switch (window.kind) {
      case SkipActionKind.skipOp:
        _autoSkippedOpeningForEpisode = true;
        if (await seekToSeconds(window.endSeconds)) showTransientNotice('已跳过片头');
      case SkipActionKind.skipEdToCPart:
        _autoSkippedEndingForEpisode = true;
        if (await seekToSeconds(window.endSeconds)) showTransientNotice('已跳过片尾曲，继续正片彩蛋');
      case SkipActionKind.skipEdToNextEpisode:
        _autoSkippedEndingForEpisode = true;
        if (hasNextEpisode) {
          showTransientNotice('已跳过片尾，切入下一集');
          await playNextEpisode();
        } else {
          await seekToSeconds(window.endSeconds);
        }
    }
  }

  void _recomputeChapterSkipPlan() {
    final chapters = _state.chapters;
    final dur = _state.durationSeconds;
    if (chapters.isEmpty || dur <= 0) {
      _skipPlan = null;
      _syncPositionObservation();
      if (_state.activeSkipWindow != null) {
        _setState(_state.copyWith(clearSkipWindow: true));
      }
      return;
    }
    final plan = ChapterSkipAnalyzer.analyze(
      rawChapters: chapters,
      totalDurationSeconds: dur,
      hasNextEpisode: hasNextEpisode,
    );
    // 仅含正片的章节无需位置回调。恢复观察时先接收最新时钟，再判断片头片尾。
    _skipPlan = plan.opening != null || plan.ending != null ? plan : null;
    _syncPositionObservation();
    _updateSkipWindowForPosition(positionNotifier.value.inMilliseconds / 1000.0);
  }

  void _updateSkipWindowForPosition(double posSeconds) {
    final window = _skipPlan?.activeWindowAt(posSeconds);
    if (window == _state.activeSkipWindow) {
      return;
    }
    _setState(_state.copyWith(activeSkipWindow: window, clearSkipWindow: window == null));
    if (window == null) return;

    final autoSkipEnabled = env.preferencesStore.read().autoSkipChapters;
    if (!autoSkipEnabled || !window.allowsAutoSkip || !_state.isPlaying) {
      return;
    }

    if (window.kind == SkipActionKind.skipOp && !_autoSkippedOpeningForEpisode) {
      _autoSkippedOpeningForEpisode = true;
      unawaited(triggerActiveSkipWindow());
    } else if ((window.kind == SkipActionKind.skipEdToCPart || window.kind == SkipActionKind.skipEdToNextEpisode) &&
        !_autoSkippedEndingForEpisode) {
      _autoSkippedEndingForEpisode = true;
      unawaited(triggerActiveSkipWindow());
    }
  }

  /// 切换播放与暂停状态，并在暂停时立即落盘当前进度及停表节流。
  Future<void> togglePlayPause() async {
    await setPlaying(!_state.isPlaying);
  }

  /// 显式设定播放进行状态。
  Future<void> setPlaying(bool playing) async {
    if (_disposed || _closing || _state.isExternalRelayActive) return;
    if (_state.errorMessage != null) {
      if (playing) await retryPlayback();
      return;
    }
    if (playing && !_resumeAfterRelay()) return;
    _session?.setPlaying(playing);
    _handlePlayingChanged(playing);
  }

  bool _resumeAfterRelay() {
    final position = _relayPosition;
    if (position == null) return true;
    if (_session?.seekAbsolute(position) == false) return false;
    _watchedTracker?.notifySeek();
    _pendingRelaySeek = position;
    _relayPosition = null;
    return true;
  }

  /// 跳转至指定绝对时间点（秒）。
  Future<bool> seekToSeconds(double targetSeconds) async {
    if (_disposed ||
        _closing ||
        _state.isExternalRelayActive ||
        !targetSeconds.isFinite ||
        _session?.canSeek == false) {
      return false;
    }
    final dur = _state.durationSeconds;
    final clamped = dur > 0 ? targetSeconds.clamp(0.0, dur).toDouble() : (targetSeconds < 0 ? 0.0 : targetSeconds);
    if (_session?.seekAbsolute(clamped) == false) return false;
    _cancelAutoNext();
    _relayPosition = null;
    _watchedTracker?.notifySeek();
    handlePositionUpdate(clamped);
    await persistProgressNow(positionSeconds: clamped);
    return true;
  }

  /// 按相对偏移秒数快进或快退。
  Future<void> seekRelativeSeconds(double deltaSeconds) async {
    if (_disposed || _closing || _state.isExternalRelayActive || !deltaSeconds.isFinite || _session?.canSeek == false) {
      return;
    }
    if (_relayPosition != null) {
      await seekToSeconds(_relayPosition! + deltaSeconds);
      return;
    }
    final currentSec = _positionForPersistence();
    if (_session?.seekRelative(deltaSeconds) == false) return;
    _cancelAutoNext();
    _watchedTracker?.notifySeek();
    final dur = _state.durationSeconds;
    final nextSec = dur > 0
        ? (currentSec + deltaSeconds).clamp(0.0, dur).toDouble()
        : ((currentSec + deltaSeconds) < 0 ? 0.0 : currentSec + deltaSeconds);
    handlePositionUpdate(nextSec);
    await persistProgressNow(positionSeconds: nextSec);
  }

  /// 步进至下一帧或上一帧（自动暂停以便逐帧查看）。
  void stepFrame({required bool forward}) {
    if (_disposed || _closing || _state.isExternalRelayActive) return;
    if (!_resumeAfterRelay()) return;
    if (forward) {
      _session?.stepFrameForward();
    } else {
      _session?.stepFrameBackward();
    }
    _handlePlayingChanged(false);
  }

  /// 调整长期默认播放倍速（非临时长按加速状态）。
  void setPlaybackSpeed(double speed) {
    final clamped = speed.clamp(0.25, 4.0).toDouble();
    if (clamped == _state.speed && !_state.isSpeedBoostActive) return;
    _speedBeforeBoost = clamped;
    _session?.setSpeed(clamped);
    _setState(_state.copyWith(speed: clamped, isSpeedBoostActive: false));
    env.preferencesStore.updateQualityConfig((q) => q.copyWith(defaultSpeed: clamped));
  }

  /// 进入或退出临时长按两倍速快放状态。
  void setTemporarySpeedBoost(bool active) {
    if (_disposed || _closing) return;
    if (active && !_state.isSpeedBoostActive) {
      _speedBeforeBoost = _state.speed;
      const boostSpeed = 2.0;
      _session?.setSpeed(boostSpeed);
      _setState(_state.copyWith(speed: boostSpeed, isSpeedBoostActive: true));
    } else if (!active && _state.isSpeedBoostActive) {
      _session?.setSpeed(_speedBeforeBoost);
      _setState(_state.copyWith(speed: _speedBeforeBoost, isSpeedBoostActive: false));
    }
  }

  /// 设置当前播放音量（0.0 到 100.0 之间）并自动写回持久化切片。
  void setVolume(double volume100) {
    final clamped = volume100.clamp(0.0, 100.0).toDouble();
    final muted = clamped <= 0.001 ? _state.isMuted : false;
    if (clamped == _state.volume && muted == _state.isMuted) return;
    _microFadeDriver.cancel();
    _session?.setVolume(clamped * _audioFocusGain);
    if (muted != _state.isMuted) {
      _session?.setMute(muted);
    }
    _setState(_state.copyWith(volume: clamped, isMuted: muted));
    env.preferencesStore.setVolumeAndMute(volume: clamped / 100.0, isMuted: muted);
  }

  /// 切换静音状态并保存至配置仓储。
  void toggleMute() {
    final nextMuted = !_state.isMuted;
    _microFadeDriver.cancel();
    if (!nextMuted) _session?.setVolume(_state.volume * _audioFocusGain);
    _session?.setMute(nextMuted);
    _setState(_state.copyWith(isMuted: nextMuted));
    env.preferencesStore.setVolumeAndMute(isMuted: nextMuted);
  }

  HwdecSafetyDecision _evaluateVariantHwdecSafety(MediaVariantRecord variant) {
    return HwdecSafetyPolicy.evaluateVariantMetadata(
      platform: _toHwdecPlatform(),
      videoCodec: variant.videoCodec,
      bitDepth: variant.bitDepth,
    );
  }

  HwdecPlatformKind _toHwdecPlatform() => switch (env.platform) {
    KonataPlatform.windows => HwdecPlatformKind.windows,
    KonataPlatform.androidPhone || KonataPlatform.androidTablet => HwdecPlatformKind.android,
  };
}
