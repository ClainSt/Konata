import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_sources/engine_sources.dart' show SubtitleDirectoryIndex;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import '../../domain/playback/ass_uue_font_decoder.dart';
import '../../domain/playback/hwdec_safety_policy.dart';
import '../../domain/playback/playback_probe_stats.dart';
import '../../domain/playback/subtitle_and_audio_choices.dart';
import '../../domain/playback/track_preferences.dart';
import '../../domain/playback/video_aspect_mode.dart';
import '../playback_log_helper.dart';
import '../playback_storage_paths.dart';
import '../subtitles/subtitle_font_pool_manager.dart';
import 'android_cjk_font_helper.dart';
import 'android_video_surface_port.dart';
import 'konata_video_texture_bridge.dart';
import 'libmpv_ffi.dart';
import 'media_store_publisher_port.dart';
import 'mpv_quality_profile.dart';
import 'playback_probe.dart';
import 'playback_sidecar_helpers.dart';

part 'embedded_mpv_session_sidecars.dart';
part 'embedded_mpv_session_surface.dart';

/// 单次内置视频装载描述。
class EmbeddedVideoLoadRequest {
  /// 创建视频装载请求。
  const EmbeddedVideoLoadRequest({
    required this.workId,
    required this.variant,
    this.source,
    this.startSeconds = 0.0,
    this.startPlaying = true,
    this.initialWidth = 1280,
    this.initialHeight = 720,
    this.prewarmedStreamToken,
    this.prewarmedMediaTarget,
  });

  final String workId;
  final MediaVariantRecord variant;
  final MediaSourceView? source;
  final double startSeconds;

  /// 冷恢复时在装载之前恢复暂停态，避免短暂自动播放。
  final bool startPlaying;
  final int initialWidth;
  final int initialHeight;

  /// 已在后台完成首尾元数据预热的流网桥会话令牌（无缝切换下一集时直接接管，免二次建联）。
  final String? prewarmedStreamToken;

  /// 与 [prewarmedStreamToken] 对应的本地回环播放 URL。
  final String? prewarmedMediaTarget;
}

typedef _PreparedVideoMedia = ({
  String mediaTarget,
  List<String> subtitlePaths,
  List<String> audioTargets,
  String? streamToken,
});

/// 原画截图模式（严格经 FFI 参数数组传递给 `screenshot-to-file`）。
enum ScreenshotCaptureMode {
  /// 纯净视频帧（不含字幕与任何 UI 浮层）。
  pureVideo('video', '纯净原画'),

  /// 视频帧叠加原生渲染字幕（不含 UI 浮层）。
  withSubtitles('subtitles', '含字幕原画');

  const ScreenshotCaptureMode(this.mpvFlag, this.label);

  /// 传递给 `libmpv` `screenshot-to-file` 的模式参数。
  final String mpvFlag;

  /// 界面展示名称。
  final String label;
}

/// 截图落盘或相册事务发布结果。
class ScreenshotCaptureResult {
  /// 创建截图结果。
  const ScreenshotCaptureResult({
    required this.mode,
    required this.displayLabel,
    this.file,
    this.galleryUri,
  });

  /// 本次截图模式。
  final ScreenshotCaptureMode mode;

  /// 面向用户的路径或相册位置展示文案。
  final String displayLabel;

  /// 桌面端直存作品目录的文件实体（Android 经 MediaStore 发布并清理临时文件后为 null）。
  final File? file;

  /// Android `MediaStore` 事务入库返回的内容 URI。
  final String? galleryUri;
}

/// 经上层统一播放内核互斥申请唯一底层 `LibMpvClient` 句柄的回调签名。
typedef NativeMpvClientAcquirer =
    Future<LibMpvClient> Function({Future<void> Function()? onEvicted});

