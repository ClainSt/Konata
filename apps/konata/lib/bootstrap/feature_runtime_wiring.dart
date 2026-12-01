import 'dart:async';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:feature_history/feature_history.dart';
import 'package:feature_library/feature_library.dart';
import 'package:feature_lyrics/feature_lyrics.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:feature_sources/feature_sources.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'feature_manifest_registry.dart';
import 'host_legacy_cue_reader.dart';
import 'host_storage_adapters.dart';
import 'host_work_manage_dialogs.dart';

/// 从当前物理记录与媒体源身份读取音频历史封面，不信任旧来源缓存。
Future<Uint8List?> readHistoryCdArtwork({
  required KonataDatabaseBundle databases,
  required PhotosStorage photosStorage,
  required WorkId owner,
  required MediaVariantRecord snapshot,
}) async {
  String? currentKey() {
    final variant = databases.library.mediaVariants.findById(snapshot.id);
    if (variant == null ||
        variant.workId != owner ||
        variant.workId != snapshot.workId ||
        variant.sourceId != snapshot.sourceId ||
        variant.relativePath != snapshot.relativePath ||
        variant.remoteFileId != snapshot.remoteFileId ||
        variant.fileSize != snapshot.fileSize ||
        variant.assetKind != AssetKind.cdAlbum) {
      return null;
    }
    final source = databases.library.mediaSources.findById(variant.sourceId);
    if (source == null) return null;
    return CdArtworkCacheKeys.track(
      source: source.toReadView(),
      variant: variant,
    );
  }

  final key = currentKey();
  if (key == null) return null;
  final bytes = await photosStorage.readArtwork(
    workId: owner.value,
    subfolder: PhotoSubfolder.thumbnails,
    cacheKey: key,
  );
  return currentKey() == key ? bytes : null;
}

/// 仅专用验收车道允许注入公开 Bangumi 应用编号，正式构建不启用本机密钥配置。
String? resolveBangumiOAuthDevelopmentClientId({
  String lane = const String.fromEnvironment('KONATA_LANE'),
  String clientId = const String.fromEnvironment(
    'KONATA_BANGUMI_OAUTH_DEV_CLIENT_ID',
  ),
}) {
  if (lane != 'bangumi_oauth_host') return null;
  final id = clientId.trim();
  return id.isEmpty ? null : id;
}

/// 注册媒体库词表入口，保留首次排序时的延迟读取。
void configureFeatureDataAssets(AssetDataLoaderPort loader) {
  ChinesePinyinCollator.configure(loader);
}

/// 宿主向业务模块装配层传递的运行时底座与引擎句柄集合。
///
/// 宿主只为已注册功能接入运行时依赖。
final class FeatureRuntimeWiring {
  /// 创建业务模块装配句柄集合。
  const FeatureRuntimeWiring({
    required this.platform,
    required this.databases,
    required this.storageRoot,
    required this.secureStorage,
    required this.diagnosticLog,
    required this.scopedPrefs,
    required this.domainEventBus,
    required this.featureRegistry,
    required this.navigator,
    required this.filePicker,
    required this.backupFilePort,
    required this.urlOpener,
    required this.httpClient,
    required this.webDavPool,
    required this.gatewayFactory,
    required this.streamBridge,
    required this.subtitleDirectoryIndex,
    required this.warmupService,
    required this.photosStorage,
    required this.artworkCache,
    required this.playbackEngine,
    required this.audiophileCoordinator,
    required this.hostWindow,
    required this.autoStartDetailWarmupAndBackfill,
    required this.autoStartOngoingWorksSync,
    this.listCloudAccountLocations,
    this.removeCloudAccountLocation,
    this.createCloudSignIn,
    this.desktopSurfaceBridge,
    this.desktopRelayGateway,
    this.externalPlayerStore,
    this.desktopProfileDelegate,
    this.legacyCodePageDecoder,
    this.cloudSubsetCoordinator,
    this.androidSurfacePort,
    this.androidMediaSessionPort,
    this.mediaStorePublisher,
    this.customScanStreamOpener,
    this.pickExecutableFile,
    this.pickShaderFiles,
    this.onThemeModeChanged,
    this.onAmbientBackdropChanged,
    this.onWindowMaterialChanged,
    this.onAudioSeekRequested,
  });

