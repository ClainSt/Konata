import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_sources/engine_sources.dart' show SourcePathRules, SubtitleDirectoryIndex, SubtitleMatcher;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import '../playback_log_helper.dart';
import '../playback_storage_paths.dart';
import '../subtitles/subtitle_font_pool_manager.dart';
import 'konata_video_texture_bridge.dart';
import 'media_store_publisher_port.dart';
import 'mpv_session_dependencies.dart';

part 'embedded_mpv_session_events.dart';
part 'embedded_mpv_session_loading.dart';
part 'embedded_mpv_session_requests.dart';
part 'embedded_mpv_session_sidecars.dart';
part 'embedded_mpv_session_surface.dart';
part 'embedded_mpv_session_surface_android.dart';

/// 内置 `libmpv` 视频底层会话封装（管理 Windows D3D11 共享纹理 / Android Surface、
/// 统一四维代数事件隔离、共享发烧音频安全链、硬解容错软解回退及安全串行销毁）。
class EmbeddedMpvSession {
  /// 创建内置视频会话实例。
  EmbeddedMpvSession({
    required this.storageRoot,
    required this.streamBridge,
    this.logStore,
    this.clientFactory,
    this.nativeClientAcquirer,
    this.nativeClientReleaser,
    this.desktopSurfaceBridge,
    this.desktopProfileDelegate,
    this.gatewayFactory,
    this.probeCollector = const PlaybackProbeCollector(),
    this.subtitleDirectoryIndex,
    this.androidSurfacePort,
    this.mediaStorePublisher,
    this.externalSubtitleMatcher,
    this.isWindowsOverride,
    this.isAndroidOverride,
    SubtitleFontPoolManager? fontPoolManager,
  }) : _fontPoolManager = fontPoolManager ?? SubtitleFontPoolManager(storageRoot: storageRoot);

  static final _surfaceProfileSamples = <Map<String, Object>>[];

  /// 仅供启用 KONATA_PROFILE_SURFACE 的实机专项读取并清空有界时序样本。
  static List<Map<String, Object>> drainAndroidSurfaceProfileSamples() {
    final result = List<Map<String, Object>>.of(_surfaceProfileSamples);
    _surfaceProfileSamples.clear();
    return result;
  }

  static const int _propTimePos = 201;
  static const int _propDuration = 202;
  static const int _propPause = 203;
  static const int _propCoreIdle = 204;
  static const int _propSpeed = 205;
  static const int _propVolume = 206;
  static const int _propMute = 207;
  static const int _propAid = 208;
  static const int _propSid = 209;
  static const int _propTrackListCount = 210;
  static const int _propHwdecCurrent = 211;
  static const int _propAudioDeviceList = 212;
  static const int _propAudioDevice = 213;

  final StorageRootPort storageRoot;
  final LocalStreamBridgePort streamBridge;
  final DiagnosticLogPort? logStore;
  final LibMpvClient Function()? clientFactory;
  final NativeMpvClientAcquirer? nativeClientAcquirer;
  final NativeMpvClientReleaser? nativeClientReleaser;
  final KonataVideoTextureBridge? desktopSurfaceBridge;
  final MpvPlatformProfileDelegate? desktopProfileDelegate;
  final MediaSourceGatewayFactoryPort? gatewayFactory;
  final PlaybackProbeCollector probeCollector;
  final SubtitleDirectoryWarmupPort? subtitleDirectoryIndex;
  final AndroidVideoSurfacePort? androidSurfacePort;
  final MediaStorePublisherPort? mediaStorePublisher;
  final ExternalSubtitleMatchFn? externalSubtitleMatcher;
  final bool? isWindowsOverride;
  final bool? isAndroidOverride;
  final _sessionDirectoryCache = SubtitleDirectoryIndex();
  final SubtitleFontPoolManager _fontPoolManager;

  String _defaultSubFontsDir = '';
  String _baselineSubFontsDir = '';
  String _activeSubFontsDir = '';

  int? _textureIdValue;
  bool _underlayActiveValue = false;
  String _renderBackendValue = '';
  String _adapterNameValue = '';

