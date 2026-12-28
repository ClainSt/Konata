import 'dart:async';
import 'dart:io';
import 'dart:ui' show Offset;

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_sources/engine_sources.dart' show SourcePathRules;
import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import '../data/mpv_thumbnail_service.dart';
import '../data/pip_recovery_store.dart';
import '../data/video_playback_preferences.dart';
import '../data/video_session_models.dart';
import 'video_playback_state.dart';
import 'video_watch_clock.dart';

part 'video_playback_controller_episodes.dart';
part 'video_playback_controller_loading.dart';
part 'video_playback_controller_relay.dart';
part 'video_playback_controller_session_events.dart';
part 'video_playback_controller_subtitles.dart';
part 'video_playback_controller_watch.dart';
part 'video_playback_controller_window.dart';

typedef _WatchMedia = ({
  EmbeddedMpvSession session,
  int generation,
  int physicalEpoch,
  int? previousPlaylistEntryId,
  String workId,
  String episodeId,
  String variantId,
});

typedef _WatchCompletion = ({_WatchMedia media, LibMpvClient client, int playlistEntryId, double durationSeconds});

/// 内置全屏视频播放核心状态控制器（零状态管理框架耦合，直连叶子进度监听器）。
///
/// 核心并发与性能守则：
/// - 进度秒数、总时长、缓冲时长与小窗坐标均由叶子 `ValueNotifier` 承载，杜绝高频重绘整棵页面树；
/// - 暂停、隐藏界面控制条或隐藏探针浮层时立即停止周期定时器；
/// - 四维代数边界由 `UnifiedPlaybackEngine` 统一托管，防止跨集残留事件与陈旧流回写；
/// - 仅当观看进度跨过完播阈值或人工点击标记看完时向 `DomainEventBus` 发布 `EpisodeCompletionChangedEvent`。
class VideoPlaybackController extends ChangeNotifier {
  /// 创建内置视频播放控制器。
  VideoPlaybackController({required this.env})
    : thumbnailService =
          env.thumbnailService ??
          MpvThumbnailService(
            streamBridge: env.streamBridge,
            gatewayFactory: env.gatewayFactory,
            logStore: env.diagnosticLog,
            clientFactory: () {
              final client = env.libMpvClientFactory?.call() ?? env.playbackEngine.createAuxiliaryNativeClient();
              // 辅助解码器不得取得主播放实例的所有权，也不能释放主实例。
              if (identical(client, env.playbackEngine.activeNativeClient)) {
                throw StateError('缩略图客户端工厂返回主播放实例');
              }
              return client;
            },
          ),
      _microFadeDriver = env.microFadeDriver ?? AudiophileMicroFadeDriver(),
      _state = VideoPlaybackState.idle(const WorkId.trusted('idle')) {
    _bindEnvironmentListeners();
  }

  /// 控制器显式注入的外部能力环境。
  final VideoPlaybackEnvironment env;

  /// 按需惰性后台缩略图解码服务。
  final MpvThumbnailService thumbnailService;

  final AudiophileMicroFadeDriver _microFadeDriver;

  /// 高频视频当前播放时间叶子监听器（不触发控制器全树刷新）。
  final ValueNotifier<Duration> positionNotifier = ValueNotifier<Duration>(Duration.zero);

  /// 高频视频总时长叶子监听器。
  final ValueNotifier<Duration> durationNotifier = ValueNotifier<Duration>(Duration.zero);

  /// 高频解复用预缓存可用前瞻时长叶子监听器。
  final ValueNotifier<Duration> bufferedNotifier = ValueNotifier<Duration>(Duration.zero);

  /// 悬浮小窗相对安全边界的拖拽坐标叶子监听器。
  final ValueNotifier<Offset> miniPlayerOffsetNotifier = ValueNotifier<Offset>(Offset.zero);

  /// 同一播放会话内保持悬浮小窗的用户调整宽度，避免回弹全屏后丢失。
  final ValueNotifier<double?> miniPlayerWidthNotifier = ValueNotifier<double?>(null);

  VideoPlaybackState _state;

  /// 当前视频播放器结构化状态不可变快照。
  VideoPlaybackState get state => _state;