  /// 当前运行平台形态。
  final KonataPlatform platform;

  /// 本机已授权云盘的无凭据根地址入口。
  final Future<List<({String location, String? maskedPhone})>> Function()?
  listCloudAccountLocations;

  /// 清除指定账号的本机授权，不删除媒体源及索引。
  final Future<void> Function(String location)? removeCloudAccountLocation;

  /// 可选已配置客户端的用户主动授权事务。
  final CloudAccountSignInPort Function(String? expectedLocation)?
  createCloudSignIn;

  /// 三库物理分治数据库总管。
  final KonataDatabaseBundle databases;

  /// 跨端存储根目录端口。
  final StorageRootPort storageRoot;

  /// 敏感凭据安全存储端口。
  final SecureStoragePort secureStorage;

  /// 脱敏结构化诊断日志端口。
  final DiagnosticLogPort diagnosticLog;

  /// 分命名空间自治配置存储器。
  final ScopedPrefsStore scopedPrefs;

  /// 低频领域事件总线。
  final DomainEventBus domainEventBus;

  /// 声明式扩展点注册表。
  final FeatureRegistry featureRegistry;

  /// 强类型跨模块导航路由端口。
  final AppNavigator navigator;

  /// 系统文件与目录选择器端口。
  final FilePickerPort filePicker;

  /// 备份与诊断报告文件存取端口。
  final BackupFilePort backupFilePort;

  /// 外部链接打开端口。
  final UrlOpenerPort urlOpener;

  /// 统一网络客户端端口。
  final KonataHttpClientPort httpClient;

  /// 共享 WebDAV 连接池。
  final WebDavConnectionPool webDavPool;

  /// 只读媒体源网关工厂。
  final MediaSourceGatewayFactory gatewayFactory;

  /// 本地安全回环流网桥。
  final LocalStreamBridge streamBridge;

  /// 同级字幕目录预热索引。
  final SubtitleDirectoryIndex subtitleDirectoryIndex;

  /// 详情页静默预热服务。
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

  /// 进入详情页后是否自动触发静默预热与正片补图。
  final bool autoStartDetailWarmupAndBackfill;

  /// 是否启用媒体源的后台连载巡检。
  final bool autoStartOngoingWorksSync;

  /// 桌面端 D3D11 视频纹理共享桥接器（仅 Windows 注入）。
  final KonataVideoTextureBridge? desktopSurfaceBridge;

  /// 桌面端外部播放器接力网关（仅 Windows 注入）。
  final DesktopRelayGateway? desktopRelayGateway;

  /// 桌面端外部播放器持久化配置仓储（仅 Windows 注入）。
  final DesktopExternalPlayerStore? externalPlayerStore;

  /// 桌面端 `libmpv` 专属驱动与独占音频策略委托（仅 Windows 注入）。
  final MpvPlatformProfileDelegate? desktopProfileDelegate;

  /// 桌面端传统代码页字幕字节解码回调（仅 Windows 注入）。
  final LegacyCodePageDecoder? legacyCodePageDecoder;

  /// 跨端按域隔离的云端字幕字体子集化协调器。
  final CloudSubsetCoordinator? cloudSubsetCoordinator;

  /// 移动端底层视频表面控制器（仅 Android 注入）。
  final AndroidVideoSurfacePort? androidSurfacePort;

  /// 移动端系统通知栏媒体会话桥接器（仅 Android 注入）。
  final AndroidMediaSessionPort? androidMediaSessionPort;

  /// 移动端相册发布端口（仅 Android 注入）。
  final MediaStorePublisherPort? mediaStorePublisher;

  /// 可选自定义扫图原图流读取器（供离线端到端集成测试注入）。
  final Object? customScanStreamOpener;

  /// 可选桌面外部播放器可执行文件选择回调。
  final Future<String?> Function({String? dialogTitle})? pickExecutableFile;