/// 经上层统一播放内核安全释放底层 `LibMpvClient` 句柄的回调签名。
typedef NativeMpvClientReleaser = Future<void> Function(LibMpvClient client);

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
  }) : _fontPoolManager =
           fontPoolManager ?? SubtitleFontPoolManager(storageRoot: storageRoot);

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

  final StreamController<int?> _textureIdController =
      StreamController<int?>.broadcast();
  final StreamController<bool> _underlayActiveController =
      StreamController<bool>.broadcast();
  final StreamController<String> _renderBackendController =
      StreamController<String>.broadcast();
  final StreamController<String> _adapterNameController =
      StreamController<String>.broadcast();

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
  void Function(
    LibMpvClient client, {
    required double targetVolume,
    required bool isMuted,
  })?
  onTriggerMicroFadeIn;
  void Function(List<MpvAudioDevice> devices, String? currentDevice)?
  onAudioDeviceListChanged;

  /// 外挂文本字幕发现回调：交由上层 `SubtitleMemoryEngine` 单一串行通道完成编码归一与 `cached` 挂载选轨。
  Future<void> Function(
    List<String> textSubtitlePaths,
    CrossEpisodeTrackMemory trackMemory,
    TrackPreferences trackPreferences,
  )?
  onMountExternalTextSubtitles;

  /// 读取已挂载 `memory://` 内存字幕轨道 ID 到真实原始文件路径映射的回调（供轨道合并去重与组名提炼）。
  Map<int, String> Function()? mountedSubtitleSourcePathsReader;

  /// 读取当前已挂载云端子集化独立对比轨道 ID 集合的回调（供侧栏保留「子集化」独立选项）。
  Set<int> Function()? mountedCloudSubsetTrackIdsReader;

  /// 当前已生效的 `sub-fonts-dir` 目录路径（用于单测验证字库直挂与哈希池切换）。
  String get activeSubFontsDir => _activeSubFontsDir;

  /// 非云端子集化基准字体目录（原字幕切换回本地/默认字体对比时恢复此目录）。
  String get baselineSubFontsDir => _baselineSubFontsDir.isNotEmpty
      ? _baselineSubFontsDir
      : _defaultSubFontsDir;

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
  ({EmbeddedVideoLoadRequest request, int generation})?
  _pendingRemoteSidecarJob;

  bool get isDisposed => _disposed;
  bool get isInitialized =>
      _nativeReady && !_closingSilenced && activeClient?.isInitialized == true;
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
  LibMpvClient? get activeClient =>
      (_disposed || _client == null || _client!.isDisposed) ? null : _client;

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
    if (_disposed ||
        client == null ||
        client.isDisposed ||
        !client.isInitialized) {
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
    if (_disposed ||
        client == null ||
        client.isDisposed ||
        !client.isInitialized) {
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
      if (_disposed ||
          _closingSilenced ||
          initialGeneration != _loadGeneration) {
        return;
      }
      handedOff = true;
      await _loadMediaVariant(
        request,
        trackMemory: _trackMemory,
        prepared: prepared,
      );
    } finally {
      final token = prepared?.streamToken;
      if (!handedOff && token != null) {
        await _unregisterTokens([token]);
      }
    }
  }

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
        androidSurfaceSupplier ??
        (androidSurfacePort != null ? () async => androidSurfacePort! : null);
    _useAndroidSurfaceSession = _isAndroid || effectiveSurfaceSupplier != null;
    // 首个文件可能必须软解，保留原始偏好供后续兼容文件恢复。
    _hwdecFallbackAttempted = !_preLoadHwdecSafety(
      request.variant,
    ).allowHardwareDecode;
    final useDesktopSurface = _isWindows && !_useAndroidSurfaceSession;
    final isRemote =
        request.source != null &&
        !MediaSourceLocation.usesDirectPath(
          request.source!.kind,
          request.source!.location,
        );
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
    final shaderCheck = MpvQualityProfile.filterExistingShaderPaths(
      qualityConfig.activeShaderPaths,
    );
    final (verifiedShaders, _) = await (
      shaderCheck,
      _isAndroid
          ? AndroidCjkFontHelper.preparePortableCjkFontSymlinks(
              mpvDir,
              isAndroidOverride: _isAndroid,
            )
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
      qualityConfig: _hwdecFallbackAttempted
          ? qualityConfig.copyWith(hardwareDecode: false)
          : qualityConfig,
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
      isWindowsOverride: useDesktopSurface,
      desktopDelegate: desktopProfileDelegate,
      onExclusiveFallbackNotice: onNotice,
      logStore: logStore,
    );
    onApplyAudiophileSafetyChain?.call(client);
    // 存在微淡入斜坡钩子时先以静音起点装载，待首帧/重启动后再平滑拉起目标音量，防止启播瞬间爆音。
    client.setPropertyDouble(
      'volume',
      onTriggerMicroFadeIn != null ? 0.0 : _desiredVolume,
    );

    if (_positionObserved) {
      client.observeProperty(_propTimePos, 'time-pos', MpvFormat.double_);
    }
    client.observeProperty(_propDuration, 'duration', MpvFormat.double_);
    client.observeProperty(_propPause, 'pause', MpvFormat.flag);
    client.observeProperty(_propCoreIdle, 'core-idle', MpvFormat.flag);
    client.observeProperty(_propSpeed, 'speed', MpvFormat.double_);
    client.observeProperty(_propVolume, 'volume', MpvFormat.double_);
    client.observeProperty(_propMute, 'mute', MpvFormat.flag);
    client.observeProperty(_propAid, 'aid', MpvFormat.string);
    client.observeProperty(_propSid, 'sid', MpvFormat.string);
    client.observeProperty(
      _propTrackListCount,
      'track-list/count',
      MpvFormat.int64,
    );
    client.observeProperty(
      _propHwdecCurrent,
      'hwdec-current',
      MpvFormat.string,
    );
    if (useDesktopSurface) {
      client.observeProperty(
        _propAudioDeviceList,
        'audio-device-list',
        MpvFormat.string,
      );
      client.observeProperty(
        _propAudioDevice,
        'audio-device',
        MpvFormat.string,
      );
    }

    _eventSub = client.events.listen(_handleMpvEvent);

    if (ctrl != null) {
      _bindAndroidSurfaceController(ctrl);
      var desc = await ctrl.queryCurrent();
      if (desc == null ||
          desc.wid <= 0 ||
          desc.width <= 0 ||
          desc.height <= 0) {
        try {
          desc = await ctrl.surfaceChanges
              .where(
                (AndroidSurfaceDescriptor? e) =>
                    e != null && e.wid > 0 && e.width > 0 && e.height > 0,
              )
              .cast<AndroidSurfaceDescriptor>()
              .first
              .timeout(const Duration(milliseconds: 350));
        } on TimeoutException {
          desc = ctrl.current;
        }
      }
      if (_disposed) return;
      if (desc != null && desc.wid > 0 && desc.width > 0 && desc.height > 0) {
        await _enqueueAndroidSurfaceUpdate(desc, sourceCtrl: ctrl);
      }
    }
    // 原生句柄创建早于渲染表面、安全音量链和事件监听，三者就绪后才能复用。
    _nativeReady = true;
  }

  /// 在现有渲染会话内热切换至目标分集/变体（零黑闪、保持 D3D11 共享纹理句柄）。
  Future<void> loadMediaVariant(
    EmbeddedVideoLoadRequest request, {
    CrossEpisodeTrackMemory? trackMemory,
    TrackPreferences? trackPreferences,
  }) => _loadMediaVariant(
    request,
    trackMemory: trackMemory,
    trackPreferences: trackPreferences,
  );

  Future<void> _loadMediaVariant(
    EmbeddedVideoLoadRequest request, {
    CrossEpisodeTrackMemory? trackMemory,
    TrackPreferences? trackPreferences,
    _PreparedVideoMedia? prepared,
  }) async {
    // 先登记选择再等原生就绪，避免快速切集被首次装载覆盖。
    final generation = ++_loadGeneration;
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
    _lastPositionSeconds = request.startSeconds > 0
        ? request.startSeconds.toDouble()
        : 0.0;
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
          request.source != null &&
          !MediaSourceLocation.usesDirectPath(
            request.source!.kind,
            request.source!.location,
          );
      _currentMediaIsRemote = isRemote;
      // 本地媒体先执行零阻塞的同级 Fonts/ 原位直挂检测；若无原位目录，则与 loadfile 并行异步解包 Fonts.zip。
      var asyncLocalFontZip = false;
      if (!isRemote) {
        final inPlaceDir = await _resolveLocalInPlaceFontsDir(
          resolved.mediaTarget,
        );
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
        final formattedStart =
            request.startSeconds == request.startSeconds.roundToDouble()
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
      final rc = client.commandAsync(0, [
        'loadfile',
        resolved.mediaTarget,
        'replace',
      ]);
      await _unregisterTokens(previousTokens);
      if (_disposed || _closingSilenced || generation != _loadGeneration) {
        return;
      }
      if (rc < 0) {
        _reportLoadFailure(client, rc);
        return;
      }

      if (asyncLocalFontZip) {
        unawaited(
          _extractLocalFontZipInBackground(
            resolved.mediaTarget,
            generation: generation,
          ),
        );
      }

      if (request.source != null &&
          !MediaSourceLocation.usesDirectPath(
            request.source!.kind,
            request.source!.location,
          )) {
        if ((Platform.environment.containsKey('FLUTTER_TEST') ||
            Platform.environment.containsKey('DART_TEST'))) {
          unawaited(
            _discoverAndAttachRemoteSidecars(request, generation: generation),
          );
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

  void _handleMpvEvent(MpvClientEvent event) {
    if (_disposed || _closingSilenced || _loadFailed) return;
    // 远程建联期间新文件尚未提交，连开始事件也不可能属于本次选择。
    if (_submittedGeneration != _loadGeneration) return;
    // 切集后到下一次明确的开始事件之前，队列中残留的时间、文件结束和解码错误都属于旧文件。
    if (_waitingForReplacement && event is! MpvStartFileEvent) return;
    switch (event) {
      case MpvStartFileEvent():
        // 替换命令已提交时，队列中仍可能留有上一文件尚未投递的开始事件。
        if (_waitingForReplacement && event.playlistEntryId > 0) {
          final current = _client?.getPropertyInt64('playlist/0/id');
          if (current != null &&
              current > 0 &&
              current != event.playlistEntryId) {
            return;
          }
        }
        _waitingForReplacement = false;
        _activePlaylistEntryId = event.playlistEntryId > 0
            ? event.playlistEntryId
            : null;
        onPlaylistEntryStarted?.call(event.playlistEntryId);
        onBufferingChanged?.call(true);
      case MpvFileLoadedEvent():
        if (onValidatePhysicalEvent != null &&
            !onValidatePhysicalEvent!(
              playlistEntryId: _activePlaylistEntryId,
            )) {
          return;
        }
        _fileLoadedForCurrentGen = true;
        onFileLoaded?.call();
        _enforceHwdecSafetyPolicy();
        _syncDynamicHdrPipeline();
        final pendingSeek = _pendingInitialSeekSeconds;
        _pendingInitialSeekSeconds = null;
        _client?.setPropertyString('start', 'none');
        if (pendingSeek != null && pendingSeek > 0) {
          final currentPos = _client?.getPropertyDouble('time-pos');
          if (currentPos != null && (currentPos - pendingSeek).abs() > 2.5) {
            _queueSeek([
              'seek',
              pendingSeek.toStringAsFixed(1),
              'absolute',
              'exact',
            ], targetForReload: pendingSeek);
          }
        }
        _mountSidecarsAndResolveTracks();
        if (_useAndroidSurfaceSession && _videoTrackEnabled) {
          _scheduleFirstFrameWatchdog();
        }
        final activeClient = _client;
        if (activeClient != null && !activeClient.isDisposed) {
          onTriggerMicroFadeIn?.call(
            activeClient,
            targetVolume: _desiredVolume,
            isMuted: _isMuted,
          );
        }
        final sidecarJob = _pendingRemoteSidecarJob;
        if (sidecarJob != null && sidecarJob.generation == _loadGeneration) {
          _pendingRemoteSidecarJob = null;
          unawaited(
            _discoverAndAttachRemoteSidecars(
              sidecarJob.request,
              generation: sidecarJob.generation,
            ),
          );
        }
      case MpvPlaybackRestartEvent():
        if (onValidatePhysicalEvent != null &&
            !onValidatePhysicalEvent!(
              playlistEntryId: _activePlaylistEntryId,
            )) {
          return;
        }
        if (_seekStarted && _client?.getPropertyFlag('seeking') != true) {
          _seekAwaitingRestart = false;
          _seekStarted = false;
          final position = _client?.getPropertyDouble('time-pos');
          if (position != null && position.isFinite && position >= 0) {
            _lastPositionSeconds = position;
            if (_positionObserved) onPositionChanged?.call(position);
          }
        }
        if (_hasDecodedVideoFrame()) {
          _hasRestartedFirstFrame = true;
          _firstFrameWatchdogTimer?.cancel();
          _suppressBufferingUntil = null;
          onFirstFrameRendered?.call();
          onBufferingChanged?.call(false);
        } else if (_hwdecWasEnabled && !_hwdecFallbackAttempted) {
          // 音频已起播但硬件解码尚未产出任何像素帧，缩短看门狗以便迅速回落软解。
          _scheduleFirstFrameWatchdog(delay: const Duration(milliseconds: 450));
        }
        _syncHwdecCurrent();
        _scheduleMediaMetadataSnapshot();
      case MpvVideoReconfigEvent():
        _enforceHwdecSafetyPolicy();
        _syncDynamicHdrPipeline();
        if (_hasDecodedVideoFrame()) {
          _firstFrameWatchdogTimer?.cancel();
          if (!_hasRestartedFirstFrame && _fileLoadedForCurrentGen) {
            _hasRestartedFirstFrame = true;
            _suppressBufferingUntil = null;
            onFirstFrameRendered?.call();
            onBufferingChanged?.call(false);
          }
        }
        _syncHwdecCurrent();
        _scheduleMediaMetadataSnapshot();
      case MpvAudioReconfigEvent():
        _scheduleMediaMetadataSnapshot();
      case MpvPropertyChangeEvent():
        _handlePropertyEvent(event);
      case MpvLogMessageEvent():
        _inspectLogForHwdecFailure(event);
      case MpvEndFileEvent():
        _handleEndFile(event);
      case MpvSeekEvent():
        if (_seekAwaitingRestart &&
            _fileLoadedForCurrentGen &&
            (onValidatePhysicalEvent?.call(
                  playlistEntryId: _activePlaylistEntryId,
                ) ??
                true)) {
          _seekStarted = true;
        }
      case MpvShutdownEvent():
      case MpvQueueOverflowEvent():
        break;
    }
  }

  void _syncHwdecCurrent() {
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    final current = client.getPropertyString('hwdec-current');
    if (current != null) {
      onHwdecChanged?.call(current);
    }
  }

  void _handlePropertyEvent(MpvPropertyChangeEvent e) {
    switch (e.replyUserdata) {
      case _propTimePos:
        if (_seekAwaitingRestart) return;
        final pos = e.doubleValue;
        if (pos != null && pos.isFinite) {
          _lastPositionSeconds = pos;
          if (_positionObserved) {
            onPositionChanged?.call(pos);
          }
        }
      case _propDuration:
        final dur = e.doubleValue;
        if (dur != null && dur.isFinite && dur > 0) {
          _totalDurationSeconds = dur;
          onDurationChanged?.call(dur);
          _scheduleMediaMetadataSnapshot();
        }
      case _propPause:
        final paused = e.boolValue;
        if (paused != null) {
          onPlayingChanged?.call(!paused);
        }
      case _propCoreIdle:
        final idle = e.boolValue ?? false;
        final isPaused = _client?.getPropertyFlag('pause') ?? false;
        final suppressed =
            _suppressBufferingUntil != null &&
            DateTime.now().isBefore(_suppressBufferingUntil!);
        if (suppressed && idle) {
          onBufferingChanged?.call(false);
        } else {
          onBufferingChanged?.call(!isPaused && idle);
        }
      case _propSpeed:
        final spd = e.doubleValue;
        if (spd != null && spd.isFinite) {
          onSpeedChanged?.call(spd);
        }
      case _propAid:
      case _propSid:
      case _propTrackListCount:
        _scheduleMediaMetadataSnapshot();
      case _propHwdecCurrent:
        onHwdecChanged?.call(e.stringValue ?? '');
      case _propAudioDeviceList:
      case _propAudioDevice:
        final client = _client;
        if (client != null && !client.isDisposed && client.isInitialized) {
          final devices = client.readAudioDeviceList();
          final currentDev = client.getPropertyString('audio-device');
          onAudioDeviceListChanged?.call(devices, currentDev);
          _emitMediaMetadataSnapshot();
        }
    }
  }

  void _inspectLogForHwdecFailure(MpvLogMessageEvent event) {
    final level = event.level.toLowerCase();
    if (level != 'error' && level != 'fatal') return;
    final trimmedText = event.text.trim();
    // Android 预编译 libplacebo 未启用 LittleCMS 2 时会在起播期打印能力提示，保留为信息日志而非误报播放故障。
    final isBenignCapabilityNotice = trimmedText.toLowerCase().contains(
      'compiled without littlecms 2 support',
    );
    PlaybackLogHelper.record(
      logStore,
      'mpv-video',
      '[${event.prefix}] $trimmedText',
      isError: !isBenignCapabilityNotice,
    );

    if (!_hwdecWasEnabled || _hwdecFallbackAttempted) return;
    final msg = '${event.prefix} ${event.text}'.toLowerCase();
    final isDesktopHwdecWarn =
        desktopProfileDelegate?.isDesktopHardwareDecodeWarning(msg) ?? false;
    final isFatalHwdecError =
        level == 'fatal' &&
        (msg.contains('hwdec') ||
            isDesktopHwdecWarn ||
            msg.contains('mediacodec') ||
            msg.contains('hardware decoding'));
    final isExplicitUnrecoverable =
        msg.contains('hardware decoding failed') || isDesktopHwdecWarn;
    final isAndroidRuntimeHwdecBreak =
        _useAndroidSurfaceSession &&
        !_closingSilenced &&
        _boundAndroidWid > 0 &&
        !_hasRestartedFirstFrame &&
        !msg.contains('both surface and native_window are null') &&
        (msg.contains('acquirelatestimage failed') ||
            (msg.contains('mediacodec') &&
                (msg.contains('failed') || msg.contains('configure'))));
    if (isFatalHwdecError ||
        isExplicitUnrecoverable ||
        isAndroidRuntimeHwdecBreak) {
      _triggerSoftwareDecodeFallback();
    }
  }

  bool _hasDecodedVideoFrame() {
    if (!_useAndroidSurfaceSession || !_videoTrackEnabled) {
      return true;
    }
    final client = _client;
    if (client == null || client.isDisposed) return false;
    final pixfmt =
        client.getPropertyString('video-out-params/pixelformat') ??
        client.getPropertyString('video-params/pixelformat') ??
        '';
    final width =
        client.getPropertyInt64('video-out-params/w') ??
        client.getPropertyInt64('video-params/w') ??
        0;
    return pixfmt.isNotEmpty && width > 0;
  }

  void _handleEndFile(MpvEndFileEvent event) {
    if (_activePlaylistEntryId != null &&
        event.playlistEntryId > 0 &&
        event.playlistEntryId != _activePlaylistEntryId) {
      return;
    }
    if (onValidatePhysicalEvent != null &&
        !onValidatePhysicalEvent!(playlistEntryId: event.playlistEntryId)) {
      return;
    }
    final isSilentHwdecDrop =
        _useAndroidSurfaceSession &&
        _videoTrackEnabled &&
        event.reason == MpvEndFileReason.eof;
    if ((event.reason == MpvEndFileReason.error || isSilentHwdecDrop) &&
        _hwdecWasEnabled &&
        !_hwdecFallbackAttempted &&
        !_hasRestartedFirstFrame) {
      _triggerSoftwareDecodeFallback();
      return;
    }
    if (event.reason == MpvEndFileReason.error) {
      _loadFailed = true;
      _firstFrameWatchdogTimer?.cancel();
    }
    onEndOfFile?.call(event.reason, event.errorCode);
  }

  void _triggerSoftwareDecodeFallback() {
    final client = _client;
    if (_disposed ||
        _closingSilenced ||
        client == null ||
        client.isDisposed ||
        _hwdecFallbackAttempted ||
        _currentMediaTarget.isEmpty) {
      return;
    }
    _hwdecFallbackAttempted = true;
    _usingSoftwareFallback = true;
    _firstFrameWatchdogTimer?.cancel();
    _lastPositionSeconds = readPositionForPersistence() ?? _lastPositionSeconds;
    _waitingForReplacement = true;
    _fileLoadedForCurrentGen = false;
    _hasRestartedFirstFrame = false;
    _seekAwaitingRestart = false;
    _seekStarted = false;
    onSoftwareReload?.call();
    _applySoftwareDecodeTransition(client, reloadFile: true);
    if (_loadFailed) return;
    onHwdecChanged?.call('no');
    onNotice?.call('硬件解码受限，已保留当前进度无缝切回软件解码');
  }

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

  /// 按底部播控胶囊与视频显示矩形的重叠百分比动态抬升常规字幕（`sub-pos`），
  /// 保真模式仅在 HUD 显示期间临时启用等倍率 scale，隐藏后恢复 no 与原始位置。
  /// 原生渲染验证：no 模式忽略 sub-pos，而 scale 模式可保留显式定位。
  void setSubtitleHudLiftPercent(double liftPercent) {
    final normalized = liftPercent.isFinite
        ? liftPercent.clamp(0.0, 45.0).toDouble()
        : 0.0;
    if ((_subtitleHudLiftPercent - normalized).abs() < 0.05) return;
    _subtitleHudLiftPercent = normalized;
    final client = _client;
    if (_disposed || _closingSilenced || client == null || client.isDisposed) {
      return;
    }
    _applyCurrentSubtitleHudLift(client);
  }

  void _applyCurrentSubtitleHudLift(LibMpvClient client) {
    final subParams = MpvQualityProfile.resolveSubtitleParameters(
      _lastQualityConfig,
    );
    final liftedPrimary = (subParams.subPos - _subtitleHudLiftPercent)
        .clamp(15.0, 100.0)
        .toDouble();
    final hudAssOverride =
        _subtitleHudLiftPercent > 0.0 && subParams.assOverride == 'no'
        ? 'scale'
        : subParams.assOverride;
    // 保真模式的基线缩放为 1.0，不使用 force/yes 强制覆盖原 ASS 样式。
    // 覆写模式切换会令原生字幕解码器丢失已生效的长时 ASS 事件。
    // 仅在模式实际改变时重新绑定原轨，不新增内存轨或主动跳转播放位置。
    final setter = MpvSafePropertySetter(logStore: logStore);
    final changed =
        client.getPropertyString('sub-ass-override') != hudAssOverride;
    final sid = changed
        ? int.tryParse(client.getPropertyString('sid') ?? '')
        : null;
    final needsRebind =
        sid != null &&
        sid > 0 &&
        client.readTrackList().any(
          (track) =>
              track.id == sid &&
              track.type == MpvTrackType.subtitle &&
              const {'ass', 'ssa'}.contains(track.codec.toLowerCase()),
        );
    final applied =
        changed && setter.setString(client, 'sub-ass-override', hudAssOverride);
    setter.setDouble(client, 'sub-pos', liftedPrimary);
    if (applied && needsRebind && setter.setString(client, 'sid', 'no')) {
      if (!setter.setString(client, 'sid', '$sid')) {
        setter.setInt(client, 'sid', sid);
      }
    }
  }

  /// 应用播放/画质/字幕/着色器/音频设备实时更新（异步校验着色器路径，避免主线程同步盘检）。
  void applyLiveQualityConfig(PlaybackQualityConfig config) {
    _lastQualityConfig = config;
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    unawaited(_applyLiveQualityAsync(client, config));
  }

  Future<void> _applyLiveQualityAsync(
    LibMpvClient client,
    PlaybackQualityConfig config,
  ) async {
    final verifiedShaders = await MpvQualityProfile.filterExistingShaderPaths(
      config.activeShaderPaths,
    );
    if (_disposed ||
        _closingSilenced ||
        client.isDisposed ||
        !identical(client, _client) ||
        !identical(config, _lastQualityConfig)) {
      return;
    }
    // 校验着色器期间可能已切片或触发运行时软解回退，按当前文件最终状态下发。
    _applyLiveQualityWithAndroidSurfaceGuard(
      client,
      config: _hwdecFallbackAttempted
          ? config.copyWith(hardwareDecode: false)
          : config,
      verifiedShaders: verifiedShaders,
    );
    if (_subtitleHudLiftPercent > 0.0) {
      _applyCurrentSubtitleHudLift(client);
    }
    onApplyAudiophileSafetyChain?.call(client);
    _emitMediaMetadataSnapshot();
  }

  /// 同步播放控制与轨道操作封装（恢复播放时施加 S 型微淡入斜坡防爆音）。
  void setPlaying(bool playing) {
    final client = _client;
    if (_disposed || client == null || client.isDisposed) return;
    final wasPaused = client.getPropertyFlag('pause') ?? false;
    if (playing && wasPaused) {
      onTriggerMicroFadeIn?.call(
        client,
        targetVolume: _desiredVolume,
        isMuted: _isMuted,
      );
    }
    client.setPropertyFlag('pause', !playing);
  }

  /// 绝对时间点 Seek（命中 `demuxer-cache-state/seekable-ranges` 内存环形缓冲时返回 `true` 并抑制缓冲遮罩）。
  bool seekAbsolute(double seconds) {
    final client = activeClient;
    if (!canSeek || client == null) return false;
    final target = seconds < 0 ? 0.0 : seconds;
    final ranges = client.readDemuxerSeekableRanges();
    final cachedHit = MpvSeekableRange.isPositionCached(target, ranges);
    if (cachedHit) {
      _suppressBufferingUntil = DateTime.now().add(
        const Duration(milliseconds: 900),
      );
      onBufferingChanged?.call(false);
    } else {
      _suppressBufferingUntil = null;
    }
    _queueSeek([
      'seek',
      target.toStringAsFixed(3),
      'absolute',
      'exact',
    ], targetForReload: target);
    if (!(client.getPropertyFlag('pause') ?? false)) {
      onTriggerMicroFadeIn?.call(
        client,
        targetVolume: _desiredVolume,
        isMuted: _isMuted,
      );
    }
    return cachedHit;
  }

  void _queueSeek(List<String> command, {required double targetForReload}) {
    final client = activeClient;
    if (!canSeek || client == null) return;
    if (client.commandAsync(0, command) >= 0) {
      // 跳转后即使先收到重启事件，旧位置也不能再用于唤醒或断点。目标仅用于软解重载。
      _lastPositionSeconds = null;
      _seekTargetForReload = targetForReload;
      _seekAwaitingRestart = true;
      _seekStarted = false;
    }
  }

  void seekRelative(double deltaSeconds) {
    _queueSeek(
      ['seek', deltaSeconds.toStringAsFixed(3), 'relative'],
      targetForReload:
          (_lastPositionSeconds ?? _seekTargetForReload) + deltaSeconds,
    );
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
      client.setPropertyString(
        'vid',
        (restore != null && restore.isNotEmpty) ? restore : 'auto',
      );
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
  Future<void> _releaseNativeResources(
    Future<void> Function(FutureOr<void> Function()) clean,
  ) async {
    await _desktopTextureCreating?.future;
    final surfaceSessionId = _desktopSurfaceSessionId;
    final wasGpuNextUnderlay = _usingGpuNextUnderlay;
    if (surfaceSessionId != null &&
        surfaceSessionId > 0 &&
        desktopSurfaceBridge != null) {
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
        PlaybackLogHelper.record(
          logStore,
          'mpv-surface',
          '销毁期等待表面队列异常：$e',
          isError: true,
        );
      });
      final activeClient = _client;
      if (activeClient != null &&
          !activeClient.isDisposed &&
          activeClient.isInitialized) {
        await clean(() {
          activeClient.setPropertyString('vo', 'null');
          activeClient.setPropertyString('wid', '0');
        });
      }
      _boundAndroidWid = 0;
      _boundAndroidWidth = 0;
      _boundAndroidHeight = 0;
      _boundAndroidHdrPeak = -1;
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

    if (wasGpuNextUnderlay &&
        surfaceSessionId != null &&
        surfaceSessionId > 0 &&
        desktopSurfaceBridge != null) {
      await desktopSurfaceBridge!.disposeSession(surfaceSessionId);
    }
  }
}