  final StreamController<int?> _textureIdController = StreamController<int?>.broadcast();
  final StreamController<bool> _underlayActiveController = StreamController<bool>.broadcast();
  final StreamController<String> _renderBackendController = StreamController<String>.broadcast();
  final StreamController<String> _adapterNameController = StreamController<String>.broadcast();

  /// 当前原生共享纹理编号（底层挖空直出或未就绪时为负值或空）。
  int? get textureId => _textureIdValue;

  /// 原生共享纹理编号变化广播流。
  Stream<int?> get textureIdChanges => _textureIdController.stream;

  /// 当前是否激活桌面端底层 10-bit/HDR 视口挖空直出模式。
  bool get underlayActive => _underlayActiveValue;

  /// 底层视口挖空激活状态变化广播流。
  Stream<bool> get underlayActiveChanges => _underlayActiveController.stream;

  /// 当前实际图形后端名称（`gpu_next` / `dcomp_10bit` / `d3d11_fp16` / `sw` / `gpu-next`）。
  String get renderBackend => _renderBackendValue;

  /// 图形后端名称变化广播流。
  Stream<String> get renderBackendChanges => _renderBackendController.stream;

  /// 当前显卡适配器或渲染说明。
  String get adapterName => _adapterNameValue;

  /// 显卡适配器信息变化广播流。
  Stream<String> get adapterNameChanges => _adapterNameController.stream;

  void _setTextureId(int? value) {
    if (_textureIdValue == value) return;
    _textureIdValue = value;
    if (!_textureIdController.isClosed) {
      _textureIdController.add(value);
    }
  }

  void _setUnderlayActive(bool value) {
    if (_underlayActiveValue == value) return;
    _underlayActiveValue = value;
    if (!_underlayActiveController.isClosed) {
      _underlayActiveController.add(value);
    }
  }

  void _setRenderBackend(String value) {
    if (_renderBackendValue == value) return;
    _renderBackendValue = value;
    if (!_renderBackendController.isClosed) {
      _renderBackendController.add(value);
    }
  }

  void _setAdapterName(String value) {
    if (_adapterNameValue == value) return;
    _adapterNameValue = value;
    if (!_adapterNameController.isClosed) {
      _adapterNameController.add(value);
    }
  }

  bool get _isWindows => isWindowsOverride ?? Platform.isWindows;
  bool get _isAndroid => isAndroidOverride ?? Platform.isAndroid;

  /// 事件回调钩子（由上层 `VideoPlaybackController` 绑定）。
  void Function(double posSeconds)? onPositionChanged;
  void Function(double posSeconds)? onSeekPositionRecovered;
  void Function(double durationSeconds)? onDurationChanged;
  void Function(bool isPlaying)? onPlayingChanged;
  void Function(bool isBuffering)? onBufferingChanged;
  void Function(double speed)? onSpeedChanged;
  void Function()? onFirstFrameRendered;
  void Function(String hwdecCurrent)? onHwdecChanged;
  void Function({
    required List<SubtitleChoice> subtitles,
    required List<AudioTrackChoice> audioTracks,
    required List<PlaybackChapter> chapters,
    required List<MpvAudioDevice> audioDevices,
  })?
  onMediaMetadataUpdated;
  void Function(int reason, int errorCode)? onEndOfFile;
  void Function(String message)? onNotice;
  void Function(String message)? onFatalError;

  /// 当前文件将以软解重新载入，下一次开始事件仍属于同一物理媒体。
  void Function()? onSoftwareReload;

  /// 统一内核同步钩子：由上层注入以串入 `UnifiedPlaybackEngine` 与 `AudiophileSafetyCoordinator`。
  void Function(LibMpvClient client)? onNativeClientBound;
  String? Function(String leaseToken)? onBindMainStreamLease;
  void Function(int playlistEntryId)? onPlaylistEntryStarted;
  bool Function({int? playlistEntryId})? onValidatePhysicalEvent;
  void Function()? onFileLoaded;
  void Function(LibMpvClient client)? onApplyAudiophileSafetyChain;
  void Function(LibMpvClient client, {required double targetVolume, required bool isMuted})? onTriggerMicroFadeIn;
  void Function(List<MpvAudioDevice> devices, String? currentDevice)? onAudioDeviceListChanged;

