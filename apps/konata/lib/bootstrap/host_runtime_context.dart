import 'dart:async';

import 'package:engine_cloud_drives/engine_cloud_drives.dart';
import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart' show BangumiTmdbIndex, ReleaseGroups;
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'android_document_tree_gateway.dart';
import 'feature_registry.dart';
import 'host_storage_adapters.dart';

const _defaultGuangYaClientId = String.fromEnvironment(
  'KONATA_GUANGYA_LEGACY_CLIENT_ID',
  defaultValue: 'aMe-8VSlkrbQXpUR',
);

/// 全局应用运行形态提供器（Windows 桌面 / Android 手机 / Android 平板）。
final konataPlatformProvider = Provider<KonataPlatform>((ref) {
  throw UnimplementedError('konataPlatformProvider 必须由宿主启动壳覆盖注入');
});

/// 全局跨端存储根目录端口提供器。
final storageRootPortProvider = Provider<StorageRootPort>((ref) {
  throw UnimplementedError('storageRootPortProvider 必须由宿主启动壳覆盖注入');
});

/// 全局敏感凭据安全存储端口提供器。
final secureStoragePortProvider = Provider<SecureStoragePort>((ref) {
  throw UnimplementedError('secureStoragePortProvider 必须由宿主启动壳覆盖注入');
});

/// 全局只读内置资产字节读取端口提供器。
final assetDataLoaderPortProvider = Provider<AssetDataLoaderPort>((ref) {
  return const HostAssetDataLoader();
});

/// 全局统一脱敏诊断日志端口提供器。
final diagnosticLogPortProvider = Provider<DiagnosticLogPort>((ref) {
  throw UnimplementedError('diagnosticLogPortProvider 必须由宿主启动壳覆盖注入');
});

/// 全局三库物理分治总管提供器。
final databaseBundleProvider = Provider<KonataDatabaseBundle>((ref) {
  throw UnimplementedError('databaseBundleProvider 必须由宿主启动壳覆盖注入');
});

/// 全局媒体库只读查询端口提供器。
final libraryReadPortProvider = Provider<LibraryReadPort>((ref) {
  return ref.watch(databaseBundleProvider).library.createReadPort();
});

/// 全局播放进度只读查询端口提供器。
final playbackReadPortProvider = Provider<PlaybackReadPort>((ref) {
  return ref.watch(databaseBundleProvider).userState.createPlaybackReadPort();
});

/// 全局分命名空间自治配置存储器提供器。
final scopedPrefsStoreProvider = Provider<ScopedPrefsStore>((ref) {
  return ScopedPrefsStore(ref.watch(databaseBundleProvider).userState);
});

/// 全局配置只读查询端口提供器。
final prefsReadPortProvider = Provider<PrefsReadPort>((ref) {
  return ref.watch(scopedPrefsStoreProvider);
});

/// 全局低频跨包领域事件总线提供器（严禁发送高频信号）。
final domainEventBusProvider = Provider<DomainEventBus>((ref) {
  throw UnimplementedError('domainEventBusProvider 必须由宿主启动壳覆盖注入');
});

/// 全局声明式扩展点聚合器提供器。
final featureRegistryProvider = Provider<FeatureRegistry>((ref) {
  return FeatureRegistry.defaults();
});

/// 全局跨 Feature 强类型导航路由端口提供器。
final appNavigatorProvider = Provider<AppNavigator>((ref) {
  throw UnimplementedError('appNavigatorProvider 必须由宿主启动壳覆盖注入');
});

/// 全局悬浮轻提示控制器提供器（桥接至无状态管理设计系统作用域）。
final toastControllerProvider = Provider<KonataToastController>((ref) {
  final controller = KonataToastController();
  ref.onDispose(controller.dispose);
  return controller;
});

