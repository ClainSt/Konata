import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import '../data/data.dart';

part 'audio_playback_controller_binding.dart';
part 'audio_playback_controller_events.dart';
part 'audio_playback_controller_queue.dart';
part 'audio_playback_controller_safety.dart';
part 'audio_playback_controller_telemetry.dart';
part 'audio_playback_controller_transport.dart';

// 规格回报只需更新播控和菜单，避免重新挂载封面、歌词和扩展内容。
enum _StageRefresh { none, specification, full }

/// 音频播放核心状态控制器（零状态框架耦合）。
///
/// 统一托管 `UnifiedPlaybackEngine` 四维代数隔离、`-12 dBFS` 发烧安全链路协调、
/// 普通音轨与 `.cue` 动态分轨播放调度、叶子 `ValueNotifier` 高频时钟，以及
/// 严格低频按需同步的 `LyricDisplayPort` 歌词端口协同。
class AudioPlaybackController extends ChangeNotifier {
  final Object _cueHeaderOwner = Object();

  /// 构造音频播放控制器。
  AudioPlaybackController({
    required this._preferences,
    required this._assets,
    required this._engine,
    required this._safetyCoordinator,
    required this._gatewayFactory,
    required this._streamBridge,
    this._windowPort = const NoopPlaybackHostWindowPort(),
    this._lyricPort,
    KonataDatabaseBundle? database,
    PlaybackRecordDao? playbackRecordDao,
    this._photosStorage,
    this._artworkCacheStore,
    this._storageRoot,
    this._desktopRelayGateway,
    this._desktopMpvDelegate,
    this._androidMediaSessionPort,
    this._logPort,
    this._mpvClientFactoryOverride,
    this._isWindowsOverride,
  }) : _library = database?.library,
       _playbackRecordDao =
           playbackRecordDao ?? database?.userState.playbackRecords {
    final prefs = _preferences.read();
    final initialPlan = _safetyCoordinator.compilePlan(
      _effectiveAudiophilePrefs(prefs),
      upstreamDspFilters: _buildUpstreamDspFilters(prefs),
    );
    _snapshotNotifier.value = AudioPlaybackSnapshot(
      volume: prefs.defaultVolume,
      isMuted: prefs.isMuted,
      loopMode: prefs.loopMode,
      audiophileSafetyState: _safetyCoordinator.deviceSafetyState,
      audiophilePlan: initialPlan,
    );
    _volumeNotifier = ValueNotifier((
      volume: prefs.defaultVolume,
      isMuted: prefs.isMuted,
    ));
    _safetyCoordinator.attachSession(
      owner: this,
      clientProvider: () => _client,
      prefsProvider: () => _effectiveAudiophilePrefs(_preferences.read()),
      upstreamDspFiltersProvider: () =>
          _buildUpstreamDspFilters(_preferences.read()),
      onTransientMuteAndPause: _handleSafetyCoordinatorTransientMute,
      sampleRateProvider: () {
        final sr = _snapshotNotifier.value.sampleRateHz;
        return sr > 0 ? sr : null;
      },
      onPlanApplied: (plan) {
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(
            audiophileSafetyState: _safetyCoordinator.deviceSafetyState,
            audiophilePlan: plan,
          ),
        );
      },
    );
    _bindAndroidMediaSessionCallbacks();
    if (_lyricPort != null) {
      _positionNotifier.addListener(_syncLyricsClock);
      _playingNotifier.addListener(_syncLyricsClock);
      _syncLyricsClock();
    }
  }

  void _syncLyricsClock() {
    if (_disposed) return;
    _lyricPort?.updatePlaybackPosition(
      _positionNotifier.value,
      isPlaying: _playingNotifier.value,
    );
  }

  final AudioPlaybackPreferences _preferences;
  final AudioPlaybackAssets _assets;
  final UnifiedPlaybackEngine _engine;
  final AudiophileSafetyCoordinator _safetyCoordinator;
  final MediaSourceGatewayFactoryPort _gatewayFactory;
  final LocalStreamBridgePort _streamBridge;
  final PlaybackHostWindowPort _windowPort;
  final LyricDisplayPort? _lyricPort;
  final LibraryDatabase? _library;
  _AudioPlaybackBinding? _binding;

  _AudioPlaybackBinding? _bindingFor(
    WorkRecord work,
    List<MediaVariantRecord> variants,
  ) {
    final library = _library;
    return library == null
        ? null
        : _AudioPlaybackBinding(library, work.id, variants);
  }

  final PlaybackRecordDao? _playbackRecordDao;
  final PhotosStorage? _photosStorage;
  final ArtworkCacheStore? _artworkCacheStore;
  final StorageRootPort? _storageRoot;
  final DesktopRelayGateway? _desktopRelayGateway;
  final MpvPlatformProfileDelegate? _desktopMpvDelegate;
  final AndroidMediaSessionPort? _androidMediaSessionPort;
  final DiagnosticLogPort? _logPort;
  final LibMpvClient Function()? _mpvClientFactoryOverride;
  final bool? _isWindowsOverride;

  final AudiophileMicroFadeDriver _microFadeDriver =
      AudiophileMicroFadeDriver();

  final ValueNotifier<Duration> _positionNotifier = ValueNotifier(
    Duration.zero,
  );
  final ValueNotifier<Duration> _durationNotifier = ValueNotifier(
    Duration.zero,
  );
  final ValueNotifier<bool> _playingNotifier = ValueNotifier(false);
  final ValueNotifier<bool> _activeNotifier = ValueNotifier(false);
  final ValueNotifier<AudioPlaybackSnapshot> _snapshotNotifier = ValueNotifier(
    const AudioPlaybackSnapshot(),
  );
  final _stageRevision = ValueNotifier(0);
  final _stageContentRevision = ValueNotifier(0);
  final _miniBarRevision = ValueNotifier(0);
  final _desktopMiniLayoutNotifier = ValueNotifier(false);
  late final ValueNotifier<({double volume, bool isMuted})> _volumeNotifier;

  WorkRecord? _activeWork;
  LibMpvClient? _client;
  StreamSubscription<MpvClientEvent>? _clientEventSub;
  int _clientNativeInstanceId = 0;

  bool _disposed = false;
  double _audioFocusGain = 1.0;

  double get _effectiveVolume =>
      _snapshotNotifier.value.volume * _audioFocusGain;

  /// 系统焦点暂时闪避只影响原生增益，不改变用户音量、静音和便携配置。
  void setAudioFocusDucked(bool ducked) {
    if (_disposed) return;
    final gain = ducked ? 0.3 : 1.0;
    if (_audioFocusGain == gain) return;
    _audioFocusGain = gain;
    final client = _client;
    if (client != null && !client.isDisposed && client.isInitialized) {
      _microFadeDriver.cancel();
      if (!_snapshotNotifier.value.isMuted) {
        client.setPropertyDouble('volume', _effectiveVolume);
      }
    }
  }

  Completer<void>? _desktopWindowTransition;
  Completer<void>? _closeOperation;
  bool _desktopRelayInProgress = false;
  bool _externalRelayActive = false;
  int _desktopRelayEpoch = 0;
  bool _timePosObserved = false;
  bool _progressObservationHidden = false;
  int? _timePosObserveId;
  int _nextObserveId = 10;
  int _mediaOpenSeq = 0;
  int _collectionEpoch = 0;

  double _rawDurationSeconds = 0.0;
  double _lastConfirmedAudioPosSeconds = 0.0;
  DateTime? _lastHistoryPersistAt;
  (String, int, int, bool)? _lastSavedHistory;
  DateTime? _lastMediaSessionSyncAt;

  Timer? _cueBoundaryTimer;
  int _prefetchGeneration = 0;
  String? _mainStreamToken;
  String? _prefetchedItemId;
  String? _prefetchedStreamToken;
  int? _expectedAppendPlaylistEntryId;
  int? _removedAppendPlaylistEntryId;
  StreamSubscription<Set<String>>? _prefetchChanges;
  int? _pendingReplacementEntryId;
  bool _awaitingReplacementStart = false;
  AudioQueueItem? _loadedPhysicalItem;
  // 远端地址尚未就绪时只记录播控意图，不能唤醒仍驻留在内核里的旧曲。
  bool? _playOnLoad;
  bool get _hasCurrentAudioFile =>
      _loadedPhysicalItem != null && !_awaitingReplacementStart;
  Object? _lastSyncedLyricSignature;

  /// 叶子当前逻辑曲目播放位置监听源（高频更新仅局部重绘，不触发整页重建）。
  ValueListenable<Duration> get positionListenable => _positionNotifier;

  /// 叶子当前逻辑曲目总时长监听源。
  ValueListenable<Duration> get durationListenable => _durationNotifier;

  /// 叶子当前播放/暂停布尔态监听源。
  ValueListenable<bool> get playingListenable => _playingNotifier;

  /// 叶子音频会话是否激活的布尔监听源。
  ValueListenable<bool> get activeListenable => _activeNotifier;

  /// 完整会话快照，包括动态码率与音量变化。
  ValueListenable<AudioPlaybackSnapshot> get snapshotListenable =>
      _snapshotNotifier;

  /// 舞台与迷你栏只在可见内容变化时刷新。播放开关与音量直连叶子，缓冲、解码统计和顺序游标保留在完整快照中。
  Listenable get stageListenable => _stageRevision;

  /// 封面、歌词和队列等主体内容无需跟随单独的音频规格回报重建。
  Listenable get stageContentListenable => _stageContentRevision;

  /// 迷你栏不显示播放规格，只有曲目、封面和窗口布局变化需要刷新外框。
  Listenable get miniBarListenable => _miniBarRevision;

  /// 音量控件独立更新，保留静音时的音量值。
  ValueListenable<({double volume, bool isMuted})> get volumeListenable =>
      _volumeNotifier;

  /// 宿主只关心桌面小窗的实际布局，包含窗口切换中的临时状态。
  ValueListenable<bool> get desktopMiniLayoutListenable =>
      _desktopMiniLayoutNotifier;

  /// 当前快照只读视图。
  AudioPlaybackSnapshot get snapshot => _snapshotNotifier.value;

  /// 仅补齐标签时曲目次序、分轨分组和行号不变，两次快照可共用展示行。
  static bool sharesQueueLayout(
    List<AudioQueueItem> before,
    List<AudioQueueItem> after,
  ) =>
      identical(before, after) ||
      (before is _PublishedAudioQueue &&
          after is _PublishedAudioQueue &&
          identical(before.layout, after.layout));

  /// 当前位置秒数（便于精确运算与测试断言）。
  double get currentTrackPositionSeconds =>
      _positionNotifier.value.inMilliseconds / 1000.0;

  /// 当前总时长秒数。
  double get currentTrackDurationSeconds =>
      _durationNotifier.value.inMilliseconds / 1000.0;

  /// 控制高频进度观察是否因舞台与悬浮小窗均不可见而静默暂停。
  void setProgressObservationHidden(bool hidden) {
    if (_progressObservationHidden == hidden) return;
    _progressObservationHidden = hidden;
    _reconcileClockObservation();
  }

  /// 启动整张专辑/CD 变体集合的沉浸式播放会话。
  Future<void> playCdCollection({
    required WorkRecord work,
    required List<MediaVariantRecord> variants,
    required List<MediaSourceView> sources,
    MediaVariantRecord? initialVariant,
    int? initialCueTrackIndex,
    String? activeAlbumKey,
    double? startPositionSeconds,
  }) async {
    if (_disposed) return;
    if (_closeOperation != null) throw StateError('播放会话正在关闭');
    if (_desktopRelayInProgress) return;
    final collectionSeq = ++_mediaOpenSeq;
    _desktopRelayEpoch++;
    if (_externalRelayActive) {
      await _desktopRelayGateway?.stopActiveExternalAudioSession(
        beefwebPort: _preferences.read().foobarBeefwebPort,
      );
      _externalRelayActive = false;
    }
    if (_disposed || collectionSeq != _mediaOpenSeq) return;
    _clearPrefetchTracking(releaseBridge: true);

    final binding = _bindingFor(work, variants);
    final builtQueue = await _prepareCdQueue(
      binding: binding,
      work: work,
      variants: variants,
      sources: sources,
      initialVariant: initialVariant,
      initialCueTrackIndex: initialCueTrackIndex,
      activeAlbumKey: activeAlbumKey,
      isCurrent: () => !_disposed && collectionSeq == _mediaOpenSeq,
    );
    if (_disposed || collectionSeq != _mediaOpenSeq) return;

    // 发布新队列前仍能确定旧时钟的归属。空专辑不能藏起仍在播放的会话。
    if (_hasCurrentAudioFile) {
      unawaited(_persistPlaybackHistory(force: false));
    }
    if (builtQueue.isEmpty) {
      if (_loadedPhysicalItem != null && _activeNotifier.value) {
        _updateSnapshot(snapshot.copyWith(errorMessage: '未找到可播放的音轨，保留当前曲目'));
        return;
      }
      _updateSnapshot(
        _snapshotNotifier.value.copyWith(
          status: AudioPlaybackStatus.error,
          isActive: false,
          queue: const [],
          currentIndex: -1,
          errorMessage: '未找到可播放的 CD 音轨资源',
        ),
      );
      _activeNotifier.value = false;
      _playingNotifier.value = false;
      _clearLyrics();
      return;
    }

    final found = initialVariant == null
        ? 0
        : AudioPlaybackQueueBuilder.findTargetQueueIndex(
            queue: builtQueue,
            initialVariant: initialVariant,
            initialCueTrackIndex: initialCueTrackIndex,
          );
    final targetIndex = found < 0 ? 0 : found;
    final targetItem = builtQueue[targetIndex];
    if (binding != null && !binding.accepts(targetItem)) {
      _updateSnapshot(snapshot.copyWith(errorMessage: '音频文件或媒体源已更改，请重新选择'));
      return;
    }
    _collectionEpoch++;
    _activeWork = work;
    _binding = binding;
    final matchesResumeTarget =
        found >= 0 &&
        (initialVariant == null ||
            targetItem.entryVariantId == initialVariant.id ||
            AudioPlaybackQueueBuilder.isCueManifestPath(
              initialVariant.relativePath,
            )) &&
        (initialCueTrackIndex == null ||
            targetItem.cueTrackIndex == initialCueTrackIndex);

    final prefs = _preferences.read();
    final playOrder = AudioPlaybackQueueBuilder.buildPlayOrder(
      length: builtQueue.length,
      currentIndex: targetIndex,
      shuffle: prefs.loopMode == AudioLoopMode.shuffle,
    );
    final playOrderPos = AudioPlaybackQueueBuilder.playOrderPosition(
      playOrder,
      targetIndex,
    );

    final expandedCues = <String>{
      for (final item in builtQueue)
        if (item.isCueTrack && item.cueSheetPath != null)
          AudioPlaybackQueueBuilder.normalizeQueuePath(
            item.cueSheetPath!,
          ).toLowerCase(),
    };

    _activeNotifier.value = true;
    _updateSnapshot(
      _snapshotNotifier.value.copyWith(
        status: AudioPlaybackStatus.loading,
        isActive: true,
        isBuffering: true,
        queue: builtQueue,
        currentIndex: targetIndex,
        playOrder: playOrder,
        playOrderPos: playOrderPos,
        loopMode: prefs.loopMode,
        volume: prefs.defaultVolume,
        isMuted: prefs.isMuted,
        expandedCuePaths: expandedCues,
        clearErrorMessage: true,
      ),
    );

    await playQueueIndex(
      targetIndex,
      // 物理文件或轨号失效时，不将旧断点应用到回退曲目。
      initialTrackSeconds: matchesResumeTarget ? startPositionSeconds : null,
      manualSelection: true,
    );
  }

  /// 内置与直接外部播放共用队列构建，准备期间不启动解码器。
  Future<List<AudioQueueItem>> _prepareCdQueue({
    required WorkRecord work,
    required List<MediaVariantRecord> variants,
    required List<MediaSourceView> sources,
    required _AudioPlaybackBinding? binding,
    required bool Function() isCurrent,
    MediaVariantRecord? initialVariant,
    int? initialCueTrackIndex,
    String? activeAlbumKey,
    bool expandSelectedCue = false,
  }) async {
    final sourceById = <String, MediaSourceView>{
      for (final s in sources) s.id.value: s,
    };

    final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
      work: work,
      variants: variants,
      sourceById: sourceById,
      activeAlbumKey: activeAlbumKey,
    );
    if (initialVariant == null ||
        (initialCueTrackIndex == null &&
            !expandSelectedCue &&
            !AudioPlaybackQueueBuilder.isCueManifestPath(
              initialVariant.relativePath,
            ))) {
      return queue;
    }

    // 先在有效版本里定位清单，再按该清单自己的路径和长度读取。
    final index = AudioPlaybackQueueBuilder.findTargetQueueIndex(
      queue: queue,
      initialVariant: initialVariant,
    );
    if (index < 0) return queue;
    final target = queue[index];
    if (binding != null && !binding.accepts(target)) return queue;
    final path = target.cueSheetPath;
    if (path == null) return queue;
    final cuePath = AudioPlaybackQueueBuilder.normalizeQueuePath(path);
    final cue = variants
        .where(
          (v) =>
              v.sourceId == target.sourceId &&
              !v.isDeleted &&
              v.assetKind == AssetKind.cdAlbum &&
              AudioPlaybackQueueBuilder.normalizeQueuePath(v.relativePath) ==
                  cuePath,
        )
        .firstOrNull;
    if (cue == null) return queue;
    CueSheet? sheet;
    try {
      sheet = await _assets.loadCueSheet(
        source: target.source,
        cueRelativePath: path,
        gatewayFactory: _gatewayFactory,
        knownFileSize: cue.fileSize,
      );
    } catch (error, stackTrace) {
      _recordError(
        code: 'AUDIO_CUE_INITIAL_LOAD_FAIL',
        message: '初始 .cue 分轨清单解析失败',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (!isCurrent()) return const [];
    if (sheet == null) return queue;
    if (AudioPlaybackQueueBuilder.isCueManifestPath(target.relativePath)) {
      return AudioPlaybackQueueBuilder.expandCueTracksInQueue(
        queue: queue,
        targetIndex: index,
        work: work,
        resolvedAudioHost: target,
        sheet: sheet,
        cueRelativePath: path,
      ).queue;
    }
    return AudioPlaybackQueueBuilder.expandInitialCue(
      work: work,
      queue: queue,
      initialVariant: initialVariant,
      sheet: sheet,
    );
  }

  /// 直接按指定曲目建立外部接力请求，不创建临时内置音频会话。
  Future<LaunchPlaybackResult?> relayCdCollectionToDesktop({
    required WorkRecord work,
    required List<MediaVariantRecord> variants,
    required List<MediaSourceView> sources,
    MediaVariantRecord? initialVariant,
    int? initialCueTrackIndex,
    double? startPositionSeconds,
    bool allowWithoutBeefweb = false,
  }) async {
    if (_disposed || _desktopRelayInProgress || _desktopRelayGateway == null) {
      return const LaunchPlaybackResult(
        launched: false,
        message: '外部播放器不可用或正在移交',
      );
    }
    final seq = _mediaOpenSeq;
    final effectiveVariant =
        initialVariant ??
        variants
            .where((v) => v.assetKind == AssetKind.cdAlbum && !v.isDeleted)
            .firstOrNull;
    final binding = _bindingFor(work, variants);
    final queue = await _prepareCdQueue(
      binding: binding,
      work: work,
      variants: variants.where((v) => !v.isDeleted).toList(),
      sources: sources,
      initialVariant: effectiveVariant,
      initialCueTrackIndex: initialCueTrackIndex,
      expandSelectedCue: true,
      isCurrent: () => !_disposed && seq == _mediaOpenSeq,
    );
    if (_disposed ||
        seq != _mediaOpenSeq ||
        queue.isEmpty ||
        effectiveVariant == null) {
      return const LaunchPlaybackResult(launched: false, message: '没有可用的目标音轨');
    }
    final index = AudioPlaybackQueueBuilder.findTargetQueueIndex(
      queue: queue,
      initialVariant: effectiveVariant,
      initialCueTrackIndex: initialCueTrackIndex,
    );
    if (index < 0 ||
        (queue[index].entryVariantId != effectiveVariant.id &&
            !AudioPlaybackQueueBuilder.isCueManifestPath(
              effectiveVariant.relativePath,
            )) ||
        (initialCueTrackIndex != null &&
            queue[index].cueTrackIndex != initialCueTrackIndex) ||
        queue[index].isUnexpandedCueManifest) {
      return const LaunchPlaybackResult(
        launched: false,
        message: '指定音轨或 CUE 分轨未完整关联，请重新选择',
      );
    }
    final start = startPositionSeconds ?? 0;
    return _relayActiveToDesktopImpl(
      allowWithoutBeefweb: allowWithoutBeefweb,
      launchWork: work,
      launchBinding: binding,
      launchQueue: queue,
      launchIndex: index,
      launchStartSeconds: start.isFinite && start >= 0 ? start : 0,
    );
  }

  /// 切换到指定队列下标播放，按需自动展开 `.cue` 清单或同流分轨无感快进。
  Future<void> playQueueIndex(
    int index, {
    double? initialTrackSeconds,
    bool manualSelection = true,
  }) async {
    if (_desktopRelayInProgress) return;
    await _playQueueIndexInternal(
      index,
      initialTrackSeconds: initialTrackSeconds,
      manualSelection: manualSelection,
    );
  }

  /// 离开应用时保存当前逻辑曲目的有效进度，不改变后台播放与音频焦点。
  Future<void> persistBeforeSuspend() async {
    if (_disposed ||
        _closeOperation != null ||
        !_activeNotifier.value ||
        !_playingNotifier.value ||
        !_hasCurrentAudioFile) {
      return;
    }
    await _persistPlaybackHistory(force: false);
  }

  /// 显式切换播放或暂停态，暂停时自动取消 150 ms 微淡入并挂起时钟监听。
  Future<void> setPlaying(bool playing) async {
    if (_disposed || !_activeNotifier.value) return;
    final client = _client;
    if (client == null || client.isDisposed || !client.isInitialized) return;

    if (_playOnLoad != null) {
      _playOnLoad = playing;
      _playingNotifier.value = playing;
      _updateSnapshot(
        snapshot.copyWith(
          status: playing
              ? AudioPlaybackStatus.loading
              : AudioPlaybackStatus.paused,
          isBuffering: playing,
        ),
      );
      _reconcileClockObservation();
      _syncAndroidMediaSession(forcePosition: true);
      return;
    }
    if (playing && _loadedPhysicalItem == null) {
      // 顺序播放到队尾后内核已卸载文件，单独解除暂停无法重新起播。
      await playQueueIndex(snapshot.currentIndex);
      return;
    }

    if (playing) {
      final prefs = _preferences.read();
      final plan = _safetyCoordinator.compilePlan(
        _effectiveAudiophilePrefs(prefs),
        upstreamDspFilters: _buildUpstreamDspFilters(prefs),
      );
      _updateSnapshot(
        _snapshotNotifier.value.copyWith(
          status: AudioPlaybackStatus.playing,
          audiophilePlan: plan,
          audiophileSafetyState: _safetyCoordinator.deviceSafetyState,
          clearErrorMessage: true,
        ),
      );
      client.setPropertyFlag('pause', false);
      _playingNotifier.value = true;
      _applyVolumeWithSafetyFade(
        client: client,
        plan: plan,
        useMicroFade: true,
      );
    } else {
      _microFadeDriver.cancel();
      client.setPropertyFlag('pause', true);
      _playingNotifier.value = false;
      _updateSnapshot(
        _snapshotNotifier.value.copyWith(
          status: AudioPlaybackStatus.paused,
          isBuffering: false,
        ),
        refresh: _StageRefresh.none,
      );
      unawaited(_persistPlaybackHistory(force: true));
    }
    _reconcileClockObservation();
    _syncAndroidMediaSession(forcePosition: true);
  }

  /// 切换播放与暂停。
  Future<void> togglePlayPause() => setPlaying(!_playingNotifier.value);

  /// 播放逻辑顺序中的下一首。
  Future<void> next({bool manual = true}) async {
    final snap = _snapshotNotifier.value;
    if (snap.queue.isEmpty) return;

    final nextPos = _resolveNextPlayOrderPos(manual: manual);
    if (nextPos == null) {
      await setPlaying(false);
      return;
    }
    final nextQueueIndex = snap.playOrder[nextPos];
    _updateSnapshot(
      snap.copyWith(playOrderPos: nextPos),
      refresh: _StageRefresh.none,
    );
    await playQueueIndex(nextQueueIndex, manualSelection: manual);
  }

  /// 播放逻辑顺序中的上一首（曲内已播超过 3 秒时优先回零重听当前曲目）。
  Future<void> previous() async {
    final snap = _snapshotNotifier.value;
    if (snap.queue.isEmpty) return;

    if (currentTrackPositionSeconds > 3.0) {
      await seekRelativeTrackSeconds(0.0);
      return;
    }
    final prevPos = _resolvePreviousPlayOrderPos();
    if (prevPos == null) {
      await seekRelativeTrackSeconds(0.0);
      return;
    }
    final prevQueueIndex = snap.playOrder[prevPos];
    _updateSnapshot(
      snap.copyWith(playOrderPos: prevPos),
      refresh: _StageRefresh.none,
    );
    await playQueueIndex(prevQueueIndex, manualSelection: true);
  }

  /// 在当前逻辑曲目相对坐标（`0 ~ duration`）内精确跳转，并同步防爆耳微淡入。
  Future<void> seekRelativeTrackSeconds(double trackSeconds) async {
    if (_disposed || !_hasCurrentAudioFile) return;
    final snap = _snapshotNotifier.value;
    final item = snap.currentItem;
    final client = _client;
    if (item == null ||
        client == null ||
        client.isDisposed ||
        !client.isInitialized) {
      return;
    }

    final trackDur = currentTrackDurationSeconds > 0
        ? currentTrackDurationSeconds
        : item.durationSeconds;
    final clampedRel = trackDur > 0
        ? trackSeconds.clamp(0.0, trackDur)
        : math.max(0.0, trackSeconds);
    final absPos = item.startSeconds + clampedRel;

    _microFadeDriver.cancel();
    final prefs = _preferences.read();
    final plan = _safetyCoordinator.compilePlan(
      _effectiveAudiophilePrefs(prefs),
      upstreamDspFilters: _buildUpstreamDspFilters(prefs),
    );
    if (_playingNotifier.value &&
        !plan.safetyLimiterEngaged &&
        plan.microFadeInDurationMs > 0) {
      client.setPropertyDouble('volume', 0.0);
    }

    client.command(<String>['seek', absPos.toStringAsFixed(3), 'absolute']);
    _positionNotifier.value = Duration(
      milliseconds: (clampedRel * 1000.0).round(),
    );
    if (_playingNotifier.value) {
      _applyVolumeWithSafetyFade(
        client: client,
        plan: plan,
        useMicroFade: true,
      );
    }
    unawaited(_persistPlaybackHistory(force: true));
    _syncAndroidMediaSession(forcePosition: true);
  }

  /// 按 `Duration` 在当前逻辑曲目内定位。
  Future<void> seekToTrackPosition(Duration position) =>
      seekRelativeTrackSeconds(position.inMilliseconds / 1000.0);

  /// 依次切换顺序、列表循环、单曲循环、随机循环。
  void cycleLoopMode() {
    const modes = AudioLoopMode.values;
    final current = _snapshotNotifier.value.loopMode;
    setLoopMode(modes[(current.index + 1) % modes.length]);
  }

  /// 切换互斥播放模式，保留当前曲目并同步原生预加载队列。
  void setLoopMode(AudioLoopMode mode) {
    if (!_applyLoopMode(mode)) return;
    _preferences.update((p) => p.copyWith(loopMode: mode));
  }

  bool _applyLoopMode(AudioLoopMode mode) {
    final snap = _snapshotNotifier.value;
    if (snap.loopMode == mode) return false;
    final shuffleChanged =
        (snap.loopMode == AudioLoopMode.shuffle) !=
        (mode == AudioLoopMode.shuffle);
    final order = shuffleChanged
        ? AudioPlaybackQueueBuilder.buildPlayOrder(
            length: snap.queue.length,
            currentIndex: snap.currentIndex,
            shuffle: mode == AudioLoopMode.shuffle,
          )
        : snap.playOrder;
    final client = _client;
    if (client != null && !client.isDisposed && client.isInitialized) {
      client.command(<String>['playlist-clear']);
    }
    _clearPrefetchTracking(releaseBridge: true);
    _updateSnapshot(
      snap.copyWith(
        loopMode: mode,
        playOrder: order,
        playOrderPos: AudioPlaybackQueueBuilder.playOrderPosition(
          order,
          snap.currentIndex,
          hint: snap.playOrderPos,
        ),
      ),
    );
    if (snap.isActive && !snap.isBuffering) {
      unawaited(_prefetchNextTrackIfPossible());
    }
    return true;
  }

  /// 调整软件安全缩放音量（`0 ~ 100`）；源码透传模式下保持受控只读提示。
  Future<void> setVolume(double volume) async {
    final clamped = volume.clamp(0.0, 100.0);
    final current = snapshot;
    final muted = clamped <= 0.0 && current.isMuted;
    // 同值仍需取消微淡入并写回播放内核，避免实际音量停在过渡值。
    if (clamped != current.volume || muted != current.isMuted) {
      _updateSnapshot(
        current.copyWith(volume: clamped, isMuted: muted),
        refresh: _StageRefresh.none,
      );
    }
    _preferences.update(
      (p) => p.copyWith(
        defaultVolume: clamped,
        isMuted: clamped <= 0.0 ? p.isMuted : false,
      ),
    );
    final client = _client;
    if (client != null && !client.isDisposed && client.isInitialized) {
      _microFadeDriver.cancel();
      final isMuted = _snapshotNotifier.value.isMuted;
      client.setPropertyFlag('mute', isMuted);
      if (!isMuted) {
        client.setPropertyDouble('volume', _effectiveVolume);
      }
    }
  }

  /// 切换静音状态。
  Future<void> toggleMute() async {
    final nextMute = !_snapshotNotifier.value.isMuted;
    _updateSnapshot(
      _snapshotNotifier.value.copyWith(isMuted: nextMute),
      refresh: _StageRefresh.none,
    );
    _preferences.update((p) => p.copyWith(isMuted: nextMute));
    final client = _client;
    if (client != null && !client.isDisposed && client.isInitialized) {
      _microFadeDriver.cancel();
      client.setPropertyFlag('mute', nextMute);
      if (!nextMute) {
        client.setPropertyDouble('volume', _effectiveVolume);
      }
    }
  }

  /// 在队列视图中动态展开或折叠指定 `.cue` 清单分组。
  Future<void> toggleCueExpansion(
    String cueRelativePath, {
    int? queueIndex,
  }) async {
    final norm = AudioPlaybackQueueBuilder.normalizeQueuePath(cueRelativePath);
    final snap = snapshot;
    bool matches(AudioQueueItem item) =>
        item.cueSheetPath != null &&
        AudioPlaybackQueueBuilder.normalizeQueuePath(item.cueSheetPath!) ==
            norm;
    final expandedIndex =
        queueIndex ??
        snap.queue.indexWhere((item) => item.isCueTrack && matches(item));
    final index = expandedIndex >= 0
        ? expandedIndex
        : snap.queue.indexWhere(matches);
    if (index < 0 ||
        index >= snap.queue.length ||
        !matches(snap.queue[index])) {
      return;
    }
    if (snap.queue[index].isCueTrack) {
      await collapseCueGroup(cueRelativePath, index);
    } else {
      await expandCueAtQueueIndex(index);
    }
  }

  /// 触发针对当前音频硬件直通路由的物理电平实证核验。
  Future<HardwareRouteVerificationResult> verifyAudiophileHardwareRoute() =>
      _verifyAudiophileHardwareRouteImpl();

  /// 确认解除当次会话 `-12 dBFS` 安全衰减并应用至底层客户端（需已完成后端硬件实证）。
  Future<AudioSafetyChainPlan> confirmFullScaleUnlock() =>
      _confirmFullScaleUnlockImpl();

  /// 切换 `-12 dBFS` 发烧防炸耳天花板保护开关，开启时立即重锁安全限幅并热更路由。
  Future<void> setAudiophileSafetyLimiterEnabled(bool enabled) =>
      _setAudiophileSafetyLimiterEnabledImpl(enabled);

  /// 读取最新音频设备列表并在可用时刷新给设置页/弹窗展示。
  Future<List<MpvAudioDevice>> refreshAudioDevices() =>
      _refreshAudioDevicesImpl();

  /// 切换输出设备并自动重锁 `-12 dBFS` 防炸耳门锁，消除切设备爆耳风险。
  Future<void> selectAudioDevice(String deviceName) =>
      _selectAudioDeviceImpl(deviceName);

  /// 将持久化存储中刚变更的高保真参数（限幅/重采样/独占/增益）实时下发到活跃客户端。
  Future<void> syncPreferencesFromStore({
    AudioPlaybackPrefsData? overridePrefs,
  }) => _syncPreferencesFromStoreImpl(overridePrefs: overridePrefs);

  /// 切换桌面端置顶便携小窗形态（通过窗口抽象端口委托给宿主壳层）。
  Future<void> setDesktopMiniWindow(bool enabled) async {
    if (_disposed) throw StateError('播放会话已关闭');
    if (_closeOperation != null) throw StateError('播放会话正在关闭');
    await _setDesktopMiniWindow(enabled);
  }

  Future<void> _setDesktopMiniWindow(bool enabled) async {
    if (_desktopWindowTransition != null) throw StateError('窗口正在切换，请重试');
    final snapshot = _snapshotNotifier.value;
    if (enabled && snapshot.desktopMiniLayoutPending) {
      throw StateError('请先恢复桌面窗口');
    }
    if (snapshot.layoutDesktopMiniWindow == enabled) return;
    final transition = Completer<void>();
    _desktopWindowTransition = transition;
    try {
      if (enabled) {
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(desktopMiniLayoutPending: true),
        );
        try {
          await _enterDesktopAudioMiniWindow(width: 72, height: 72);
        } catch (error, stackTrace) {
          _recordError(
            code: 'desktop_audio_mini_enter_failed',
            message: '进入桌面音频小窗失败',
            error: error,
            stackTrace: stackTrace,
          );
          try {
            await _windowPort.exitDesktopMiniWindow();
            if (!_disposed) {
              _updateSnapshot(
                _snapshotNotifier.value.copyWith(
                  desktopMiniLayoutPending: false,
                ),
              );
            }
          } catch (restoreError, restoreStack) {
            _recordError(
              code: 'desktop_audio_mini_restore_failed',
              message: '桌面音频小窗恢复失败',
              error: restoreError,
              stackTrace: restoreStack,
            );
          }
          Error.throwWithStackTrace(error, stackTrace);
        }
      } else {
        await _windowPort.exitDesktopMiniWindow();
      }
      if (!_disposed) {
        _updateSnapshot(
          _snapshotNotifier.value.copyWith(
            isDesktopMiniWindow: enabled,
            desktopMiniLayoutPending: false,
          ),
        );
      }
    } finally {
      _desktopWindowTransition = null;
      transition.complete();
    }
  }

  /// 系统窗口移动结束事件；仅支持桌面吸附能力的宿主提供。
  Stream<void> get desktopMiniMoveEnded {
    final port = _windowPort;
    return port is DesktopMiniDockPort
        ? (port as DesktopMiniDockPort).desktopMiniMoveEnded
        : const Stream.empty();
  }

  /// 桌面音频小窗失焦事件，其他平台不订阅。
  Stream<void> get desktopAudioMiniBlur {
    final port = _windowPort;
    return port is DesktopAudioMiniWindowPort
        ? (port as DesktopAudioMiniWindowPort).desktopAudioMiniBlur
        : const Stream.empty();
  }

  /// 只在桌面音频小窗活动期间查询并修正实际窗口边缘。
  Future<DesktopMiniDockSide?> snapDesktopMiniWindow() async {
    final port = _windowPort;
    if (_disposed ||
        _closeOperation != null ||
        _desktopWindowTransition != null ||
        !snapshot.isDesktopMiniWindow ||
        port is! DesktopMiniDockPort) {
      return null;
    }
    final transition = Completer<void>();
    _desktopWindowTransition = transition;
    try {
      return await (port as DesktopMiniDockPort).snapDesktopMiniWindow();
    } finally {
      _desktopWindowTransition = null;
      transition.complete();
    }
  }

  /// 仅缩放现有桌面小窗，不创建播放会话或覆盖主窗口恢复快照。
  Future<void> resizeDesktopMiniWindow({
    required double width,
    required double height,
  }) async {
    if (_disposed ||
        _closeOperation != null ||
        _desktopWindowTransition != null ||
        !_snapshotNotifier.value.isDesktopMiniWindow) {
      throw StateError('桌面小窗当前无法调整尺寸');
    }
    final transition = Completer<void>();
    _desktopWindowTransition = transition;
    try {
      await _enterDesktopAudioMiniWindow(width: width, height: height);
    } finally {
      _desktopWindowTransition = null;
      transition.complete();
    }
  }

  Future<void> _enterDesktopAudioMiniWindow({
    required double width,
    required double height,
  }) {
    final port = _windowPort;
    if (port is DesktopAudioMiniWindowPort) {
      return (port as DesktopAudioMiniWindowPort).enterDesktopAudioMiniWindow(
        width: width,
        height: height,
      );
    }
    return port.enterDesktopMiniWindow(width: width, height: height);
  }

  /// 将当前正在播放的专辑队列或单曲移交给桌面端已配置的外部发烧播放器接力。
  Future<LaunchPlaybackResult?> relayActiveToDesktop({
    String? targetId,
    bool allowWithoutBeefweb = false,
  }) => _relayActiveToDesktopImpl(
    targetId: targetId,
    allowWithoutBeefweb: allowWithoutBeefweb,
  );

  /// 切换到独立视频前保存音频断点并有序结束旧会话，避免失效小窗残留。
  Future<void> pauseForVideoSession() async {
    if (_disposed || !_activeNotifier.value) return;
    await stopAndClose();
  }

  /// 彻底结束音频播放会话，重置叶子通知器并通知歌词端口清空当前活动曲目。
  Future<void> stopAndClose() {
    if (_disposed) return Future<void>.value();
    final active = _closeOperation;
    if (active != null) return active.future;
    final operation = Completer<void>();
    _closeOperation = operation;
    _mediaOpenSeq++;
    unawaited(_finishClose(operation));
    return operation.future;
  }

  Future<void> _finishClose(Completer<void> operation) async {
    try {
      await _stopAndClose();
      operation.complete();
    } catch (error, stackTrace) {
      operation.completeError(error, stackTrace);
    } finally {
      _closeOperation = null;
    }
  }

  Future<void> _stopAndClose() async {
    await _desktopWindowTransition?.future;
    if (_disposed) return;
    if (_snapshotNotifier.value.layoutDesktopMiniWindow) {
      await _setDesktopMiniWindow(false);
    }
    await _persistPlaybackHistory(force: true);
    _cueBoundaryTimer?.cancel();
    _cueBoundaryTimer = null;
    _microFadeDriver.cancel();
    _mediaOpenSeq++;
    for (final domain in PlaybackTaskDomain.values) {
      _engine.cancelTaskDomain(domain);
    }
    _clearPrefetchTracking(releaseBridge: true);
    await _releaseCurrentClient();
    _engine.resetSession(stage: PlaybackStageKind.audio);
    _assets.releaseCueHeader();

    _collectionEpoch++;
    _activeWork = null;
    _binding = null;
    _loadedPhysicalItem = null;
    _rawDurationSeconds = 0.0;
    _lastConfirmedAudioPosSeconds = 0.0;
    _lastSyncedLyricSignature = null;

    _playingNotifier.value = false;
    _activeNotifier.value = false;
    _positionNotifier.value = Duration.zero;
    _durationNotifier.value = Duration.zero;
    _updateSnapshot(
      AudioPlaybackSnapshot(
        loopMode: _preferences.read().loopMode,
        volume: _preferences.read().defaultVolume,
        isMuted: _preferences.read().isMuted,
        audiophileSafetyState: _safetyCoordinator.deviceSafetyState,
        audiophilePlan: _safetyCoordinator.compilePlan(
          _effectiveAudiophilePrefs(_preferences.read()),
          upstreamDspFilters: _buildUpstreamDspFilters(_preferences.read()),
        ),
      ),
    );
    _clearLyrics();
    await _androidMediaSessionPort?.stopSession();
  }

  void _detachPrefetchObserver() {
    unawaited(_prefetchChanges?.cancel());
    _prefetchChanges = null;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _assets.releaseCueHeader();
    _desktopRelayEpoch++;
    _cueBoundaryTimer?.cancel();
    _cueBoundaryTimer = null;
    _microFadeDriver.cancel();
    _safetyCoordinator.detachSession(this);
    unawaited(_clientEventSub?.cancel());
    _clientEventSub = null;
    unawaited(_releaseCurrentClient());
    _positionNotifier.removeListener(_syncLyricsClock);
    _playingNotifier.removeListener(_syncLyricsClock);
    _positionNotifier.dispose();
    _durationNotifier.dispose();
    _playingNotifier.dispose();
    _activeNotifier.dispose();
    _volumeNotifier.dispose();
    _desktopMiniLayoutNotifier.dispose();
    _stageRevision.dispose();
    _stageContentRevision.dispose();
    _miniBarRevision.dispose();
    _snapshotNotifier.dispose();
    super.dispose();
  }

  AudiophileAudioPreferences _effectiveAudiophilePrefs(
    AudioPlaybackPrefsData prefs,
  ) {
    return prefs.toAudiophilePreferences();
  }

  void _updateSnapshot(
    AudioPlaybackSnapshot next, {
    _StageRefresh refresh = _StageRefresh.full,
  }) {
    if (_disposed) return;
    final previous = _snapshotNotifier.value;
    // 建队和分轨变更产生新布局，只有控制器内部的标签补全保留布局标识。
    if (next.queue is! _PublishedAudioQueue && next.queue.isNotEmpty) {
      next = next.copyWith(queue: _PublishedAudioQueue(next.queue));
    }
    if (!identical(previous.expandedCuePaths, next.expandedCuePaths)) {
      next = next.copyWith(
        expandedCuePaths: Set.unmodifiable(next.expandedCuePaths),
      );
    }
    if (previous.currentItem?.variantId != next.currentItem?.variantId &&
        identical(previous.cover, next.cover)) {
      // 切换物理音轨时不可沿用上一张专辑图；等待当前曲目的封面解析。
      next = next.copyWith(
        cover: const EmptyAudioCover(),
        clearCoverVariantTag: true,
      );
    }
    _snapshotNotifier.value = next;
    if (_disposed) return;
    _volumeNotifier.value = (
      volume: snapshot.volume,
      isMuted: snapshot.isMuted,
    );
    _desktopMiniLayoutNotifier.value = snapshot.layoutDesktopMiniWindow;
    if (refresh != _StageRefresh.none) {
      _stageRevision.value++;
      if (_disposed) return;
    }
    if (refresh == _StageRefresh.full) {
      _stageContentRevision.value++;
      if (_disposed) return;
      if (previous.currentItem?.itemId != next.currentItem?.itemId ||
          previous.currentItem?.title != next.currentItem?.title ||
          !identical(previous.cover, next.cover) ||
          previous.coverVariantTag != next.coverVariantTag ||
          previous.layoutDesktopMiniWindow != next.layoutDesktopMiniWindow) {
        _miniBarRevision.value++;
      }
    }
    if (_disposed) return;
    notifyListeners();
  }
}