  /// 外挂文本字幕发现回调：交由上层 `SubtitleMemoryEngine` 单一串行通道完成编码归一与 `cached` 挂载选轨。
  Future<void> Function(
    List<String> textSubtitlePaths,
    CrossEpisodeTrackMemory trackMemory,
    TrackPreferences trackPreferences,
  )?
  onMountExternalTextSubtitles;

  /// 用户在本次应用内为当前版本手动添加且已子集化的原字幕路径。
  Iterable<String> Function()? rememberedSubtitlePaths;

  /// 读取已挂载 `memory://` 内存字幕轨道 ID 到真实原始文件路径映射的回调（供轨道合并去重与组名提炼）。
  Map<int, String> Function()? mountedSubtitleSourcePathsReader;

  /// 读取当前已挂载云端子集化独立对比轨道 ID 集合的回调（供侧栏保留「子集化」独立选项）。
  Set<int> Function()? mountedCloudSubsetTrackIdsReader;

  /// 当前已生效的 `sub-fonts-dir` 目录路径（用于单测验证字库直挂与哈希池切换）。
  String get activeSubFontsDir => _activeSubFontsDir;

  /// 非云端子集化基准字体目录（原字幕切换回本地/默认字体对比时恢复此目录）。
  String get baselineSubFontsDir => _baselineSubFontsDir.isNotEmpty ? _baselineSubFontsDir : _defaultSubFontsDir;

  LibMpvClient? _client;
  // 驱逐后不再接受播放指令，宿主表面仍要等待同一客户端终止。
  LibMpvClient? _retiringClient;
  StreamSubscription<MpvClientEvent>? _eventSub;
  StreamSubscription<NativeTextureChangedEvent>? _desktopSurfaceChangeSub;
  StreamSubscription<AndroidSurfaceDescriptor?>? _androidSurfaceSub;
  AndroidVideoSurfacePort? _androidSurface;
  Future<void> _androidSurfaceSerial = Future<void>.value();
  _QueuedAndroidResize? _pendingAndroidResize;
  bool _useAndroidSurfaceSession = false;
  int _boundAndroidWid = 0;
  int _boundAndroidWidth = 0;
  int _boundAndroidHeight = 0;
  int _boundAndroidHdrPeak = -1;
  Timer? _firstFrameWatchdogTimer;
  bool _firstFrameWatchdogReboundOnce = false;

  int? _desktopSurfaceSessionId;
  Completer<void>? _desktopTextureCreating;
  Future<void>? _desktopTextureRelease;
  bool _usingGpuNextUnderlay = false;
  final List<String> _activeStreamTokens = [];
  List<String> _pendingExternalSubtitles = const [];
  List<String> _pendingExternalAudioPaths = const [];
  final _audioMounts = <String, Future<int>>{};
  int _audioSelection = 0;
  CrossEpisodeTrackMemory _trackMemory = const CrossEpisodeTrackMemory();
  TrackPreferences _trackPreferences = const TrackPreferences();
  String _currentMediaTarget = '';
  double? _lastPositionSeconds = 0.0;
  double _seekTargetForReload = 0.0;
  double? _pendingInitialSeekSeconds;
  double _totalDurationSeconds = 0.0;
  double _desiredVolume = 100.0;
  double _currentSpeed = 1.0;
  bool _currentMediaIsRemote = false;
  bool _isMuted = false;
  int _loadGeneration = 0;
  int _submittedGeneration = 0;
  Future<void>? _nativeStartup;
  bool _nativeReady = false;
  int? _activePlaylistEntryId;
  bool _waitingForReplacement = false;
  bool _loadFailed = false;
  bool _fileLoadedForCurrentGen = false;
  bool _seekAwaitingRestart = false;
  int _seekRequestId = 0;
  double _positionBeforeSeek = 0;
  bool _seekStarted = false;
  bool _hasRestartedFirstFrame = false;
  bool _hwdecWasEnabled = true;
  bool _hwdecFallbackAttempted = false;
  bool _usingSoftwareFallback = false;
  bool? _lastDynamicHdrActive;
  bool _positionObserved = true;
  Timer? _metadataSnapshotTimer;
  String _activeAndroidVo = MpvQualityProfile.androidVideoDriver;
  bool _disposed = false;
  Future<void>? _disposeFuture;
  bool _closingSilenced = false;
  bool _videoTrackEnabled = true;
  String? _savedVidBeforeDisable;
  VideoAspectMode _aspectMode = VideoAspectMode.auto;
  String? _cachedMpvVersion;
  String? _cachedFfmpegVersion;
  PlaybackQualityConfig _lastQualityConfig = const PlaybackQualityConfig();
  DateTime? _suppressBufferingUntil;
  ({EmbeddedVideoLoadRequest request, int generation})? _pendingRemoteSidecarJob;