  EmbeddedMpvSession? _session;
  int _ownedNativeInstanceId = 0;
  SubtitleMemoryEngine? _subtitleMemoryEngine;
  SubtitleFontPoolManager? _ownedFontPoolManager;
  WatchedTracker? _watchedTracker;
  _WatchMedia? _watchMedia;
  _WatchCompletion? _watchCompletion;
  int? _watchStartedPlaylistEntryId;
  LibMpvClient? _watchLoadedClient;
  bool _watchFirstFrame = false;
  double? _watchDurationSeconds;
  Timer? _watchTimer;

  Timer? _persistTimer;
  Timer? _probeTimer;
  Timer? _autoNextTimer;
  int? _autoNextNoticeSeq;
  Timer? _noticeTimer;

  StreamSubscription<int?>? _textureIdSub;
  StreamSubscription<bool>? _underlayActiveSub;
  StreamSubscription<String>? _renderBackendSub;
  StreamSubscription<String>? _adapterNameSub;
  StreamSubscription<VideoPlaybackPreferences>? _prefsSub;
  VideoPlaybackPreferences? _lastPlaybackPrefs;

  bool _disposed = false;
  bool _closing = false;
  Completer<void>? _windowTransition;
  Completer<void>? _windowCloseRequest;
  bool _windowLandscape = false;
  Future<void>? _windowSetup;
  double _audioFocusGain = 1.0;

  /// 系统焦点暂时闪避不写入偏好，也不会解除用户静音。
  void setAudioFocusDucked(bool ducked) {
    if (_disposed || _closing) return;
    final gain = ducked ? 0.3 : 1.0;
    if (_audioFocusGain == gain) return;
    _audioFocusGain = gain;
    _microFadeDriver.cancel();
    _session?.setVolume(_state.volume * gain);
  }

  Object? _hardwareViewportOwner;
  bool _hudVisible = true;
  bool _systemPipActive = false;

  /// 原生系统画中画使用系统控制层，不再绘制完整应用播控。
  bool get systemPipActive => _systemPipActive;

  /// 仅有效的展开视频舞台自动进入系统画中画，避免把媒体库整个缩入系统小窗。
  bool canAutoEnterSystemPip({required bool stageExpanded}) =>
      env.preferencesStore.read().autoEnterPip &&
      (stageExpanded || systemPipActive) &&
      _windowCloseRequest == null &&
      state.isPlaying &&
      state.hasFirstFrame &&
      !state.audioOnlyMode &&
      !state.isInitializing &&
      !state.isClosing &&
      state.errorMessage == null;

  /// 由宿主原生画中画回调更新，保留原解码会话。
  void setSystemPipActive(bool active) {
    if (_disposed || _closing || _systemPipActive == active) return;
    _systemPipActive = active;
    if (active) {
      unawaited(persistPipRecoverySnapshot());
      setHudVisible(false);
      updateHudSubtitleLift(hudVisible: false, bottomCapsuleOccupiedHeight: 0, viewportHeight: 0);
    } else {
      unawaited(env.pipRecoveryStore.clear());
    }
    notifyListeners();
  }

  /// 用户关闭系统画中画时暂停原会话，不销毁播放器或留下冷恢复快照。
  Future<void> dismissSystemPip() async {
    handlePositionUpdate(_positionForPersistence());
    setSystemPipActive(false);
    await setPlaying(false);
    await env.pipRecoveryStore.clear();
  }

  double _currentSubtitleHudLiftPercent = 0.0;
  bool _hasCompletedCurrentEpisode = false;
  double _lastSavedPosSeconds = -1;
  double _speedBeforeBoost = 1.0;
  int _noticeSeq = 0;
  int _initEpoch = 0;
  VideoLaunchRequest? _retryRequest;
  (int, VariantId)? _copyRetryTarget;
  VideoPlaybackBinding? _videoBinding;
  _ExternalVideoRelay? _relay;
  double? _relayPosition;
  double? _pendingRelaySeek;
  bool get _externalClock => _state.isExternalRelayActive || _relayPosition != null;
  double? _hiddenSampleSeconds;
  ChapterSkipPlan? _skipPlan;
  bool _autoSkippedOpeningForEpisode = false;
  bool _autoSkippedEndingForEpisode = false;
  final _subsetEndpoints = <String, Uri>{};
  _CloudSubtitleRequest? _pendingCloudSubtitle;
  int? _pendingAutoTrackId;
  Future<SubtitleMemoryApplyResult>? _pendingLocalOpenCc;
  final Set<String> _emittedCompletedEpisodes = <String>{};