/// 全局模态路由层级注册表提供器（驱动悬浮小窗严守弹窗遮罩之下）。
final modalLayerRegistryProvider = Provider<KonataModalLayerRegistry>((ref) {
  final registry = KonataModalLayerRegistry();
  ref.onDispose(registry.dispose);
  return registry;
});

/// 仅未配置的设备预授权内置服务，已保存的空名单代表撤权。
final TypedPrefsSlice<List<String>> _cloudSubsetOriginsSlice = TypedPrefsSlice<List<String>>(
  namespace: 'engine_playback.cloud_subset_origins_v2',
  schemaVersion: 1,
  syncPolicy: SyncPolicy.deviceLocal,
  defaultValue: const <String>[defaultFontSubsetOrigin],
  decode: (json, _) {
    final raw = json['origins'];
    if (raw is! List) return const <String>[];
    return List<String>.unmodifiable(<String>[
      for (final item in raw)
        if (item is String && item.trim().isNotEmpty) item.trim(),
    ]);
  },
  encode: (origins) => <String, Object?>{'origins': origins},
);

/// 桌面外部播放器仓储延迟构建器签名（仅由 Windows 启动壳注入）。
typedef ExternalPlayerStoreBuilder = DesktopExternalPlayerStore Function(KonataDatabaseBundle databases);

/// 桌面外部播放器接力网关延迟构建器签名（仅由 Windows 启动壳注入）。
typedef DesktopRelayGatewayBuilder =
    DesktopRelayGateway Function({
      required DesktopExternalPlayerStore store,
      required LocalStreamBridgePort streamBridge,
      required MediaSourceGatewayFactoryPort gatewayFactory,
      required StorageRootPort storageRoot,
    });

/// 应用启动完成后的极薄底座与引擎装配上下文（供桌面端与移动端双入口共用）。
final class KonataBootstrapContext {
  KonataBootstrapContext._(
    this._resources, {
    required this.platform,
    required this.storageRoot,
    required this.secureStorage,
    required this.diagnosticLog,
    required this.databases,
    required this.scopedPrefs,
    required this.domainEventBus,
    required this.featureRegistry,
    required this.filePicker,
    required this.backupFilePort,
    required this.urlOpener,
    required this.httpClient,
    required this.webDavPool,
    required this.cloudDriveSessions,
    required this.cloudTransport,
    this.cloudClientId = _defaultGuangYaClientId,
    required this.gatewayFactory,
    required this.streamBridge,
    required this.subtitleDirectoryIndex,
    required this.warmupService,
    required this.photosStorage,
    required this.artworkCache,
    required this.playbackEngine,
    required this.audiophileCoordinator,
    required this.hostWindow,
    required this.cloudSubsetCoordinator,
    this.desktopSurfaceBridge,
    this.desktopRelayGateway,
    this.externalPlayerStore,
    this.desktopProfileDelegate,
    this.legacyCodePageDecoder,
    this.androidSurfacePort,
    this.androidAudioRoutePort,
    this.androidMediaSessionPort,
    this.androidAudioFocusPort,
    this.androidPipPort,
    this.mediaStorePublisher,
    this.pickExecutableFile,
    this.pickShaderFiles,
    this.autoStartDetailWarmupAndBackfill = true,
    this.autoStartOngoingWorksSync = true,
    this.customScanStreamOpener,
  });

  /// 当前宿主运行平台。
  final KonataPlatform platform;

  /// 存储根目录端口。
  final StorageRootPort storageRoot;

  /// 敏感凭据安全存储端口。
  final SecureStoragePort secureStorage;

  /// 统一脱敏诊断日志端口。
  final DiagnosticLogPort diagnosticLog;

  /// 三库物理分治生命周期总管（缓存库冷启动保持惰性未打开）。
  final KonataDatabaseBundle databases;

  /// 分命名空间自治配置存储器。
  final ScopedPrefsStore scopedPrefs;

  /// 低频领域事件总线。
  final DomainEventBus domainEventBus;