  bool get isDisposed => _disposed;
  bool get isInitialized => _nativeReady && !_closingSilenced && activeClient?.isInitialized == true;
  bool get isUsingSoftwareFallback => _usingSoftwareFallback;
  bool get isPositionObservationEnabled => _positionObserved;

  /// 只有本次选择的文件已装载，跳转命令与随后收到的事件才能归属同一文件。
  bool get canSeek =>
      isInitialized &&
      !_loadFailed &&
      _fileLoadedForCurrentGen &&
      !_waitingForReplacement &&
      _submittedGeneration == _loadGeneration;

  /// 当前活跃的底层 `libmpv` 客户端实例（供上层字幕内存引擎与安全音频链统一控制）。
  LibMpvClient? get activeClient => (_disposed || _client == null || _client!.isDisposed) ? null : _client;

  /// 当前物理媒体装载代数（切集或销毁时递增）。
  int get loadGeneration => _loadGeneration;

  /// 仅采样已确认装载且未处于异步跳转中的原生时间，供断点保存使用。
  double? readPositionForPersistence() {
    final client = activeClient;
    if (client == null ||
        !client.isInitialized ||
        !_fileLoadedForCurrentGen ||
        !_hasRestartedFirstFrame ||
        _seekAwaitingRestart ||
        client.getPropertyFlag('seeking') == true) {
      return null;
    }
    final position = client.getPropertyDouble('time-pos');
    if (position != null && position.isFinite && position >= 0) {
      _lastPositionSeconds = position;
      return position;
    }
    // 异常结束时原生属性可能已销毁，保留隐藏控制条期间最近的有效采样。
    final last = _lastPositionSeconds;
    return _loadFailed && last != null && last > 0 ? last : null;
  }

  /// 实时读取当前底层精确播放秒数（OSD 隐藏退订期间供低频持久化与唤醒同步使用）。
  double? _readCurrentPositionSeconds() {
    final client = _client;
    if (_disposed || client == null || client.isDisposed || !client.isInitialized) {
      return null;
    }
    final pos = client.getPropertyDouble('time-pos');
    if (pos != null && pos.isFinite) {
      _lastPositionSeconds = pos;
      return pos;
    }
    return _lastPositionSeconds;
  }

  /// 控制是否启用 `time-pos` 属性高频订阅（OSD 隐藏稳态或画中画时退订，消除无效进度唤醒）。
  void setPositionObservationEnabled(bool enabled) {
    if (_positionObserved == enabled) return;
    _positionObserved = enabled;
    final client = _client;
    if (_disposed || client == null || client.isDisposed || !client.isInitialized) {
      return;
    }
    if (enabled) {
      client.observeProperty(_propTimePos, 'time-pos', MpvFormat.double_);
      if (_waitingForReplacement || _loadFailed || _seekAwaitingRestart) return;
      final latest = _readCurrentPositionSeconds();
      if (latest != null) {
        onPositionChanged?.call(latest);
      }
    } else if (client is LibMpvUnobservable) {
      (client as LibMpvUnobservable).unobserveProperty(_propTimePos);
    }
  }