  /// 当前由底部播控胶囊可见性触发的字幕上抬百分比（0.0 表示恢复原始基准位置）。
  double get currentSubtitleHudLiftPercent => _currentSubtitleHudLiftPercent;

  void _bindEnvironmentListeners() {
    env.shaderDiscoveryService.addListener(_onShadersChanged);
    _lastPlaybackPrefs = env.preferencesStore.read();
    _prefsSub = env.preferencesStore.watch().listen(_onPreferencesChanged);
  }

  void _onShadersChanged() {
    if (_disposed || _closing) return;
    final files = env.shaderDiscoveryService.state.files;
    if (listEquals(_state.availableShaders, files)) return;
    _setState(_state.copyWith(availableShaders: files));
  }

  void _onPreferencesChanged(VideoPlaybackPreferences nextPrefs) {
    if (_disposed || _closing) return;
    final previous = _lastPlaybackPrefs;
    _lastPlaybackPrefs = nextPrefs;
    if (previous?.showOpeningSkip != nextPrefs.showOpeningSkip ||
        previous?.showEndingSkip != nextPrefs.showEndingSkip ||
        previous?.autoSkipChapters != nextPrefs.autoSkipChapters) {
      _syncPositionObservation();
    }
    if (!nextPrefs.autoPlayNextEpisode) _cancelAutoNext();
    final cloud = env.cloudSubsetCoordinator;
    if (previous != null && cloud != null) {
      if ((previous.enableCloudSubset && !nextPrefs.enableCloudSubset) ||
          previous.fontInAssEndpoint != nextPrefs.fontInAssEndpoint) {
        cloud.cancelAllCloudSubsetTasks();
      }
      for (final removed in previous.authorizedCloudSubsetOrigins.toSet().difference(
        nextPrefs.authorizedCloudSubsetOrigins.toSet(),
      )) {
        final uri = Uri.tryParse(removed);
        if (uri != null && uri.host.isNotEmpty && (uri.scheme == 'http' || uri.scheme == 'https')) {
          cloud.revokeOriginAndCancel(uri);
        }
      }
      if (!nextPrefs.autoCloudSubset || previous.fontInAssEndpoint != nextPrefs.fontInAssEndpoint) {
        _pendingAutoTrackId = null;
      } else if (!previous.autoCloudSubset) {
        _queueAutoSubset(_state.subtitles.where((s) => s.selected).firstOrNull?.mpvTrackId);
      }
      final request = _pendingCloudSubtitle;
      if (request != null && request.automatic && !nextPrefs.autoCloudSubset) {
        _cancelCloudSubtitleRequest();
      } else if (request != null && !_cloudSubtitleAuthorized(request.endpoint)) {
        _cancelCloudSubtitleRequest();
        showTransientNotice('服务或授权已变更，已保留当前字幕', isError: true);
      }
    }
    _session?.applyLiveQualityConfig(
      nextPrefs.qualityConfig,
      audioRouteChanged:
          previous?.bitstreamPassthrough != nextPrefs.bitstreamPassthrough ||
          previous?.androidBitPerfectUsb != nextPrefs.androidBitPerfectUsb,
    );
    final normVol = (nextPrefs.volume.clamp(0.0, 1.0)) * 100.0;
    if ((normVol - _state.volume).abs() > 0.5 || nextPrefs.isMuted != _state.isMuted) {
      _microFadeDriver.cancel();
      _session?.setVolume(normVol * _audioFocusGain);
      _session?.setMute(nextPrefs.isMuted);
      _setState(_state.copyWith(volume: normVol, isMuted: nextPrefs.isMuted));
    } else if (previous?.autoEnterPip != nextPrefs.autoEnterPip ||
        previous?.showOpeningSkip != nextPrefs.showOpeningSkip ||
        previous?.showEndingSkip != nextPrefs.showEndingSkip) {
      notifyListeners();
    }
  }

