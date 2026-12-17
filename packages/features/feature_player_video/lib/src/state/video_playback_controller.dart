import 'dart:async';
import 'dart:io';
import 'dart:ui' show Offset;

import 'package:engine_playback/engine_playback.dart';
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
part 'video_playback_controller_relay.dart';
part 'video_playback_controller_subtitles.dart';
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
      final request = _pendingCloudSubtitle;
      if (request != null && !_cloudSubtitleAuthorized(request.endpoint)) {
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
    } else if (previous?.autoEnterPip != nextPrefs.autoEnterPip) {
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

  void _detachRelay() {
    _relay?.detach();
    _relay = null;
    _relayPosition = null;
    _pendingRelaySeek = null;
  }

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

  void _bindSessionCallbacks(EmbeddedMpvSession session) {
    unawaited(_textureIdSub?.cancel());
    unawaited(_underlayActiveSub?.cancel());
    unawaited(_renderBackendSub?.cancel());
    unawaited(_adapterNameSub?.cancel());

    _textureIdSub = session.textureIdChanges.listen((tid) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(textureId: tid, clearTextureId: tid == null));
      }
    });
    _underlayActiveSub = session.underlayActiveChanges.listen((active) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(windowsUnderlayActive: active));
      }
    });
    _renderBackendSub = session.renderBackendChanges.listen((backend) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(renderBackend: backend));
      }
    });
    _adapterNameSub = session.adapterNameChanges.listen((adapter) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(adapterName: adapter));
      }
    });

    session.onNativeClientBound = (client) {
      env.playbackEngine.bindActiveNativeClient(client, stage: PlaybackStageKind.video);
      env.audiophileCoordinator.attachSession(
        owner: this,
        clientProvider: () => client,
        prefsProvider: () => env.preferencesStore.read().audiophilePreferences,
        onTransientMuteAndPause: _handleAudioDeviceEmergencyPause,
      );
    };
    session.onBindMainStreamLease = (token) => env.playbackEngine.bindMainStreamLease(token);
    session.onSoftwareReload = () {
      final media = _watchMedia;
      if (media == null || !_matchesWatchMedia(media)) return;
      _watchStartedPlaylistEntryId = null;
      _watchLoadedClient = null;
      _watchFirstFrame = false;
      _syncWatchTimer();
      _setState(_state.copyWith(isBuffering: true, hasFirstFrame: false));
    };
    session.onPlaylistEntryStarted = (entryId) {
      if (_state.isExternalRelayActive) return;
      env.playbackEngine.bindPlaylistEntryId(entryId);
      final media = _watchMedia;
      if (media == null || !identical(media.session, session) || !_matchesWatchMedia(media)) {
        return;
      }
      final startedEntry = _watchStartedPlaylistEntryId;
      if (startedEntry != null && startedEntry != entryId) {
        // 单次装载不接受第二个不明条目接管已经开始的计时。
        _resetWatchMedia();
      } else if (entryId > 0 && entryId != media.previousPlaylistEntryId) {
        _watchStartedPlaylistEntryId = entryId;
      }
    };
    session.onValidatePhysicalEvent = ({playlistEntryId}) => env.playbackEngine.matchesPhysicalEvent(
      physicalMediaEpoch: env.playbackEngine.physicalMediaEpoch,
      playlistEntryId: playlistEntryId,
    );
    session.onFileLoaded = () {
      env.playbackEngine.recordFileLoaded();
      final media = _watchMedia;
      if (media != null && identical(media.session, session) && _hasStartedWatchMedia(media)) {
        // 无条目标识的旧载入回调不得替代本次明确的开始事件。
        _watchLoadedClient = session.activeClient;
        // 原地换片时暂停属性可能没有变化，原生端不会重复推送相同值。
        final paused = _watchLoadedClient?.getPropertyFlag('pause');
        if (paused != null && _state.isPlaying == paused) {
          _handlePlayingChanged(!paused);
        }
      }
    };
    session.onApplyAudiophileSafetyChain = (client) {
      env.audiophileCoordinator.applyToClient(client, prefs: env.preferencesStore.read().audiophilePreferences);
    };
    session.onTriggerMicroFadeIn = (client, {required targetVolume, required isMuted}) {
      _microFadeDriver.start(
        client: client,
        plan: env.audiophileCoordinator.activePlan,
        targetVolume: targetVolume,
        isMuted: isMuted,
        isAlive: () => !_disposed && !_closing,
      );
    };
    session.onPositionChanged = handlePositionUpdate;
    session.onSeekPositionRecovered = (position) {
      if (_disposed || _closing || _externalClock || !identical(session, _session)) return;
      // 交回内置时定位命令虽已入队，仍可能异步失败。原生旧位置不能取代外部断点。
      final target = _pendingRelaySeek;
      if (target != null && (target - position).abs() > 1) {
        _pendingRelaySeek = null;
        _relayPosition = target;
        session.setPlaying(false);
        _setState(_state.copyWith(isPlaying: false));
        _syncTimersForActivity();
        return;
      }
      handlePositionUpdate(position);
      unawaited(persistProgressNow(positionSeconds: position));
    };
    session.onDurationChanged = handleDurationUpdate;
    session.onPlayingChanged = _handlePlayingChanged;
    session.onBufferingChanged = (buffering) {
      if (!_disposed && !_closing && _state.isBuffering != buffering) {
        _setState(_state.copyWith(isBuffering: buffering));
        _syncWatchTimer();
      }
    };
    session.onSpeedChanged = (spd) {
      if (!_disposed && !_closing && (_state.speed - spd).abs() > 0.005) {
        _setState(_state.copyWith(speed: spd));
      }
    };
    session.onFirstFrameRendered = () {
      env.playbackEngine.recordEffectiveProgress(firstFrameRendered: true);
      if (!_disposed && !_closing && !_state.hasFirstFrame) {
        _setState(_state.copyWith(hasFirstFrame: true, isBuffering: false));
      }
      final media = _watchMedia;
      if (media != null &&
          identical(media.session, session) &&
          _hasStartedWatchMedia(media) &&
          _watchLoadedClient != null &&
          identical(_watchLoadedClient, session.activeClient)) {
        _watchFirstFrame = true;
        _syncWatchTimer();
      }
      refreshProbeOnce();
    };
    session.onHwdecChanged = _onHwdecChanged;
    session.onMediaMetadataUpdated = _onMediaMetadataUpdated;
    session.onEndOfFile = _onEndOfFile;
    session.onNotice = showTransientNotice;
    session.onFatalError = _failPlayback;
    session.mountedSubtitleSourcePathsReader = _readMountedSubtitleSourcePaths;
    session.mountedCloudSubsetTrackIdsReader = _readMountedCloudSubsetTrackIds;
    session.onMountExternalTextSubtitles = _mountDiscoveredExternalTextSubtitles;
    session.rememberedSubtitlePaths = () => _subsetTracks()?.manuallyAdded ?? const <String>[];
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
    _session?.setPositionObservationEnabled(
      _state.isPlaying && (_hudVisible || _state.layoutMiniMode != VideoMiniMode.stage || _skipPlan != null),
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

  void _handleAudioDeviceEmergencyPause(String reason) {
    if (_disposed || _closing) return;
    _handlePlayingChanged(false);
    showTransientNotice('检测到音频输出外设断开（$reason），已自动静音并暂停', isError: true);
  }

  void _onHwdecChanged(String hwdecCurrent) {
    if (_disposed || _closing) return;
    refreshProbeOnce();
    final safety = HwdecSafetyPolicy.evaluate(
      platform: _toHwdecPlatform(),
      videoCodec: _state.probeStats.videoCodec,
      videoProfile: _state.probeStats.videoProfile,
      pixelFormat: _state.probeStats.videoPixelFormat,
      hwPixelFormat: _state.probeStats.videoHwPixelFormat,
    );
    if (!safety.allowHardwareDecode && hwdecCurrent.trim().isNotEmpty && hwdecCurrent.trim() != 'no') {
      _setState(_state.copyWith(hwdecForcedSoftwareReason: safety.reason ?? '已自动切换多线程软解保障画面稳定'));
    }
  }

  void _onMediaMetadataUpdated({
    required List<SubtitleChoice> subtitles,
    required List<AudioTrackChoice> audioTracks,
    required List<PlaybackChapter> chapters,
    required List<MpvAudioDevice> audioDevices,
  }) {
    if (_disposed || _closing) return;
    final prior = _state.chapters;
    var chaptersChanged = prior.length != chapters.length;
    for (var i = 0; !chaptersChanged && i < chapters.length; i++) {
      final a = prior[i];
      final b = chapters[i];
      chaptersChanged =
          a.index != b.index || a.startSeconds != b.startSeconds || a.endSeconds != b.endSeconds || a.title != b.title;
    }
    // 发布轨道快照时同步恢复对应模式，避免重进或切轨时先显示上一个轨道的模式。
    final selection = subtitles.where((s) => s.selected).firstOrNull;
    final path = selection?.externalPath;
    final previous = _state.subtitles.where((s) => s.selected).firstOrNull;
    final mode = selection?.isCloudSubset == true && path != null
        ? _subsetTracks()?.modeFor(path) ?? SubtitleOpenCcMode.none
        : selection?.mpvTrackId == previous?.mpvTrackId
        ? _state.subtitleOpenCcMode
        : SubtitleOpenCcMode.none;
    _setState(
      _state.copyWith(
        subtitles: subtitles,
        subtitleOpenCcMode: mode,
        audioTracks: audioTracks,
        chapters: chapters,
        availableAudioDevices: audioDevices,
      ),
    );
    if (!chaptersChanged) return;
    _recomputeChapterSkipPlan();
    thumbnailService.updateChapters(
      chapters,
      durationSeconds: _state.durationSeconds > 0 ? _state.durationSeconds : null,
    );
  }

  void _onEndOfFile(int reason, int errorCode) {
    if (_disposed || _closing || _externalClock) return;
    if (reason == MpvEndFileReason.error) {
      env.playbackEngine.recordPhysicalMediaFailure();
      _failPlayback('媒体播放异常中断（错误码 $errorCode）');
      return;
    }
    if (reason == MpvEndFileReason.eof && _state.durationSeconds > 0) {
      _watchFirstFrame = false;
      _syncWatchTimer();
      handlePositionUpdate(_state.durationSeconds);
      unawaited(persistProgressNow(positionSeconds: _state.durationSeconds));
      final autoNext = env.preferencesStore.read().autoPlayNextEpisode;
      if (autoNext && hasNextEpisode) {
        showTransientNotice('本集播放结束，即将自动播放下一集');
        _autoNextNoticeSeq = _noticeSeq;
        _autoNextTimer?.cancel();
        _autoNextTimer = Timer(PlaybackQualityConfig.autoNextEpisodeToastDuration, () {
          _autoNextTimer = null;
          _autoNextNoticeSeq = null;
          unawaited(playNextEpisode());
        });
      }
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
