part of 'video_playback_controller.dart';

extension _VideoPlaybackControllerWatch on VideoPlaybackController {
  void _resetWatchMedia() {
    _cancelCloudSubtitleRequest();
    _pendingLocalOpenCc = null;
    _subsetEndpoints.clear();
    _hiddenSampleSeconds = null;
    _detachRelay();
    _resetWatchTimeline();
    _watchMedia = null;
    _watchStartedPlaylistEntryId = null;
    _watchLoadedClient = null;
    _watchFirstFrame = false;
    _watchTimer?.cancel();
    _watchTimer = null;
  }

  void _resetWatchTimeline() {
    _watchCompletion = null;
    _watchedTracker = newVideoWatchedTracker();
    _watchDurationSeconds = null;
  }

  void _beginWatchMedia(EmbeddedMpvSession session, EpisodeRecord episode, MediaVariantRecord variant) {
    final nativeClient = session.activeClient;
    final previousEntry = nativeClient != null && identical(env.playbackEngine.activeNativeClient, nativeClient)
        ? env.playbackEngine.currentPlaylistEntryId
        : null;
    env.playbackEngine.beginPhysicalMedia(stage: PlaybackStageKind.video);
    _watchMedia = (
      session: session,
      generation: session.loadGeneration + 1,
      physicalEpoch: env.playbackEngine.physicalMediaEpoch,
      previousPlaylistEntryId: previousEntry,
      workId: episode.workId.value,
      episodeId: episode.id.value,
      variantId: variant.id.value,
    );
  }

  bool _matchesWatchMedia(_WatchMedia media) =>
      !_disposed &&
      !_closing &&
      identical(_session, media.session) &&
      media.session.loadGeneration == media.generation &&
      env.playbackEngine.physicalMediaEpoch == media.physicalEpoch &&
      _state.currentWork?.id.value == media.workId &&
      _state.currentEpisode.id.value == media.episodeId &&
      _state.currentVariant.id.value == media.variantId;

  bool _hasStartedWatchMedia(_WatchMedia media) =>
      _matchesWatchMedia(media) &&
      _watchStartedPlaylistEntryId != null &&
      env.playbackEngine.currentPlaylistEntryId == _watchStartedPlaylistEntryId;

  _WatchCompletion? _verifiedWatchCompletion() {
    final completion = _watchCompletion;
    if (completion == null) return null;
    if (!_hasCompletedCurrentEpisode ||
        !_hasStartedWatchMedia(completion.media) ||
        _watchStartedPlaylistEntryId != completion.playlistEntryId ||
        !identical(_watchLoadedClient, completion.client) ||
        !identical(completion.media.session.activeClient, completion.client) ||
        !identical(env.playbackEngine.activeNativeClient, completion.client)) {
      _watchCompletion = null;
      return null;
    }
    return completion;
  }

  void _syncWatchTimer() {
    final media = _watchMedia;
    if (!env.enablePeriodicTimers ||
        media == null ||
        !_hasStartedWatchMedia(media) ||
        !_watchFirstFrame ||
        _watchLoadedClient == null ||
        !_state.isPlaying ||
        _state.isBuffering ||
        _hasCompletedCurrentEpisode) {
      _watchTimer?.cancel();
      _watchTimer = null;
      _watchedTracker?.notifySeek();
      return;
    }

    // 只保留一个低频原生观看采样，不要求 HUD 订阅位置，也不刷新界面或加快断点落盘。
    _watchTimer ??= Timer.periodic(const Duration(seconds: 1), (_) => _sampleNativeWatch());
  }

  void _sampleNativeWatch() {
    final media = _watchMedia;
    final client = _watchLoadedClient;
    final playlistEntryId = _watchStartedPlaylistEntryId;
    if (media == null ||
        client == null ||
        playlistEntryId == null ||
        !_hasStartedWatchMedia(media) ||
        !identical(media.session.activeClient, client) ||
        !identical(env.playbackEngine.activeNativeClient, client) ||
        !_watchFirstFrame ||
        !_state.isPlaying ||
        _state.isBuffering ||
        _hasCompletedCurrentEpisode) {
      _watchTimer?.cancel();
      _watchTimer = null;
      _watchedTracker?.notifySeek();
      return;
    }

    // 暂停、跳转及未稳定结尾都没有可计入的自然播放区间。
    if (client.getPropertyFlag('pause') != false || client.getPropertyFlag('core-idle') == true) {
      _watchedTracker?.notifySeek();
      return;
    }
    final position = media.session.readPositionForPersistence();
    final duration = client.getPropertyDouble('duration');
    if (duration == null || !duration.isFinite || duration <= 0) {
      if (_watchDurationSeconds != null) {
        _resetWatchTimeline();
      } else {
        _watchedTracker?.notifySeek();
      }
      return;
    }
    final previousDuration = _watchDurationSeconds;
    if (previousDuration != null && (duration - previousDuration).abs() > 0.2) {
      _resetWatchTimeline();
    }
    _watchDurationSeconds ??= duration;
    if (position == null ||
        position > duration ||
        !_hasStartedWatchMedia(media) ||
        _watchStartedPlaylistEntryId != playlistEntryId ||
        !identical(media.session.activeClient, client) ||
        !identical(env.playbackEngine.activeNativeClient, client)) {
      _watchedTracker?.notifySeek();
      return;
    }

    if (!media.session.isPositionObservationEnabled) {
      _hiddenSampleSeconds = position;
    }
    _watchedTracker?.sample(positionSeconds: position, durationSeconds: duration, speed: _state.speed, isPlaying: true);
    if (_watchedTracker?.isCompleted(duration) ?? false) {
      _recordWatchedCompletion(position, (
        media: media,
        client: client,
        playlistEntryId: playlistEntryId,
        durationSeconds: duration,
      ));
    }
  }
}