  // 缓存只在同一批媒体对象中有效。切集或替换版本后重新核对当前库，防止删除后仍写回历史。
  bool _validTarget(VideoWorkBundle bundle, EpisodeRecord episode, MediaVariantRecord variant) {
    final source = bundle.sourcesById[variant.sourceId];
    if (source == null || env.databases.userState.engine.isClosed) return false;
    final previous = _videoBinding;
    if (previous != null &&
        identical(previous.work, bundle.work) &&
        identical(previous.episode, episode) &&
        identical(previous.variant, variant) &&
        identical(previous.source, source)) {
      return previous.isCurrent;
    }
    final binding = VideoPlaybackBinding(
      library: env.databases.library,
      work: bundle.work,
      episode: episode,
      variant: variant,
      source: source,
    );
    if (!binding.isCurrent) return false;
    _videoBinding = binding;
    return true;
  }

  PlaybackRecordEntity? _resumeRecord(WorkId work, EpisodeId episode, List<MediaVariantRecord> variants) {
    final records = env.databases.userState.playbackRecords;
    final latest = records.findLatestByEpisode(episode);
    if (latest == null || latest.workId == work) return latest;
    return records.findLatestByEpisode(episode, workId: work) ??
        (variants.any((v) => v.id == latest.variantId && v.workId == work && !v.isDeleted) ? latest : null);
  }

  /// 重试最后一次失败的目标，避免在切集或换季后跳回最初打开的文件。
  Future<void> retryPlayback() async {
    final request = _retryRequest;
    if (request == null || _state.errorMessage == null) return;
    await initialize(request);
  }

  /// 初始化并装载指定作品或剧集的视频会话。
  Future<void> initialize(VideoLaunchRequest request) async {
    if (_disposed || _closing || _windowCloseRequest != null) return;
    final epoch = ++_initEpoch;
    if (_session == null || _session!.isDisposed) _retryRequest = request;
    try {
      await _initialize(request, epoch);
    } catch (error, stack) {
      _logWindowFailure('video_initialize_failed', '初始化播放会话失败', error, stack);
      if (!_disposed && !_closing && epoch == _initEpoch) {
        _setState(_state.copyWith(isInitializing: false, isBuffering: false, errorMessage: '无法初始化播放会话，请重试'));
      }
    }
  }

  void _detachRelay() {
    _relay?.detach();
    _relay = null;
    _relayPosition = null;
    _pendingRelaySeek = null;
  }

  /// 处理高频播放位置推进事件（仅更新叶子监听器，避免刷新整棵视图树）。
  void handlePositionUpdate(double posSeconds) {
    if (_disposed || _closing || _externalClock || !posSeconds.isFinite || posSeconds < 0) {
      return;
    }
    // 跳转可能正好落在隐藏前的旧界面时间，即便通知器值相同也以本次选择为准。
    if (_pendingRelaySeek != null) _pendingRelaySeek = null;
    if (_hiddenSampleSeconds != null) _hiddenSampleSeconds = null;
    final nextDuration = Duration(milliseconds: (posSeconds * 1000).round());
    if (positionNotifier.value != nextDuration) {
      positionNotifier.value = nextDuration;
    }

    if (_skipPlan != null) _updateSkipWindowForPosition(posSeconds);
  }

  /// 更新当前视频总时长并广播至叶子总时长监听器与章节缩略图预热队列。
  void handleDurationUpdate(double durSeconds) {
    if (_disposed || _closing || _externalClock || !durSeconds.isFinite || durSeconds < 0) {
      return;
    }
    final next = Duration(milliseconds: (durSeconds * 1000).round());
    if (durationNotifier.value != next) {
      durationNotifier.value = next;
    }
    if ((_state.durationSeconds - durSeconds).abs() > 0.2) {
      _setState(_state.copyWith(durationSeconds: durSeconds));
      _recomputeChapterSkipPlan();
      thumbnailService.updateChapters(_state.chapters, durationSeconds: durSeconds);
    }
  }