  /// 初始化底层 `libmpv`（Windows 创建 D3D11 共享纹理 / Android 绑定原生像素表面）并起播首个视频。
  Future<void> initializeAndLoad({
    required EmbeddedVideoLoadRequest request,
    required PlaybackQualityConfig qualityConfig,
    CrossEpisodeTrackMemory trackMemory = const CrossEpisodeTrackMemory(),
    TrackPreferences trackPreferences = const TrackPreferences(),
    double initialVolume = 100.0,
    Future<AndroidVideoSurfacePort> Function()? androidSurfaceSupplier,
  }) async {
    if (_disposed) return;
    final initialGeneration = _loadGeneration;
    _PreparedVideoMedia? prepared;
    var handedOff = false;
    try {
      // 媒体路径/字幕缓存/云端建联与 MPV 原生初始化相互独立。
      // 两路都结束后才装载媒体；失败或提前关闭时仅清理本次准备的令牌。
      final startup = _nativeStartup = _initializeNativeForMedia(
        request: request,
        qualityConfig: qualityConfig,
        trackMemory: trackMemory,
        trackPreferences: trackPreferences,
        initialVolume: initialVolume,
        androidSurfaceSupplier: androidSurfaceSupplier,
      ).whenComplete(() => _nativeStartup = null);
      await Future.wait<void>([
        _prepareMediaAndSidecars(request).then((value) {
          prepared = value;
        }),
        startup,
      ]);
      if (_disposed || _closingSilenced || initialGeneration != _loadGeneration) {
        return;
      }
      handedOff = true;
      await _loadMediaVariant(request, trackMemory: _trackMemory, prepared: prepared);
    } finally {
      final token = prepared?.streamToken;
      if (!handedOff && token != null) {
        await _unregisterTokens([token]);
      }
    }
  }

  /// 在现有渲染会话内热切换至目标分集/变体（零黑闪、保持 D3D11 共享纹理句柄）。
  Future<void> loadMediaVariant(
    EmbeddedVideoLoadRequest request, {
    CrossEpisodeTrackMemory? trackMemory,
    TrackPreferences? trackPreferences,
  }) => _loadMediaVariant(request, trackMemory: trackMemory, trackPreferences: trackPreferences);

  /// 采集当前实时 40+ 项技术探针快照（仅在信息探针浮层打开时调用）。
  PlaybackProbeStats collectProbeStats() {
    final client = _client;
    if (_disposed || client == null || client.isDisposed) {
      return const PlaybackProbeStats();
    }
    return probeCollector.collect(
      client,
      gpuApiOverride: _renderBackendValue,
      mpvVersionCache: _cachedMpvVersion,
      ffmpegVersionCache: _cachedFfmpegVersion,
    );
  }

  /// 轻量采集顶栏角标及解码安全判断所需的核心属性。
  PlaybackProbeStats collectLightProbeStats({PlaybackProbeStats? previous}) {
    final client = _client;
    if (_disposed || client == null || client.isDisposed) {
      return previous ?? const PlaybackProbeStats();
    }
    return probeCollector.collectLight(
      client,
      gpuApiOverride: _renderBackendValue,
      mpvVersionCache: _cachedMpvVersion,
      ffmpegVersionCache: _cachedFfmpegVersion,
      previous: previous,
    );
  }

  /// 读取最新原生轨道并刷新侧栏列表。
  void refreshMetadata() => _emitMediaMetadataSnapshot();

  double _subtitleHudLiftPercent = 0.0;

  /// 当前由底部播控胶囊触发的字幕上抬百分比（`0.0` 表示恢复用户原始基线位置）。
  double get subtitleHudLiftPercent => _subtitleHudLiftPercent;

  /// 显隐控制栏只更新常规对白的位置，不切换 ASS 覆写模式或重新加载字幕轨。
  void setSubtitleHudLiftPercent(double liftPercent) {
    final normalized = liftPercent.isFinite ? liftPercent.clamp(0.0, 45.0).toDouble() : 0.0;
    if ((_subtitleHudLiftPercent - normalized).abs() < 0.05) return;
    _subtitleHudLiftPercent = normalized;
    final client = _client;
    if (_disposed || _closingSilenced || client == null || client.isDisposed || !client.isInitialized) return;
    final params = MpvQualityProfile.resolveSubtitleParameters(_lastQualityConfig, hudLiftPercent: normalized);
    MpvSafePropertySetter(logStore: logStore).setDouble(client, 'sub-pos', params.subPos);
  }