  /// 可选自定义渲染着色器脚本多选回调。
  final Future<List<HostPickedFile>> Function()? pickShaderFiles;

  /// 主题模式变更通知宿主根壳回调。
  final ValueChanged<ThemeMode>? onThemeModeChanged;

  /// 流光氛围背景开关变更回调。
  final ValueChanged<bool>? onAmbientBackdropChanged;

  /// Windows 桌面窗口 DWM 材质变更回调。
  final ValueChanged<KonataWindowMaterial>? onWindowMaterialChanged;

  /// 歌词点选跳转回传至音频播放控制器的桥接回调。
  final void Function(double targetSeconds, {bool resumePlayback})?
  onAudioSeekRequested;
}

/// 启动阶段预加载已保存的 TMDB / Fanart 密钥、代理模式与备用镜像至全局网络客户端。
///
/// 确保应用冷启动后无需先打开设置页即可直接执行刮削、补图与追番巡检。
Future<KonataNetworkConfig> preloadFeatureRuntimeSettings({
  required ScopedPrefsStore scopedPrefs,
  required SecureStoragePort secureStorage,
  required KonataHttpClientPort httpClient,
  DiagnosticLogPort? diagnosticLog,
}) async {
  final repo = SettingsNetworkRepository(
    scopedPrefs: scopedPrefs,
    secureStorage: secureStorage,
  );
  try {
    final config = await repo.load(
      onCredentialReadFailure: (key, error, stack) {
        // 启动时单个密钥不可读不影响健康凭据和非敏感网络参数。
        // 安全存储异常正文可能包含凭据，只记录异常类型与槽位。
        diagnosticLog?.logError(
          subsystem: DiagnosticSubsystem.network,
          code: 'STARTUP_NETWORK_CREDENTIAL_READ_FAILED',
          message: '启动时无法读取单项网络密钥，请在设置中恢复',
          error: StateError(error.runtimeType.toString()),
          stackTrace: stack,
          severity: DiagnosticSeverity.warn,
          source: 'preloadFeatureRuntimeSettings',
          context: {'credentialSlot': key},
        );
      },
    );
    httpClient.updateConfig(config);
    return config;
  } catch (error, stackTrace) {
    diagnosticLog?.logError(
      subsystem: DiagnosticSubsystem.network,
      code: 'STARTUP_NETWORK_PRELOAD_FAILED',
      message: '启动预加载网络与元数据凭据配置失败，已保持默认网络参数',
      error: error,
      stackTrace: stackTrace,
      severity: DiagnosticSeverity.warn,
      source:
          'apps/konata/lib/bootstrap/feature_registry.dart:preloadFeatureRuntimeSettings',
    );
    return httpClient.config;
  }
}

/// 宿主壳层共享外观状态值对象（严格隔绝 `feature_settings` 内部类型，供 `app_bootstrap.dart` 使用）。
final class HostAppearanceState {
  /// 创建宿主外观状态快照。
  const HostAppearanceState({
    this.themeMode = ThemeMode.dark,
    this.ambientBackdropEnabled = false,
    this.windowMaterial = KonataWindowMaterial.acrylic,
  });

  /// 当前应用主题模式。
  final ThemeMode themeMode;

  /// 是否启用流光氛围画布。
  final bool ambientBackdropEnabled;

  /// Windows 原生 DWM 窗口材质。
  final KonataWindowMaterial windowMaterial;

  /// 复制并修改部分外观状态字段。
  HostAppearanceState copyWith({
    ThemeMode? themeMode,
    bool? ambientBackdropEnabled,
    KonataWindowMaterial? windowMaterial,
  }) {
    return HostAppearanceState(
      themeMode: themeMode ?? this.themeMode,
      ambientBackdropEnabled:
          ambientBackdropEnabled ?? this.ambientBackdropEnabled,
      windowMaterial: windowMaterial ?? this.windowMaterial,
    );
  }
}