  /// 更新当前缓冲前瞻时长叶子监听器，不触发控制层全量重建。
  void handleBufferedUpdate(double bufferedSeconds) {
    if (_disposed || _closing || !bufferedSeconds.isFinite || bufferedSeconds < 0) {
      return;
    }
    final next = Duration(milliseconds: (bufferedSeconds * 1000).round());
    if (bufferedNotifier.value != next) {
      bufferedNotifier.value = next;
    }
  }

  void _handlePlayingChanged(bool playing) {
    if (_disposed || _closing) return;
    if (_externalClock) {
      if (playing) _session?.setPlaying(false);
      return;
    }
    final pausedPosition = playing ? null : _positionForPersistence();
    if (pausedPosition != null && _state.isPlaying && _session?.isPositionObservationEnabled == false) {
      // 暂停会同步唤醒控制栏，先对齐时钟，不触发播放中的自动跳过。
      positionNotifier.value = Duration(milliseconds: (pausedPosition * 1000).round());
    }
    if (_state.isPlaying != playing) {
      _setState(_state.copyWith(isPlaying: playing));
    }
    _syncTimersForActivity();
    if (!playing) {
      unawaited(persistProgressNow(positionSeconds: pausedPosition));
      if (systemPipActive) unawaited(persistPipRecoverySnapshot());
    }
  }

  /// 横滑起点在控制栏隐藏时按需读原生时钟，跳转在途则保留已提交的目标。
  double readSeekOriginSeconds() => _session?.isPositionObservationEnabled == false
      ? _positionForPersistence()
      : positionNotifier.value.inMilliseconds / 1000.0;

  void _syncPositionObservation() {
    if (_disposed || _closing || !env.enablePeriodicTimers) return;
    final prefs = _lastPlaybackPrefs ?? env.preferencesStore.read();
    final plan = _skipPlan;
    final observeSkip =
        plan != null &&
        (prefs.autoSkipChapters ||
            (prefs.showOpeningSkip && plan.opening != null) ||
            (prefs.showEndingSkip && plan.ending != null));
    _session?.setPositionObservationEnabled(
      _state.isPlaying && (_hudVisible || _state.layoutMiniMode != VideoMiniMode.stage || observeSkip),
    );
  }

  void _syncTimersForActivity() {
    if (!env.enablePeriodicTimers || _disposed || _closing) {
      _cancelPeriodicTimers();
      return;
    }
    _syncWatchTimer();
    _syncPositionObservation();
    final activePlaying = _state.isPlaying;
    if (!activePlaying) {
      _persistTimer?.cancel();
      _persistTimer = null;
      _probeTimer?.cancel();
      _probeTimer = null;
      return;
    }

    _persistTimer ??= Timer.periodic(const Duration(seconds: 10), (_) {
      unawaited(persistProgressNow(positionSeconds: _positionForPersistence()));
      if (systemPipActive) unawaited(persistPipRecoverySnapshot());
    });

    if (_state.probeOverlayVisible) {
      _probeTimer ??= Timer.periodic(const Duration(milliseconds: 500), (_) => refreshProbeOnce());
    } else {
      _probeTimer?.cancel();
      _probeTimer = null;
    }
  }

  /// 通知控制器界面控制层可见性变化，在隐藏状态按需收敛后台探针与定时轮询。
  void setHudVisible(bool visible) {
    if (_hudVisible == visible) return;
    _hudVisible = visible;
    if (!_disposed && !_closing) {
      _syncTimersForActivity();
      if (visible) refreshProbeOnce();
    }
  }

