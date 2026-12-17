part of 'video_playback_controller.dart';

const _externalPlaybackMessage = '外部播放器正在接力本集，请在外部播放器退出后重试';

/// 仅共享历史记录的构造和写入，外部播放器没有内置观看时钟，不能由断点推断完播。
PlaybackRecordEntity _saveVideoProgress({
  required VideoPlaybackBinding binding,
  required UserStateDatabase database,
  required int mainEpisodeCount,
  required String sourceDeviceId,
  required int now,
  required int posInt,
  required int durInt,
  bool? completed,
}) {
  final work = binding.work;
  final episode = binding.episode;
  final variant = binding.variant;
  final dao = database.playbackRecords;
  final existing = dao.findLatestByEpisode(episode.id, workId: work.id);
  final entity = PlaybackRecordEntity(
    id:
        existing?.id ??
        dao.availableRecordId('${work.id.value}::${episode.id.value}', workId: work.id, episodeId: episode.id),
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
      mainEpisodeCount: mainEpisodeCount,
    ),
    sourceKind: binding.source.kind,
    playedAtMs: now,
    positionSeconds: posInt < 0 ? 0 : posInt,
    durationSeconds: durInt < 0 ? 0 : durInt,
    isCompleted: completed ?? existing?.isCompleted ?? false,
    updatedAtMs: now,
    sourceDeviceId: sourceDeviceId,
  );

  database.playbackRecords.upsert(entity);
  return entity;
}

/// 接力以逻辑分集为单位。切集或关闭舞台只解除界面绑定，真实播放器仍可保存该集断点。
final class _ExternalVideoRelay {
  _ExternalVideoRelay(VideoPlaybackController owner, this.binding, this.mainEpisodeCount)
    : _owner = owner,
      database = owner.env.databases.userState,
      sourceDeviceId = owner.env.sourceDeviceId,
      nowMs = owner.env.nowMs,
      log = owner.env.diagnosticLog {
    (_active[database] ??= {}).add(_key);
  }

  static final _active = Expando<Set<(WorkId, EpisodeId)>>();
  static bool isActive(VideoPlaybackEnvironment env, EpisodeRecord episode) =>
      _active[env.databases.userState]?.contains((episode.workId, episode.id)) ?? false;

  final VideoPlaybackBinding binding;
  final UserStateDatabase database;
  final int mainEpisodeCount;
  final String sourceDeviceId;
  final int Function()? nowMs;
  final DiagnosticLogPort? log;
  VideoPlaybackController? _owner;
  bool _ended = false;
  (WorkId, EpisodeId) get _key => (binding.work.id, binding.episode.id);
  late final progress = VideoRelayProgress(_receive);

  void detach() => _owner = null;

  Future<void> followExit(Future<void> tracking) async {
    try {
      await tracking;
    } catch (error, stack) {
      log?.logError(
        subsystem: DiagnosticSubsystem.playback,
        code: 'video_relay_tracking_failed',
        message: '外部播放器进度跟踪异常结束',
        error: error,
        stackTrace: stack,
      );
    } finally {
      finish();
    }
  }

  Future<void> _receive(int position, int duration, {required bool isFinal}) async {
    if (_ended) return;
    try {
      if (database.engine.isClosed || !binding.isCurrent) return;
      final seconds = position.clamp(0, duration);
      _saveVideoProgress(
        binding: binding,
        database: database,
        mainEpisodeCount: mainEpisodeCount,
        sourceDeviceId: sourceDeviceId,
        now: nowMs?.call() ?? DateTime.now().millisecondsSinceEpoch,
        posInt: seconds,
        durInt: duration,
      );
      _owner?._receiveRelayPosition(seconds, duration);
    } catch (error, stack) {
      log?.logError(
        subsystem: DiagnosticSubsystem.playback,
        code: 'video_relay_progress_failed',
        message: '保存外部播放器接力进度失败',
        error: error,
        stackTrace: stack,
      );
    } finally {
      if (isFinal) finish();
    }
  }