/// 统一经由 `feature_settings` 完整外观切片读取初始外观与桌面材质偏好（严禁在宿主重复定义不全切片）。
HostAppearanceState readInitialAppearancePrefs(ScopedPrefsStore scopedPrefs) {
  final prefs = SettingsAppearanceRepository(scopedPrefs).read();
  return HostAppearanceState(
    themeMode: prefs.themeMode,
    ambientBackdropEnabled: prefs.ambientBackdropEnabled,
    windowMaterial: prefs.windowMaterial,
  );
}

/// 统一经由 `feature_settings` 完整外观切片持久化外观与桌面材质偏好，避免主题切换覆盖其他字段。
void saveAppearancePrefs(
  ScopedPrefsStore scopedPrefs,
  HostAppearanceState state,
) {
  SettingsAppearanceRepository(scopedPrefs).save(
    SettingsAppearancePrefs(
      themeMode: state.themeMode,
      ambientBackdropEnabled: state.ambientBackdropEnabled,
      windowMaterial: state.windowMaterial,
    ),
  );
}

/// 按当前注册清单构造全部业务模块的 Riverpod 依赖注入覆写列表。
List<Override> buildFeatureProviderOverrides(FeatureRuntimeWiring wiring) {
  final registry = wiring.featureRegistry;
  final platform = wiring.platform;
  final artworkLoader = createArtworkByteLoader(
    httpClient: wiring.httpClient,
    artworkCache: wiring.artworkCache,
  );
  final detailTabs = registry.detailTabsFor(platform);
  final detailActions = registry.detailActionsFor(platform);
  final settingsSections = registry.settingsSectionsFor(platform);
  final videoSidePanels = registry.playerSidePanelsFor(
    platform,
    PlayerMediaMode.video,
  );
  final audioSidePanels = registry.playerSidePanelsFor(
    platform,
    PlayerMediaMode.audio,
  );
  final builtInSyncSliceIds = <String>{
    for (final slice in featureSyncManifest.syncSlices) slice.sliceId,
  };
  final externalSyncSlices = <SyncSliceContributor<Object?>>[
    for (final slice in registry.syncSlicesFor(platform))
      if (!builtInSyncSliceIds.contains(slice.sliceId)) slice,
  ];
  final hasLyrics = registry.containsFeature('feature_lyrics');
  final hasAudio = registry.containsFeature('feature_player_audio');

  Future<List<ShaderImportSource>> Function()? shaderPicker;
  if (wiring.pickShaderFiles != null) {
    final hostPicker = wiring.pickShaderFiles!;
    shaderPicker = () async {
      final picked = await hostPicker();
      return <ShaderImportSource>[
        for (final file in picked)
          ShaderImportSource(
            name: file.name,
            sourcePath: file.path,
            bytes: file.bytes,
          ),
      ];
    };
  }

  return <Override>[
    if (registry.containsFeature('feature_detail'))
      featureDetailDependenciesProvider.overrideWith(
        (ref) => FeatureDetailDependencies(
          databases: wiring.databases,
          storageRoot: wiring.storageRoot,
          diagnosticLog: wiring.diagnosticLog,
          scopedPrefs: wiring.scopedPrefs,
          domainEventBus: wiring.domainEventBus,
          navigator: wiring.navigator,
          filePicker: wiring.filePicker,
          urlOpener: wiring.urlOpener,
          httpClient: wiring.httpClient,
          gatewayFactory: wiring.gatewayFactory,
          streamBridge: wiring.streamBridge,
          warmupService: wiring.warmupService,
          photosStorage: wiring.photosStorage,
          artworkCache: wiring.artworkCache,
          platform: platform,
          detailTabs: detailTabs,
          detailActions: detailActions,
          desktopRelayGateway: wiring.desktopRelayGateway,
          prepareExternalVideo: wiring.desktopRelayGateway == null
              ? null
              : () async {
                  if (registry.containsFeature('feature_player_video')) {
                    final video = ref.read(activeVideoSessionManagerProvider);
                    if (!await video.closeActiveSession()) {
                      throw StateError('无法关闭原视频会话');
                    }
                  }
                  if (hasAudio) {
                    final audio = ref.read(audioPlaybackControllerProvider);
                    if (audio.activeListenable.value) {
                      await audio.stopAndClose();
                    }
                  }
                },
          autoStartWarmupAndBackfill: wiring.autoStartDetailWarmupAndBackfill,
        ),
      ),
    if (registry.containsFeature('feature_history'))
      featureHistoryDependenciesProvider.overrideWith((ref) {
        return FeatureHistoryDependencies(
          databases: wiring.databases,
          navigator: wiring.navigator,
          diagnosticLog: wiring.diagnosticLog,
          platform: platform,
          imageLoader: (id) async {
            final work = wiring.databases.library.works.findById(id);
            if (work == null) return null;
            final primary = switch (work.posterRef) {
              LocalCustomArtworkRef(:final localPath) => localPath,
              RemoteArtworkRef(:final uri) => uri,
              _ => null,
            };
            for (final path in [
              primary,
              work.posterFallback,
              work.bangumiPosterPath,
            ]) {
              if (path == null || path.trim().isEmpty) continue;
              final bytes = await artworkLoader(
                path,
                ownerWorkId: id.value,
                subfolder: PhotoSubfolder.posters,
              );
              if (bytes != null && bytes.isNotEmpty) return bytes;
            }
            return null;
          },
          entryArtworkLoader: (entry) async {
            final owner = entry.record.workId.value;
            final variant = entry.variant;
            if (entry.isAudio && variant != null) {
              return readHistoryCdArtwork(
                databases: wiring.databases,
                photosStorage: wiring.photosStorage,
                owner: entry.record.workId,
                snapshot: variant,
              );
            }
            final still = entry.stillPath;
            if (still == null || still.trim().isEmpty) return null;
            return artworkLoader(
              still,
              targetWidth: 320,
              ownerWorkId: owner,
              subfolder: PhotoSubfolder.thumbnails,
            );
          },
        );
      }),
    if (registry.containsFeature('feature_library') &&
        registry.containsFeature('feature_detail'))
      workManageDialogPortProvider.overrideWithValue(
        const HostWorkManageDialogs(),
      ),
    if (registry.containsFeature('feature_library'))
      featureLibraryDependenciesProvider.overrideWithValue(
        FeatureLibraryDependencies(
          databases: wiring.databases,
          storageRoot: wiring.storageRoot,
          diagnosticLog: wiring.diagnosticLog,
          scopedPrefs: wiring.scopedPrefs,
          domainEventBus: wiring.domainEventBus,
          navigator: wiring.navigator,
          httpClient: wiring.httpClient,
          photosStorage: wiring.photosStorage,
          artworkCache: wiring.artworkCache,
          platform: platform,
          artworkLoader: artworkLoader,
        ),
      ),
    if (registry.containsFeature('feature_lyrics'))
      featureLyricsDependenciesProvider.overrideWith((ref) {
        // 歌词点选跳转回调惰性读取音频控制器，彻底避免与 audioPlaybackControllerProvider 产生环形依赖。
        final seekCallback =
            wiring.onAudioSeekRequested ??
            (hasAudio
                ? (double targetSeconds, {bool resumePlayback = false}) {
                    final audioCtrl = ref.read(audioPlaybackControllerProvider);
                    unawaited(
                      audioCtrl.seekToTrackPosition(
                        Duration(
                          milliseconds: (targetSeconds * 1000.0).round(),
                        ),
                      ),
                    );
                    if (resumePlayback && !audioCtrl.playingListenable.value) {
                      unawaited(audioCtrl.setPlaying(true));
                    }
                  }
                : null);
        return FeatureLyricsDependencies(
          databases: wiring.databases,
          scopedPrefs: wiring.scopedPrefs,
          httpClient: wiring.httpClient,
          diagnosticLog: wiring.diagnosticLog,
          domainEventBus: wiring.domainEventBus,
          playbackEngine: wiring.playbackEngine,
          onSeekRequested: seekCallback,
        );
      }),
    if (registry.containsFeature('feature_player_audio'))
      featurePlayerAudioDependenciesProvider.overrideWith((ref) {
        final lyricPort = hasLyrics
            ? ref.watch(lyricDisplayPortProvider)
            : null;
        final lyricController = hasLyrics
            ? ref.watch(lyricDisplayControllerProvider)
            : null;
        return FeaturePlayerAudioDependencies(
          engine: wiring.playbackEngine,
          safetyCoordinator: wiring.audiophileCoordinator,
          prefsStore: wiring.scopedPrefs,
          gatewayFactory: wiring.gatewayFactory,
          streamBridge: wiring.streamBridge,
          windowPort: wiring.hostWindow,
          lyricPort: lyricPort,
          lyricsViewportBuilder: lyricController == null
              ? null
              : (context, viewport) => ImmersiveLyricsViewport(
                  itemId: viewport.trackKey,
                  controller: lyricController,
                  positionListenable: viewport.positionListenable,
                  isPlayingListenable: viewport.isPlayingListenable,
                  compact: viewport.compact,
                  centerAligned: viewport.centerAligned,
                  onTapEmptyArea: viewport.onTapEmptyArea,
                ),
          extraSidePanels: audioSidePanels,
          database: wiring.databases,
          photosStorage: wiring.photosStorage,
          artworkCacheStore: wiring.artworkCache,
          posterLoader: (path, workId) => artworkLoader(
            path,
            targetWidth: 512,
            ownerWorkId: workId,
            subfolder: PhotoSubfolder.posters,
          ),
          storageRoot: wiring.storageRoot,
          domainEventBus: wiring.domainEventBus,
          desktopRelayGateway: wiring.desktopRelayGateway,
          desktopMpvDelegate: wiring.desktopProfileDelegate,
          androidMediaSessionPort: wiring.androidMediaSessionPort,
          legacyCodePageDecoder: wiring.legacyCodePageDecoder,
          logPort: wiring.diagnosticLog,
          platform: platform,
        );
      }),
    if (registry.containsFeature('feature_player_video'))
      featurePlayerVideoDependenciesProvider.overrideWithValue(
        FeaturePlayerVideoDependencies(
          databases: wiring.databases,
          storageRoot: wiring.storageRoot,
          diagnosticLog: wiring.diagnosticLog,
          scopedPrefs: wiring.scopedPrefs,
          domainEventBus: wiring.domainEventBus,
          navigator: wiring.navigator,
          filePicker: wiring.filePicker,
          urlOpener: wiring.urlOpener,
          gatewayFactory: wiring.gatewayFactory,
          streamBridge: wiring.streamBridge,
          platform: platform,
          hostWindow: wiring.hostWindow,
          subtitleDirectoryIndex: wiring.warmupService,
          playbackEngine: wiring.playbackEngine,
          audiophileCoordinator: wiring.audiophileCoordinator,
          desktopRelayGateway: wiring.desktopRelayGateway,
          externalPlayerStore: wiring.externalPlayerStore,
          readAudioRelayPreferences: hasAudio
              ? () {
                  final prefs = AudioPlaybackPreferences(
                    store: wiring.scopedPrefs,
                  ).read();
                  return (
                    port: prefs.foobarBeefwebPort,
                    skipGuide: prefs.skipFoobarBeefwebPrompt,
                  );
                }
              : null,
          writeAudioRelayPreferences: hasAudio
              ? ({int? port, bool? skipGuide}) {
                  AudioPlaybackPreferences(
                    store: wiring.scopedPrefs,
                    eventBus: wiring.domainEventBus,
                  ).update(
                    (p) => p.copyWith(
                      foobarBeefwebPort: port,
                      skipFoobarBeefwebPrompt: skipGuide,
                    ),
                  );
                }
              : null,
          desktopSurfaceBridge: wiring.desktopSurfaceBridge,
          desktopProfileDelegate: wiring.desktopProfileDelegate,
          androidSurfacePort: wiring.androidSurfacePort,
          mediaStorePublisher: wiring.mediaStorePublisher,
          cloudSubsetCoordinator: wiring.cloudSubsetCoordinator,
          legacyCodePageDecoder: wiring.legacyCodePageDecoder,
          playerSidePanels: videoSidePanels,
          pickExecutableFile: wiring.pickExecutableFile,
          pickShaderFiles: shaderPicker,
        ),
      ),
    if (registry.containsFeature('feature_scan_viewer'))
      featureScanViewerDependenciesProvider.overrideWithValue(
        FeatureScanViewerDependencies(
          databases: wiring.databases,
          storageRoot: wiring.storageRoot,
          diagnosticLog: wiring.diagnosticLog,
          scopedPrefs: wiring.scopedPrefs,
          gatewayFactory: wiring.gatewayFactory,
          photosStorage: wiring.photosStorage,
          platform: platform,
          customStreamOpener:
              wiring.customScanStreamOpener is ScanSourceStreamOpener
              ? wiring.customScanStreamOpener! as ScanSourceStreamOpener
              : null,
          urlOpener: wiring.urlOpener,
        ),
      ),
    if (registry.containsFeature('feature_settings'))
      featureSettingsDependenciesProvider.overrideWithValue(
        FeatureSettingsDependencies(
          databases: wiring.databases,
          scopedPrefs: wiring.scopedPrefs,
          secureStorage: wiring.secureStorage,
          httpClient: wiring.httpClient,
          photosStorage: wiring.photosStorage,
          backupFilePort: wiring.backupFilePort,
          urlOpener: wiring.urlOpener,
          diagnosticLog: wiring.diagnosticLog,
          navigator: wiring.navigator,
          currentPlatform: platform,
          sections: settingsSections,
          onThemeModeChanged: wiring.onThemeModeChanged,
          onAmbientBackdropChanged: wiring.onAmbientBackdropChanged,
          onWindowMaterialChanged: wiring.onWindowMaterialChanged,
        ),
      ),
    if (registry.containsFeature('feature_sources'))
      featureSourcesDependenciesProvider.overrideWithValue(
        FeatureSourcesDependencies(
          databases: wiring.databases,
          storageRoot: wiring.storageRoot,
          secureStorage: wiring.secureStorage,
          diagnosticLog: wiring.diagnosticLog,
          scopedPrefs: wiring.scopedPrefs,
          domainEventBus: wiring.domainEventBus,
          navigator: wiring.navigator,
          filePicker: wiring.filePicker,
          httpClient: wiring.httpClient,
          gatewayFactory: wiring.gatewayFactory,
          photosStorage: wiring.photosStorage,
          platform: platform,
          autoStartOngoingWorksSync: wiring.autoStartOngoingWorksSync,
          listCloudAccountLocations: wiring.listCloudAccountLocations,
          removeCloudAccountLocation: wiring.removeCloudAccountLocation,
          createCloudSignIn: wiring.createCloudSignIn,
        ),
      ),
    if (registry.containsFeature('feature_sync'))
      featureSyncDependenciesProvider.overrideWithValue(
        FeatureSyncDependencies(
          databases: wiring.databases,
          storageRoot: wiring.storageRoot,
          scopedPrefs: wiring.scopedPrefs,
          secureStorage: wiring.secureStorage,
          backupFilePort: wiring.backupFilePort,
          eventBus: wiring.domainEventBus,
          diagnosticLog: wiring.diagnosticLog,
          extraSlices: externalSyncSlices,
          legacyPreferenceMigrations: [
            for (final manifest in registry.manifests)
              if (manifest.isSupportedOn(platform))
                ...manifest.legacyPreferenceMigrations,
          ],
          connectionPool: wiring.webDavPool,
          readLegacyCue: (id) =>
              readIndexedLegacyCue(wiring.databases, wiring.gatewayFactory, id),
        ),
      ),
    if (registry.containsFeature('feature_tracker_sync'))
      featureTrackerSyncDependenciesProvider.overrideWithValue(
        FeatureTrackerSyncDependencies(
          localBangumiOAuthClientId: resolveBangumiOAuthDevelopmentClientId(),
          databases: wiring.databases,
          secureStorage: wiring.secureStorage,
          scopedPrefs: wiring.scopedPrefs,
          domainEventBus: wiring.domainEventBus,
          diagnosticLog: wiring.diagnosticLog,
          httpClient: wiring.httpClient,
          urlOpener: wiring.urlOpener,
          platform: platform,
        ),
      ),
  ];
}