  /// 偏好观察包含音量、字幕授权等变化，只下发有差异的播放参数。
  void applyLiveQualityConfig(PlaybackQualityConfig config, {bool audioRouteChanged = false}) {
    final previous = _lastQualityConfig;
    _lastQualityConfig = config;
    final client = _client;
    if (_disposed || _closingSilenced || client == null || client.isDisposed || !client.isInitialized) return;

    if (previous.preset != config.preset || previous.hardwareDecode != config.hardwareDecode) {
      _updateLiveHardwareDecode(client, config);
    }
    final audioChanged =
        previous.audioDevice != config.audioDevice ||
        previous.exclusiveAudioOutput != config.exclusiveAudioOutput ||
        previous.audioResamplerPrecision != config.audioResamplerPrecision;
    if (audioChanged ||
        previous.preset != config.preset ||
        previous.debandEnabled != config.debandEnabled ||
        previous.keepPitch != config.keepPitch) {
      MpvQualityProfile.applyLiveQualityUpdate(
        client,
        config: config,
        previous: previous,
        isHdrSource: _lastDynamicHdrActive ?? false,
        isWindowsOverride: _isWindows,
        desktopDelegate: desktopProfileDelegate,
        onExclusiveFallbackNotice: onNotice,
        logStore: logStore,
      );
    }
    if (audioChanged || audioRouteChanged) {
      onApplyAudiophileSafetyChain?.call(client);
      _scheduleMediaMetadataSnapshot();
    }
    if (previous.subOverrideMode != config.subOverrideMode ||
        previous.subFontSize != config.subFontSize ||
        previous.subBottomMargin != config.subBottomMargin ||
        previous.subColorHex != config.subColorHex ||
        previous.subFontName != config.subFontName) {
      applyLiveSubtitleStyle(config);
    }
    if (!_sameShaderPaths(previous.activeShaderPaths, config.activeShaderPaths)) {
      unawaited(_updateLiveShaders(client, config.activeShaderPaths, ++_shaderRevision));
    }
  }

  int _shaderRevision = 0;