  void finish() {
    if (_ended) return;
    _ended = true;
    _active[database]?.remove(_key);
    final owner = _owner;
    detach();
    if (owner == null || !identical(owner._relay, this)) return;
    owner._relay = null;
    owner._setState(owner._state.copyWith(isExternalRelayActive: false));
  }
}

extension VideoPlaybackControllerRelay on VideoPlaybackController {
  void _receiveRelayPosition(int position, int duration) {
    _hiddenSampleSeconds = null;
    _pendingRelaySeek = null;
    _relayPosition = position.toDouble();
    _lastSavedPosSeconds = position.toDouble();
    positionNotifier.value = Duration(seconds: position);
    durationNotifier.value = Duration(seconds: duration);
    if (_state.durationSeconds != duration) {
      _setState(_state.copyWith(durationSeconds: duration.toDouble()));
    }
  }

  /// 外部播放器独占本集播放与进度。启动失败才恢复原播放状态，正常返回等待用户续播。
  Future<LaunchPlaybackResult> launchExternalVideoPlayer({String? targetId, String? preferredKindKey}) async {
    final gateway = env.desktopRelayGateway;
    final work = _state.currentWork;
    final bundle = _state.currentBundle;
    if (_disposed ||
        _closing ||
        _windowCloseRequest != null ||
        gateway == null ||
        work == null ||
        bundle == null ||
        !_state.hasPlayableMedia) {
      return const LaunchPlaybackResult(launched: false, message: '当前无法启动外部播放器');
    }
    final variant = _state.currentVariant;
    final episode = _state.currentEpisode;
    if (_ExternalVideoRelay.isActive(env, episode)) {
      return const LaunchPlaybackResult(launched: false, message: _externalPlaybackMessage);
    }
    if (!_state.hasFirstFrame || _state.errorMessage != null || !_validTarget(bundle, episode, variant)) {
      const message = '当前视频尚未就绪或已变更，请刷新后重试';
      showTransientNotice(message, isError: true);
      return const LaunchPlaybackResult(launched: false, message: message);
    }

    final wasPlaying = _state.isPlaying;
    final start = _positionForPersistence();
    final relay = _ExternalVideoRelay(this, _videoBinding!, bundle.mainEpisodes.length);
    _relay = relay;
    LaunchPlaybackResult result;
    try {
      _cancelAutoNext();
      _session?.setPlaying(false);
      unawaited(persistProgressNow(positionSeconds: start));
      positionNotifier.value = Duration(milliseconds: (start * 1000).round());
      _setState(_state.copyWith(isExternalRelayActive: true, isPlaying: false, clearSkipWindow: true));
      _syncTimersForActivity();
      result = await gateway.launchVideo(
        work: work,
        episode: episode.toSummaryView(),
        variant: variant,
        source: relay.binding.source.toReadView(),
        targetId: targetId,
        preferredKindKey: preferredKindKey,
        startSeconds: start.round(),
        mainEpisodeCount: relay.mainEpisodeCount,
        onProgressUpdate: relay.progress.receive,
      );
    } catch (error, stack) {
      _logWindowFailure('video_relay_launch_failed', '无法启动外部播放器', error, stack);
      result = const LaunchPlaybackResult(launched: false, message: '无法启动外部播放器，请检查外部调用设置');
    }
    final attached = identical(_relay, relay);
    if (attached && result.launched) _relayPosition ??= start;
    await relay.progress.confirm(result.launched);
    if (!result.launched) {
      final restore = identical(_relay, relay) && wasPlaying;
      relay.finish();
      if (restore) await setPlaying(true);
    } else {
      // 播放器可能在首次采样前退出，或末次采样与上次相同而省略最终回调。
      final tracking = result.videoTrackingDone;
      if (tracking != null) unawaited(relay.followExit(tracking));
    }
    if (attached &&
        !_disposed &&
        !_closing &&
        identical(_state.currentVariant, variant) &&
        (_relay == null || identical(_relay, relay))) {
      showTransientNotice(result.message, isError: !result.launched);
    }
    return result;
  }
}