  /// 声明式扩展点注册表。
  final FeatureRegistry featureRegistry;

  /// 跨端系统文件与目录选择器端口。
  final FilePickerPort filePicker;

  /// 跨端备份与诊断报告文件存取端口。
  final BackupFilePort backupFilePort;

  /// 跨端外部链接打开端口。
  final UrlOpenerPort urlOpener;

  /// 统一网络客户端实例。
  final KonataHttpClientPort httpClient;

  /// 共享 WebDAV 连接池。
  final WebDavConnectionPool webDavPool;

  /// 宿主共享的本机云盘账号会话中心。
  final GuangYaSessionRegistry cloudDriveSessions;

  /// 云盘 API 连接池的宿主生命周期。
  final GuangYaHttpTransport cloudTransport;

  /// 获准用于既有协议的应用客户端配置；默认空值禁用真实登录。
  final String cloudClientId;

  /// 只读媒体源网关工厂。
  final MediaSourceGatewayFactory gatewayFactory;

  /// 本地安全回环流网桥。
  final LocalStreamBridge streamBridge;

  /// 同级字幕目录预热索引。
  final SubtitleDirectoryIndex subtitleDirectoryIndex;

  /// 详情页同级字幕与连接池静默预热服务。
  final WorkDetailWarmupService warmupService;

  /// 分作品目录图片存储管理器。
  final PhotosStorage photosStorage;

  /// 有界图片磁盘与内存缓存。
  final ArtworkDiskCache artworkCache;

  /// 统一四维代数播放协调内核。
  final UnifiedPlaybackEngine playbackEngine;

  /// 发烧音频安全链协调器。
  final AudiophileSafetyCoordinator audiophileCoordinator;

  /// 宿主窗口全屏与置顶控制端口。
  final PlaybackHostWindowPort hostWindow;

  /// 云端字幕字体子集化按域协调器（持久化逐 Origin 授权）。
  final CloudSubsetCoordinator cloudSubsetCoordinator;

  /// 桌面端 D3D11 视频纹理共享桥接器（仅 Windows 注入）。
  final KonataVideoTextureBridge? desktopSurfaceBridge;

  /// 桌面端外部播放器接力网关（仅 Windows 注入）。
  final DesktopRelayGateway? desktopRelayGateway;

  /// 桌面端外部播放器持久化配置仓储（仅 Windows 注入）。
  final DesktopExternalPlayerStore? externalPlayerStore;

  /// 桌面端 `libmpv` 专属驱动与独占音频委托（仅 Windows 注入）。
  final MpvPlatformProfileDelegate? desktopProfileDelegate;

  /// 桌面端传统代码页字幕字节解码器（仅 Windows 注入）。
  final LegacyCodePageDecoder? legacyCodePageDecoder;

  /// 移动端底层视频表面控制器（仅 Android 注入）。
  final AndroidVideoSurfacePort? androidSurfacePort;

  /// 移动端音频路由与 USB DAC 直通协商端口（仅 Android 注入）。
  final AndroidAudioRoutePort? androidAudioRoutePort;

  /// 移动端系统通知栏媒体会话桥接器（仅 Android 注入）。
  final AndroidMediaSessionPort? androidMediaSessionPort;

  /// 移动端原生音频焦点管理端口（仅 Android 注入）。
  final AndroidAudioFocusPort? androidAudioFocusPort;

  /// 移动端原生画中画状态同步与控制端口（仅 Android 注入）。
  final AndroidPipPort? androidPipPort;

  /// 移动端相册发布端口（仅 Android 注入）。
  final MediaStorePublisherPort? mediaStorePublisher;

  /// 桌面端外部播放器可执行文件选择器回调（仅 Windows 注入）。
  final Future<String?> Function({String? dialogTitle})? pickExecutableFile;

  /// 跨端自定义渲染着色器脚本批量选择回调。
  final Future<List<HostPickedFile>> Function()? pickShaderFiles;