  /// 立即执行单次音画实时探针采样（不会残留常驻后台定时器）。
  void refreshProbeOnce() {
    final session = _session;
    if (_disposed || _closing || session == null) return;
    // 统计面板随半秒探针取样，不单独维持逐帧位置观察。
    if (_state.probeOverlayVisible && _state.isPlaying && !session.isPositionObservationEnabled && !systemPipActive) {
      positionNotifier.value = Duration(milliseconds: (_positionForPersistence() * 1000).round());
    }
    final stats = _state.probeOverlayVisible
        ? session.collectProbeStats()
        : session.collectLightProbeStats(previous: _state.probeStats);
    final cacheSec = stats.demuxerCacheSeconds;
    if (cacheSec != null && cacheSec >= 0) {
      handleBufferedUpdate((positionNotifier.value.inMilliseconds / 1000.0) + cacheSec);
    }
    final previous = _state.probeStats;
    if (_state.probeOverlayVisible ||
        stats.videoWidth != previous.videoWidth ||
        stats.videoHeight != previous.videoHeight ||
        stats.videoCodec != previous.videoCodec ||
        stats.videoPixelFormat != previous.videoPixelFormat ||
        stats.videoHwPixelFormat != previous.videoHwPixelFormat ||
        stats.videoProfile != previous.videoProfile ||
        stats.hwdecCurrent != previous.hwdecCurrent) {
      _setState(_state.copyWith(probeStats: stats));
    }
  }

  /// 在屏幕中央触发全站统一居中悬浮胶囊瞬态轻提示。
  void showTransientNotice(String message, {bool isError = false, Duration duration = const Duration(seconds: 3)}) {
    final trimmed = message.trim();
    if (_disposed || trimmed.isEmpty) return;
    _noticeTimer?.cancel();
    final seq = ++_noticeSeq;
    _setState(_state.copyWith(transientNotice: (seq: seq, message: trimmed, isError: isError, duration: duration)));
    _noticeTimer = Timer(duration, () {
      if (!_disposed && _state.transientNotice?.seq == seq) {
        _setState(_state.copyWith(clearTransientNotice: true));
      }
    });
  }

  void _cancelPeriodicTimers() {
    _watchTimer?.cancel();
    _watchTimer = null;
    _watchedTracker?.notifySeek();
    _persistTimer?.cancel();
    _persistTimer = null;
    _probeTimer?.cancel();
    _probeTimer = null;
  }

  void _cancelAutoNext() {
    if (_autoNextTimer == null) return;
    _autoNextTimer!.cancel();
    _autoNextTimer = null;
    final seq = _autoNextNoticeSeq;
    _autoNextNoticeSeq = null;
    if (seq != null && _state.transientNotice?.seq == seq) {
      _noticeTimer?.cancel();
      _setState(_state.copyWith(clearTransientNotice: true));
    }
  }

  void _cancelAllTimers() {
    _cancelPeriodicTimers();
    _autoNextTimer?.cancel();
    _autoNextTimer = null;
    _autoNextNoticeSeq = null;
    _noticeTimer?.cancel();
    _noticeTimer = null;
  }

  void _setState(VideoPlaybackState next) {
    if (_disposed) return;
    final layoutChanged = next.layoutMiniMode != _state.layoutMiniMode;
    final keepScreenOn = _needsMobileScreenOn(next);
    if (keepScreenOn != _needsMobileScreenOn(_state)) {
      unawaited(env.hostWindow.setKeepScreenOn(keepScreenOn));
    }
    _state = next;
    if (layoutChanged) _syncPositionObservation();
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _closing = true;
    _detachRelay();
    _cancelCloudSubtitleRequest();
    _subtitleMemoryEngine?.dispose();
    if (_needsMobileScreenOn(_state)) {
      unawaited(env.hostWindow.setKeepScreenOn(false));
    }
    _cancelAllTimers();
    env.shaderDiscoveryService.removeListener(_onShadersChanged);
    unawaited(_prefsSub?.cancel());
    unawaited(_textureIdSub?.cancel());
    unawaited(_underlayActiveSub?.cancel());
    unawaited(_renderBackendSub?.cancel());
    unawaited(_adapterNameSub?.cancel());
    env.audiophileCoordinator.detachSession(this);
    _session?.silenceAndDetachForClose();
    unawaited(_session?.dispose());
    _session = null;
    if (env.thumbnailService == null) {
      thumbnailService.dispose();
    }
    positionNotifier.dispose();
    durationNotifier.dispose();
    bufferedNotifier.dispose();
    miniPlayerOffsetNotifier.dispose();
    miniPlayerWidthNotifier.dispose();
    super.dispose();
  }
}