  static bool _sameShaderPaths(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> _updateLiveShaders(LibMpvClient client, List<String> paths, int revision) async {
    final verified = await MpvQualityProfile.filterExistingShaderPaths(paths);
    if (_disposed ||
        _closingSilenced ||
        client.isDisposed ||
        !identical(client, _client) ||
        revision != _shaderRevision ||
        !_sameShaderPaths(paths, _lastQualityConfig.activeShaderPaths)) {
      return;
    }
    final shaders = MpvQualityProfile.encodeShaderPaths(verified, isWindows: _isWindows, alreadyVerified: true);
    MpvSafePropertySetter(logStore: logStore).setString(client, 'glsl-shaders', shaders);
  }

  /// 同步播放控制与轨道操作封装（恢复播放时施加 S 型微淡入斜坡防爆音）。
  void setPlaying(bool playing) {
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    final wasPaused = client.getPropertyFlag('pause') ?? false;
    if (playing && wasPaused) {
      onTriggerMicroFadeIn?.call(client, targetVolume: _desiredVolume, isMuted: _isMuted);
    }
    client.setPropertyFlag('pause', !playing);
  }

  /// 返回跳转是否成功入队。命中内存缓存时同时抑制缓冲遮罩。
  bool seekAbsolute(double seconds) {
    final client = activeClient;
    if (!canSeek || client == null || !seconds.isFinite) return false;
    final target = seconds < 0 ? 0.0 : seconds;
    final ranges = client.readDemuxerSeekableRanges();
    if (!_queueSeek(['seek', target.toStringAsFixed(3), 'absolute', 'exact'], targetForReload: target)) return false;
    final cachedHit = MpvSeekableRange.isPositionCached(target, ranges);
    if (cachedHit) {
      _suppressBufferingUntil = DateTime.now().add(const Duration(milliseconds: 900));
      onBufferingChanged?.call(false);
    } else {
      _suppressBufferingUntil = null;
    }
    if (!(client.getPropertyFlag('pause') ?? false)) {
      onTriggerMicroFadeIn?.call(client, targetVolume: _desiredVolume, isMuted: _isMuted);
    }
    return true;
  }

  bool _queueSeek(List<String> command, {required double targetForReload}) {
    final client = activeClient;
    if (!canSeek || client == null || !targetForReload.isFinite) return false;
    final id = _seekRequestId + 1;
    if (client.commandAsync(id, command) < 0) {
      onNotice?.call('跳转失败，未更改播放位置');
      return false;
    }
    // 连续跳转只接受最新一次的失败回执。未确认的目标不能当成回退时钟。
    _seekRequestId = id;
    if (!_seekAwaitingRestart) _positionBeforeSeek = _lastPositionSeconds ?? _seekTargetForReload;
    _lastPositionSeconds = null;
    _seekTargetForReload = targetForReload < 0 ? 0 : targetForReload;
    _seekAwaitingRestart = true;
    _seekStarted = false;
    return true;
  }

  bool seekRelative(double deltaSeconds) {
    return _queueSeek([
      'seek',
      deltaSeconds.toStringAsFixed(3),
      'relative',
    ], targetForReload: (_lastPositionSeconds ?? _seekTargetForReload) + deltaSeconds);
  }

  void stepFrameForward() {
    _client?.setPropertyFlag('pause', true);
    _client?.command(['frame-step']);
  }

  void stepFrameBackward() {
    _client?.setPropertyFlag('pause', true);
    _client?.command(['frame-back-step']);
  }

  void setSpeed(double speed) {
    final clamped = speed.clamp(0.25, 4.0);
    _currentSpeed = clamped;
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    client.setPropertyDouble('speed', clamped);
    if (_currentMediaIsRemote) {
      final secs = MpvQualityProfile.resolveDemuxerReadaheadSecs(
        playbackSpeed: clamped,
        isRemoteStream: true,
        isAndroid: _useAndroidSurfaceSession,
      );
      client.setPropertyInt64('demuxer-readahead-secs', secs);
    }
  }

  void setVolume(double volume) {
    _desiredVolume = volume.clamp(0.0, 100.0);
    _client?.setPropertyDouble('volume', _desiredVolume);
  }

  void setMute(bool muted) {
    _isMuted = muted;
    _client?.setPropertyFlag('mute', muted);
  }

  /// 在不重建解码会话的前提下无缝切换视频轨道开关（用于视频小窗切换后台纯音频模式）。
  void setVideoTrackEnabled(bool enabled) {
    if (_videoTrackEnabled == enabled) return;
    _videoTrackEnabled = enabled;
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    if (!enabled) {
      final currentVid = client.getPropertyString('vid');
      if (currentVid != null && currentVid.isNotEmpty && currentVid != 'no') {
        _savedVidBeforeDisable = currentVid;
      }
      client.setPropertyString('vid', 'no');
    } else {
      final restore = _savedVidBeforeDisable;
      _savedVidBeforeDisable = null;
      client.setPropertyString('vid', (restore != null && restore.isNotEmpty) ? restore : 'auto');
      if (_useAndroidSurfaceSession && _androidSurface != null) {
        unawaited(attachOrRebindAndroidSurface(_androidSurface!));
      }
    }
  }

  /// 动态应用视频画面比例模式。
  void applyAspectMode(VideoAspectMode mode) {
    _aspectMode = mode;
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    _applyAspectModeToClient(client, mode);
  }

  /// 严格按「停止事件订阅 -> 释放 D3D11/Android 渲染句柄 -> 异步 `mpv_terminate_destroy` -> 注销流网桥」串行释放。
  Future<void> dispose() => _disposeFuture ??= _disposeResources();

  Future<void> _disposeResources() async {
    _disposed = true;
    ++_loadGeneration;
    _firstFrameWatchdogTimer?.cancel();
    _firstFrameWatchdogTimer = null;
    _metadataSnapshotTimer?.cancel();
    _metadataSnapshotTimer = null;
    _pendingRemoteSidecarJob = null;

    // 每项独立清理都要尝试，最后把首次异常及原始堆栈交给所有关闭调用方。
    Object? firstError;
    StackTrace? firstStack;
    Future<void> clean(FutureOr<void> Function() action) async {
      try {
        await action();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }

    await clean(() => _eventSub?.cancel());
    _eventSub = null;
    await clean(() => _desktopSurfaceChangeSub?.cancel());
    _desktopSurfaceChangeSub = null;
    await clean(() => _androidSurfaceSub?.cancel());
    _androidSurfaceSub = null;

    await clean(() => _releaseNativeResources(clean));

    final tokens = List<String>.from(_activeStreamTokens);
    _activeStreamTokens.clear();
    await clean(() => _unregisterTokens(tokens));
    // 广播流在调用关闭时立即停止接收数据，暂停的订阅恢复后才会收到结束通知。
    unawaited(_textureIdController.close());
    unawaited(_underlayActiveController.close());
    unawaited(_renderBackendController.close());
    unawaited(_adapterNameController.close());
    // 让未暂停的监听者在关闭结果和首个清理错误返回前排空结束通知。
    await Future<void>.delayed(Duration.zero);
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
  }

  // 旧纹理须先解除渲染上下文，原生线程退出后才能销毁它仍可能访问的窗口或表面。
  Future<void> _releaseNativeResources(Future<void> Function(FutureOr<void> Function()) clean) async {
    await _desktopTextureCreating?.future;
    final surfaceSessionId = _desktopSurfaceSessionId;
    final wasGpuNextUnderlay = _usingGpuNextUnderlay;
    if (surfaceSessionId != null && surfaceSessionId > 0 && desktopSurfaceBridge != null) {
      if (wasGpuNextUnderlay) {
        // vo=gpu-next 持有底层子窗口交换链，须先隐藏视口并关闭 libmpv，再销毁子窗口句柄。
        await clean(
          () => desktopSurfaceBridge!.setViewportRect(
            sessionId: surfaceSessionId,
            leftPx: 0,
            topPx: 0,
            rightPx: 0,
            bottomPx: 0,
            visible: false,
          ),
        );
      } else {
        await _releaseDesktopTexture(surfaceSessionId);
      }
    }
    _desktopSurfaceSessionId = null;
    _usingGpuNextUnderlay = false;

    final androidSurf = _androidSurface;
    _androidSurface = null;
    if (androidSurf != null || _useAndroidSurfaceSession) {
      await _androidSurfaceSerial.catchError((Object e) {
        PlaybackLogHelper.record(logStore, 'mpv-surface', '销毁期等待表面队列异常：$e', isError: true);
      });
      final activeClient = _client;
      if (activeClient != null && !activeClient.isDisposed && activeClient.isInitialized) {
        await clean(() => _detachAndroidOutputForClose(activeClient));
      }
    }

    final client = _client ?? _retiringClient;
    _client = null;
    _retiringClient = null;
    if (client != null) {
      if (!client.isDisposed && wasGpuNextUnderlay && client.isInitialized) {
        await clean(() {
          client.setPropertyString('vo', 'null');
          client.setPropertyString('wid', '0');
        });
      }
      if (nativeClientReleaser != null) {
        await nativeClientReleaser!(client);
      } else {
        await client.dispose();
      }
    }

    // 必须待 libmpv 原生线程完全终止后再释放 Android 底层表面与 JNI 全局引用，杜绝跨线程悬垂访问。
    if (androidSurf != null) {
      await clean(androidSurf.releaseSurface);
      // 注入的宿主端口随应用存活，播放会话仅释放本次表面资源。
      if (!identical(androidSurf, androidSurfacePort)) {
        await androidSurf.dispose();
      }
    }

    if (wasGpuNextUnderlay && surfaceSessionId != null && surfaceSessionId > 0 && desktopSurfaceBridge != null) {
      await desktopSurfaceBridge!.disposeSession(surfaceSessionId);
    }
  }
}