  /// 进入详情页后是否自动触发静默预热与正片缺失剧照抽帧补图。
  final bool autoStartDetailWarmupAndBackfill;

  /// 是否启用媒体源模块在启动及切回前台时的自动巡检。
  final bool autoStartOngoingWorksSync;

  /// 可选自定义扫图原图流读取器（供离线端到端集成测试注入）。
  final Object? customScanStreamOpener;

  final _HostResourceLifetime _resources;

  /// 并发退出与初始化失败共用同一资源释放顺序。
  Future<void> dispose() => _resources.dispose();

  /// 系统退出请求仍可被其他观察者取消，只关闭可重新创建的字幕缓存会话。
  Future<void> closeCloudSubsetSession() async {
    try {
      await _releaseCloudSubset(cloudSubsetCoordinator);
    } catch (error) {
      diagnosticLog.logEvent(
        subsystem: DiagnosticSubsystem.app,
        code: 'CLOUD_SUBSET_CACHE_CLOSE_FAILED',
        message: '本次字幕缓存清理未完成，下次启动时重试',
        severity: DiagnosticSeverity.warn,
        context: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  static Future<void> _releaseCloudSubset(CloudSubsetCoordinator coordinator) async {
    try {
      coordinator.cancelAllCloudSubsetTasks();
    } finally {
      await coordinator.cloudClient.disposeSessionCache();
    }
  }

  /// 生成顶层依赖注入覆写列表（将宿主底座、引擎与全部已注册业务模块装配至根容器）。
  List<Override> toProviderOverrides({
    required AppNavigator navigator,
    ValueChanged<ThemeMode>? onThemeModeChanged,
    ValueChanged<bool>? onAmbientBackdropChanged,
    ValueChanged<KonataWindowMaterial>? onWindowMaterialChanged,
  }) {
    final wiring = FeatureRuntimeWiring(
      platform: platform,
      databases: databases,
      storageRoot: storageRoot,
      secureStorage: secureStorage,
      diagnosticLog: diagnosticLog,
      scopedPrefs: scopedPrefs,
      domainEventBus: domainEventBus,
      featureRegistry: featureRegistry,
      listCloudAccountLocations: () async => [
        for (final account in await cloudDriveSessions.credentials.listAccounts())
          (
            location: Uri(scheme: 'guangyapan', host: account).toString(),
            maskedPhone: await cloudDriveSessions.credentials.readMaskedPhone(account),
          ),
      ],
      removeCloudAccountLocation: (location) async {
        final uri = Uri.parse(location);
        if (uri.scheme != 'guangyapan' || uri.host.isEmpty) {
          throw ArgumentError('无效的云盘账号地址');
        }
        await cloudDriveSessions.signOut(uri.host);
      },
      createCloudSignIn: cloudClientId.trim().isEmpty
          ? null
          : (expectedLocation) => GuangYaAccountSignIn(
              sessions: cloudDriveSessions,
              clientId: cloudClientId.trim(),
              expectedLocation: expectedLocation,
            ),
      navigator: navigator,
      filePicker: filePicker,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      httpClient: httpClient,
      webDavPool: webDavPool,
      gatewayFactory: gatewayFactory,
      streamBridge: streamBridge,
      subtitleDirectoryIndex: subtitleDirectoryIndex,
      warmupService: warmupService,
      photosStorage: photosStorage,
      artworkCache: artworkCache,
      playbackEngine: playbackEngine,
      audiophileCoordinator: audiophileCoordinator,
      hostWindow: hostWindow,
      desktopSurfaceBridge: desktopSurfaceBridge,
      desktopRelayGateway: desktopRelayGateway,
      externalPlayerStore: externalPlayerStore,
      desktopProfileDelegate: desktopProfileDelegate,
      legacyCodePageDecoder: legacyCodePageDecoder,
      cloudSubsetCoordinator: cloudSubsetCoordinator,
      androidSurfacePort: androidSurfacePort,
      androidMediaSessionPort: androidMediaSessionPort,
      mediaStorePublisher: mediaStorePublisher,
      pickExecutableFile: pickExecutableFile,
      pickShaderFiles: pickShaderFiles,
      autoStartDetailWarmupAndBackfill: autoStartDetailWarmupAndBackfill,
      autoStartOngoingWorksSync: autoStartOngoingWorksSync,
      customScanStreamOpener: customScanStreamOpener,
      onThemeModeChanged: onThemeModeChanged,
      onAmbientBackdropChanged: onAmbientBackdropChanged,
      onWindowMaterialChanged: onWindowMaterialChanged,
    );
    return <Override>[
      konataPlatformProvider.overrideWithValue(platform),
      storageRootPortProvider.overrideWithValue(storageRoot),
      secureStoragePortProvider.overrideWithValue(secureStorage),
      diagnosticLogPortProvider.overrideWithValue(diagnosticLog),
      databaseBundleProvider.overrideWithValue(databases),
      scopedPrefsStoreProvider.overrideWithValue(scopedPrefs),
      domainEventBusProvider.overrideWithValue(domainEventBus),
      featureRegistryProvider.overrideWithValue(featureRegistry),
      appNavigatorProvider.overrideWithValue(navigator),
      ...buildFeatureProviderOverrides(wiring),
    ];
  }

  /// 统一初始化三库（缓存库惰性不打开）、启动预加载网络凭据、配置切片、核心引擎、事件总线与诊断日志。
  /// 从调用起接管可释放的注入资源；任何阶段失败均回收已取得资源。
  static Future<KonataBootstrapContext> initialize({
    required KonataPlatform platform,
    required StorageRootPort storageRoot,
    required SecureStoragePort secureStorage,
    FeatureRegistry? featureRegistry,
    FilePickerPort? filePicker,
    BackupFilePort? backupFilePort,
    UrlOpenerPort? urlOpener,
    KonataHttpClientPort? httpClient,
    GuangYaRequest? cloudDriveRequest,
    String cloudClientId = _defaultGuangYaClientId,
    PlaybackHostWindowPort? hostWindow,
    KonataVideoTextureBridge? desktopSurfaceBridge,
    DesktopExternalPlayerStore? externalPlayerStore,
    ExternalPlayerStoreBuilder? externalPlayerStoreBuilder,
    DesktopRelayGateway? desktopRelayGateway,
    DesktopRelayGatewayBuilder? desktopRelayGatewayBuilder,
    MpvPlatformProfileDelegate? desktopProfileDelegate,
    LegacyCodePageDecoder? legacyCodePageDecoder,
    CloudSubsetCoordinator? cloudSubsetCoordinator,
    AndroidVideoSurfacePort? androidSurfacePort,
    AndroidAudioRoutePort? androidAudioRoutePort,
    AndroidMediaSessionPort? androidMediaSessionPort,
    AndroidAudioFocusPort? androidAudioFocusPort,
    AndroidPipPort? androidPipPort,
    MediaStorePublisherPort? mediaStorePublisher,
    Future<String?> Function({String? dialogTitle})? pickExecutableFile,
    Future<List<HostPickedFile>> Function()? pickShaderFiles,
    bool useInMemoryDatabases = false,
    bool autoStartDetailWarmupAndBackfill = true,
    bool autoStartOngoingWorksSync = true,
    Object? customScanStreamOpener,
  }) async {
    final diagnosticLog = DiagnosticLogStore();
    final resources = _HostResourceLifetime(diagnosticLog);
    try {
      if (desktopSurfaceBridge != null) {
        resources.acquire(_HostResource.desktopSurface, desktopSurfaceBridge.dispose);
      }
      if (androidSurfacePort != null) {
        resources.acquire(_HostResource.androidSurface, androidSurfacePort.dispose);
      }
      if (androidAudioRoutePort != null) {
        resources.acquire(_HostResource.androidAudioRoute, androidAudioRoutePort.dispose);
      }
      if (androidMediaSessionPort != null) {
        resources.acquire(_HostResource.androidMediaSession, androidMediaSessionPort.dispose);
      }
      if (androidAudioFocusPort != null) {
        resources.acquire(_HostResource.androidAudioFocus, androidAudioFocusPort.dispose);
      }
      if (androidPipPort != null) {
        resources.acquire(_HostResource.androidPip, androidPipPort.unbindCallbacks);
      }
      if (httpClient != null) {
        resources.acquire(_HostResource.httpClient, httpClient.close);
      }
      if (cloudSubsetCoordinator != null) {
        resources.acquire(_HostResource.cloudSubset, () => _releaseCloudSubset(cloudSubsetCoordinator));
      }
      const assetLoader = HostAssetDataLoader();
      PlaybackTableAssets.configure(assetLoader);
      ReleaseGroups.configure(assetLoader);
      configureFeatureDataAssets(assetLoader);
      await BangumiTmdbIndex.loadBundled(assetLoader);
      final databases = useInMemoryDatabases
          ? KonataDatabaseBundle.openInMemory()
          : await KonataDatabaseBundle.openFromStorageRoot(storageRoot);
      resources.acquire(_HostResource.databases, databases.close);
      if (!useInMemoryDatabases) unawaited(AutomaticLibraryBackup.onStartup(databases, diagnosticLog));
      final scopedPrefs = ScopedPrefsStore(databases.userState);
      final eventBus = InMemoryDomainEventBus();
      resources.acquire(_HostResource.eventBus, eventBus.dispose);
      final rootPath = await storageRoot.resolveAppRootPath();

      final resolvedHttpClient =
          httpClient ?? KonataHttpClient(config: const KonataNetworkConfig(), diagnosticLog: diagnosticLog);
      if (httpClient == null) {
        resources.acquire(_HostResource.httpClient, resolvedHttpClient.close);
      }
      // 启动阶段立即预加载已保存的 TMDB/Fanart 密钥、代理与镜像，避免重启后未点设置页即扫库失败。
      await preloadFeatureRuntimeSettings(
        scopedPrefs: scopedPrefs,
        secureStorage: secureStorage,
        httpClient: resolvedHttpClient,
        diagnosticLog: diagnosticLog,
      );

      final registry =
          featureRegistry ??
          FeatureRegistry.forRuntime(databases: databases, scopedPrefs: scopedPrefs, httpClient: resolvedHttpClient);
      final credentialStore = SourceCredentialStore(storage: secureStorage);
      final webDavPool = WebDavConnectionPool();
      resources.acquire(_HostResource.webDavPool, webDavPool.dispose);
      final cloudTransport = GuangYaHttpTransport(
        configureProxy: configureCustomProxy,
        config: () => resolvedHttpClient.config,
      );
      resources.acquire(_HostResource.cloudTransport, cloudTransport.close);
      final cloudDriveSessions = GuangYaSessionRegistry(
        credentials: GuangYaCredentialStore(secureStorage),
        request: cloudDriveRequest ?? cloudTransport.request,
        createHttpClient: cloudTransport.createClient,
      );
      resources.acquire(_HostResource.cloudSessions, cloudDriveSessions.close);
      final gatewayFactory = MediaSourceGatewayFactory(
        credentialStore: credentialStore,
        currentSource: (id) => databases.library.mediaSources.findById(id)?.toReadView(),
        webDavPool: webDavPool,
        documentTreeGatewayBuilder: platform == KonataPlatform.windows
            ? null
            : (tree) => AndroidDocumentTreeGateway.open(tree, diagnosticLog: diagnosticLog),
        cloudDriveProviders: [cloudDriveSessions.contribution],
      );
      final streamBridge = LocalStreamBridge(storageRoot: storageRoot);
      resources.acquire(_HostResource.streamBridge, streamBridge.close);
      final subtitleDirectoryIndex = SubtitleDirectoryIndex();
      final warmupService = WorkDetailWarmupService(
        gatewayFactory: gatewayFactory,
        directoryIndex: subtitleDirectoryIndex,
      );
      final photosStorage = PhotosStorage(
        storageRoot: storageRoot,
        onEvictImageFile: (file) async {
          try {
            await FileImage(file).evict();
          } catch (_) {
            // 图像绑定未初始化时静默忽略内存驱逐。
          }
        },
      );
      final artworkCache = ArtworkDiskCache(photosStorage: photosStorage);
      final playbackEngine = UnifiedPlaybackEngine();
      final audiophileCoordinator = AudiophileSafetyCoordinator(
        engine: playbackEngine,
        logStore: diagnosticLog,
        androidRouteBridge: androidAudioRoutePort,
        isWindowsOverride: platform == KonataPlatform.windows,
        isAndroidOverride: platform != KonataPlatform.windows,
      );

      resources.acquire(_HostResource.audiophile, audiophileCoordinator.dispose);

      final resolvedExternalStore = externalPlayerStore ?? externalPlayerStoreBuilder?.call(databases);
      final resolvedRelayGateway =
          desktopRelayGateway ??
          (resolvedExternalStore == null || desktopRelayGatewayBuilder == null
              ? null
              : desktopRelayGatewayBuilder(
                  store: resolvedExternalStore,
                  streamBridge: streamBridge,
                  gatewayFactory: gatewayFactory,
                  storageRoot: storageRoot,
                ));

      final resolvedCloudSubset =
          cloudSubsetCoordinator ??
          CloudSubsetCoordinator(
            playbackEngine: playbackEngine,
            cloudClient: FontInAssCloudClient(
              authorizationStore: CloudSubsetAuthorizationStore(
                onLoad: () async => scopedPrefs.readDeviceLocalSnapshot(_cloudSubsetOriginsSlice).value,
                onPersist: (originKeys) async {
                  scopedPrefs.write(_cloudSubsetOriginsSlice, originKeys);
                },
              ),
              storageRoot: storageRoot,
            ),
          );

      if (cloudSubsetCoordinator == null) {
        resources.acquire(_HostResource.cloudSubset, () => _releaseCloudSubset(resolvedCloudSubset));
      }
      await resolvedCloudSubset.cloudClient.initializeSessionCache();
      const defaultPicker = HostFilePickerAdapter();

      diagnosticLog.registerSnapshotContributor(
        'bootstrap',
        () => DiagnosticSnapshotSection(
          id: 'bootstrap',
          title: '底座启动态',
          entries: <String, String>{
            'platform': platform.name,
            'rootPath': rootPath,
            'cacheDbOpen': databases.isCacheOpen.toString(),
            'registeredFeatures': registry.manifests.length.toString(),
            'desktopRelayWired': (resolvedRelayGateway != null).toString(),
          },
        ),
      );
      diagnosticLog.logEvent(
        subsystem: DiagnosticSubsystem.app,
        code: 'APP_BOOTSTRAP_READY',
        message: 'Konata v3 底座、引擎与全部业务模块初始化完成',
        source: 'apps/konata/lib/bootstrap/host_runtime_context.dart:initialize',
        context: <String, Object?>{
          'platform': platform.name,
          'cacheDbOpen': databases.isCacheOpen,
          'featureCount': registry.manifests.length,
        },
      );

      return KonataBootstrapContext._(
        resources,
        platform: platform,
        storageRoot: storageRoot,
        secureStorage: secureStorage,
        diagnosticLog: diagnosticLog,
        databases: databases,
        scopedPrefs: scopedPrefs,
        domainEventBus: eventBus,
        featureRegistry: registry,
        filePicker: filePicker ?? defaultPicker,
        backupFilePort: backupFilePort ?? defaultPicker,
        urlOpener: urlOpener ?? const HostUrlOpenerAdapter(),
        httpClient: resolvedHttpClient,
        webDavPool: webDavPool,
        cloudDriveSessions: cloudDriveSessions,
        cloudTransport: cloudTransport,
        cloudClientId: cloudClientId,
        gatewayFactory: gatewayFactory,
        streamBridge: streamBridge,
        subtitleDirectoryIndex: subtitleDirectoryIndex,
        warmupService: warmupService,
        photosStorage: photosStorage,
        artworkCache: artworkCache,
        playbackEngine: playbackEngine,
        audiophileCoordinator: audiophileCoordinator,
        hostWindow: hostWindow ?? const NoopPlaybackHostWindowPort(),
        cloudSubsetCoordinator: resolvedCloudSubset,
        desktopSurfaceBridge: desktopSurfaceBridge,
        desktopRelayGateway: resolvedRelayGateway,
        externalPlayerStore: resolvedExternalStore,
        desktopProfileDelegate: desktopProfileDelegate,
        legacyCodePageDecoder: legacyCodePageDecoder,
        androidSurfacePort: androidSurfacePort,
        androidAudioRoutePort: androidAudioRoutePort,
        androidMediaSessionPort: androidMediaSessionPort,
        androidAudioFocusPort: androidAudioFocusPort,
        androidPipPort: androidPipPort,
        mediaStorePublisher: mediaStorePublisher,
        pickExecutableFile: pickExecutableFile,
        pickShaderFiles: pickShaderFiles,
        autoStartDetailWarmupAndBackfill: autoStartDetailWarmupAndBackfill,
        autoStartOngoingWorksSync: autoStartOngoingWorksSync,
        customScanStreamOpener: customScanStreamOpener,
      );
    } catch (_) {
      try {
        await resources.dispose();
      } catch (_) {
        // 释放失败已逐项记录；启动失败必须保留最初的异常与堆栈。
      }
      rethrow;
    }
  }
}

/// 依赖方先释放，数据库最后关闭；部分初始化只释放实际取得的资源。
enum _HostResource {
  cloudSubset,
  audiophile,
  desktopSurface,
  androidSurface,
  androidAudioRoute,
  androidMediaSession,
  androidAudioFocus,
  androidPip,
  httpClient,
  streamBridge,
  webDavPool,
  cloudSessions,
  cloudTransport,
  eventBus,
  databases,
}

final class _HostResourceLifetime {
  _HostResourceLifetime(this._log);

  final DiagnosticLogPort _log;
  final _actions = <_HostResource, FutureOr<void> Function()>{};
  Future<void>? _disposeFuture;

  void acquire(_HostResource resource, FutureOr<void> Function() release) {
    if (_disposeFuture != null || _actions.containsKey(resource)) {
      throw StateError('宿主资源所有权重复或已关闭');
    }
    _actions[resource] = release;
  }

  Future<void> dispose() => _disposeFuture ??= Future<void>.microtask(_releaseResources);

  Future<void> _releaseResources() async {
    Object? firstError;
    StackTrace? firstStack;
    for (final resource in _HostResource.values) {
      final action = _actions.remove(resource);
      if (action == null) continue;
      try {
        await action();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
        try {
          _log.logEvent(
            subsystem: DiagnosticSubsystem.app,
            code: 'HOST_RESOURCE_RELEASE_FAILED',
            message: '宿主资源释放失败，继续释放其他资源',
            severity: DiagnosticSeverity.error,
            context: {'resource': resource.name, 'errorType': error.runtimeType.toString()},
          );
        } catch (_) {
          // 日志异常不得打断剩余资源释放。
        }
      }
    }
    final error = firstError;
    if (error != null) Error.throwWithStackTrace(error, firstStack!);
  }
}
