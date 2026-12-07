import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'diagnostics_runtime_bridge.dart';
import 'feature_registry.dart';
import 'host_app_navigator.dart';
import 'host_runtime_context.dart';
import 'window_host_port.dart';

export 'host_app_navigator.dart';
export 'host_runtime_context.dart';

/// Konata v3 双端极薄组装根组件（挂载三端同源主题、自适应外壳、声明式扩展点与原生导航）。
final class KonataBootstrapApp extends StatefulWidget {
  /// 创建挂载指定启动上下文的根组件。
  const KonataBootstrapApp({
    super.key,
    required this.bootstrap,
    required this.platformLabel,
    this.windowHost,
  });

  /// 已初始化的底座上下文。
  final KonataBootstrapContext bootstrap;

  /// 当前宿主平台显示名称。
  final String platformLabel;

  /// 可选桌面无框窗口宿主端口（仅 Windows 入口传入，Android 端保持为 `null`）。
  final KonataDesktopWindowHostPort? windowHost;

  @override
  State<KonataBootstrapApp> createState() => _KonataBootstrapAppState();
}

final class _KonataBootstrapAppState extends State<KonataBootstrapApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final ValueNotifier<String> _requestedSectionId = ValueNotifier<String>('');
  final ValueNotifier<String?> _requestedSettingsSectionId =
      ValueNotifier<String?>(null);
  final ValueNotifier<int> _settingsDeepLinkPulse = ValueNotifier<int>(0);
  final ValueNotifier<String> _pendingToast = ValueNotifier<String>('');
  final ValueNotifier<bool> _videoStageOpen = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _audioStageOpen = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _fullscreenMediaActive = ValueNotifier<bool>(false);
  late final ValueNotifier<HostAppearanceState> _appearanceNotifier;
  late final HostAppNavigator _navigator;

  @override
  void initState() {
    super.initState();
    _appearanceNotifier = ValueNotifier<HostAppearanceState>(
      readInitialAppearancePrefs(widget.bootstrap.scopedPrefs),
    );
    _navigator = HostAppNavigator(
      navigatorKey: _navigatorKey,
      hasDetailFeature: widget.bootstrap.featureRegistry.containsFeature(
        'feature_detail',
      ),
      hasVideoFeature: widget.bootstrap.featureRegistry.containsFeature(
        'feature_player_video',
      ),
      hasAudioFeature: widget.bootstrap.featureRegistry.containsFeature(
        'feature_player_audio',
      ),
      onSwitchNavSection: (sectionId) {
        _requestedSectionId.value = sectionId;
      },
      onOpenSettingsSection: (sectionId) {
        _requestedSettingsSectionId.value = sectionId;
        _settingsDeepLinkPulse.value += 1;
      },
      onVideoStageVisibilityChanged: (opened) {
        _videoStageOpen.value = opened;
        _syncFullscreenMediaFlag();
      },
      onAudioStageVisibilityChanged: (opened) {
        _audioStageOpen.value = opened;
        _syncFullscreenMediaFlag();
      },
      onShowMessage: (message) {
        _pendingToast.value = message;
      },
    );
  }

  void _syncFullscreenMediaFlag() {
    _fullscreenMediaActive.value =
        _videoStageOpen.value || _audioStageOpen.value;
  }

  void _updateAppearance(HostAppearanceState next, {bool persist = false}) {
    _appearanceNotifier.value = next;
    if (persist) {
      saveAppearancePrefs(widget.bootstrap.scopedPrefs, next);
    }
    final host = widget.windowHost;
    if (host != null) {
      unawaited(
        host.applyMaterial(
          themeMode: next.themeMode,
          platformBrightness:
              WidgetsBinding.instance.platformDispatcher.platformBrightness,
          material: next.windowMaterial,
        ),
      );
    }
  }

  @override
  void dispose() {
    _requestedSectionId.dispose();
    _requestedSettingsSectionId.dispose();
    _settingsDeepLinkPulse.dispose();
    _pendingToast.dispose();
    _videoStageOpen.dispose();
    _audioStageOpen.dispose();
    _fullscreenMediaActive.dispose();
    _appearanceNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ProviderScope(
      overrides: widget.bootstrap.toProviderOverrides(
        navigator: _navigator,
        onThemeModeChanged: (mode) {
          _updateAppearance(
            _appearanceNotifier.value.copyWith(themeMode: mode),
          );
        },
        onAmbientBackdropChanged: (enabled) {
          _updateAppearance(
            _appearanceNotifier.value.copyWith(ambientBackdropEnabled: enabled),
          );
        },
        onWindowMaterialChanged: (material) {
          _updateAppearance(
            _appearanceNotifier.value.copyWith(windowMaterial: material),
          );
        },
      ),
      child: widget.bootstrap.featureRegistry.wrapRuntime(
        widget.bootstrap.platform,
        _KonataBootstrapRoot(
          bootstrap: widget.bootstrap,
          platformLabel: widget.platformLabel,
          navigatorKey: _navigatorKey,
          hostNavigator: _navigator,
          windowHost: widget.windowHost,
          requestedSectionId: _requestedSectionId,
          requestedSettingsSectionId: _requestedSettingsSectionId,
          settingsDeepLinkPulse: _settingsDeepLinkPulse,
          pendingToast: _pendingToast,
          videoStageOpen: _videoStageOpen,
          audioStageOpen: _audioStageOpen,
          fullscreenMediaActive: _fullscreenMediaActive,
          appearanceNotifier: _appearanceNotifier,
          onToggleTheme: () {
            final current = _appearanceNotifier.value;
            final nextMode = current.themeMode == ThemeMode.dark
                ? ThemeMode.light
                : ThemeMode.dark;
            _updateAppearance(
              current.copyWith(themeMode: nextMode),
              persist: true,
            );
          },
        ),
      ),
    );
  }
}

final class _KonataBootstrapRoot extends ConsumerStatefulWidget {
  const _KonataBootstrapRoot({
    required this.bootstrap,
    required this.platformLabel,
    required this.navigatorKey,
    required this.hostNavigator,
    required this.requestedSectionId,
    required this.requestedSettingsSectionId,
    required this.settingsDeepLinkPulse,
    required this.pendingToast,
    required this.videoStageOpen,
    required this.audioStageOpen,
    required this.fullscreenMediaActive,
    required this.appearanceNotifier,
    required this.onToggleTheme,
    this.windowHost,
  });

  final KonataBootstrapContext bootstrap;
  final String platformLabel;
  final GlobalKey<NavigatorState> navigatorKey;
  final HostAppNavigator hostNavigator;
  final KonataDesktopWindowHostPort? windowHost;
  final ValueNotifier<String> requestedSectionId;
  final ValueNotifier<String?> requestedSettingsSectionId;
  final ValueNotifier<int> settingsDeepLinkPulse;
  final ValueNotifier<String> pendingToast;
  final ValueNotifier<bool> videoStageOpen;
  final ValueNotifier<bool> audioStageOpen;
  final ValueNotifier<bool> fullscreenMediaActive;
  final ValueNotifier<HostAppearanceState> appearanceNotifier;
  final VoidCallback onToggleTheme;

  @override
  ConsumerState<_KonataBootstrapRoot> createState() =>
      _KonataBootstrapRootState();
}

final class _KonataBootstrapRootState
    extends ConsumerState<_KonataBootstrapRoot>
    with WidgetsBindingObserver {
  final ValueNotifier<bool> _windowLiveResizing = ValueNotifier<bool>(false);
  final ValueNotifier<FloatingMiniPlayerKind> _activeMiniKind =
      ValueNotifier<FloatingMiniPlayerKind>(FloatingMiniPlayerKind.none);
  late final ThemeData _darkTheme = KonataTheme.darkTheme();
  late final ThemeData _lightTheme = KonataTheme.lightTheme();
  late final KonataDiagnosticRouteObserver _routeObserver =
      KonataDiagnosticRouteObserver(widget.bootstrap.diagnosticLog);

  HostDiagnosticsRuntimeBridge? _diagnosticsBridge;
  void Function()? _unbindResizeChannel;

  int _selectedIndex = 0;
  String _searchQuery = '';
  bool _mobileSettingsDetailOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.requestedSectionId.addListener(_handleExternalNavRequest);
    widget.settingsDeepLinkPulse.addListener(_handleSettingsDeepLinkChanged);
    widget.pendingToast.addListener(_handlePendingToast);

    _unbindResizeChannel = widget.windowHost?.bindLiveResizeChannel(
      _windowLiveResizing,
      onMinimized: _trimImageCaches,
    );
    _diagnosticsBridge = HostDiagnosticsRuntimeBridge(
      diagnosticLog: widget.bootstrap.diagnosticLog,
      databases: widget.bootstrap.databases,
      httpClient: widget.bootstrap.httpClient,
      uiSnapshotProvider: _buildUiDiagnosticSnapshot,
    );

    // 同步当前桌面 DWM 材质与系统明暗状态。
    final host = widget.windowHost;
    if (host != null) {
      final appearance = widget.appearanceNotifier.value;
      unawaited(
        host.applyMaterial(
          themeMode: appearance.themeMode,
          platformBrightness:
              WidgetsBinding.instance.platformDispatcher.platformBrightness,
          material: appearance.windowMaterial,
        ),
      );
    }

    // Android 仅在首次挂载且无用户打开的其他路由时消费设备本地恢复快照。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.bootstrap.androidPipPort != null) {
        unawaited(_restoreAndroidVideoOnce());
      }
    });
  }

  Future<void> _restoreAndroidVideoOnce() async {
    if (widget.navigatorKey.currentState?.canPop() != false) return;
    final recovery = await takeAndroidVideoRecovery(
      ref,
      widget.bootstrap.featureRegistry,
      widget.bootstrap.platform,
    );
    if (!mounted ||
        recovery == null ||
        widget.navigatorKey.currentState?.canPop() != false ||
        widget.videoStageOpen.value ||
        widget.audioStageOpen.value) {
      return;
    }
    await widget.hostNavigator.openVideoPlayer(
      workId: recovery.workId,
      episodeId: recovery.episodeId,
      variantId: recovery.variantId,
      initialPositionSeconds: recovery.positionSeconds,
      initialPlaying: recovery.isPlaying,
    );
  }

  @override
  void didChangePlatformBrightness() {
    final host = widget.windowHost;
    if (host == null) return;
    final appearance = widget.appearanceNotifier.value;
    if (appearance.themeMode == ThemeMode.system) {
      unawaited(
        host.applyMaterial(
          themeMode: appearance.themeMode,
          platformBrightness:
              WidgetsBinding.instance.platformDispatcher.platformBrightness,
          material: appearance.windowMaterial,
        ),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _trimImageCaches();
    }
  }

  @override
  void didHaveMemoryPressure() => _trimImageCaches();

  void _trimImageCaches() {
    // 同时释放编码图的两层内存缓存；保留作品目录中的磁盘图片。
    widget.bootstrap.artworkCache.clearMemoryCache();
    konataSharedThumbnailByteLru.clear();
    PaintingBinding.instance.imageCache.clear();
  }

  @override
  void dispose() {
    _unbindResizeChannel?.call();
    _unbindResizeChannel = null;
    _diagnosticsBridge?.dispose();
    _diagnosticsBridge = null;
    WidgetsBinding.instance.removeObserver(this);
    widget.requestedSectionId.removeListener(_handleExternalNavRequest);
    widget.settingsDeepLinkPulse.removeListener(_handleSettingsDeepLinkChanged);
    widget.pendingToast.removeListener(_handlePendingToast);
    _windowLiveResizing.dispose();
    _activeMiniKind.dispose();
    super.dispose();
  }

  Map<String, String> _buildUiDiagnosticSnapshot() {
    final appearance = widget.appearanceNotifier.value;
    return <String, String>{
      'platformLabel': widget.platformLabel,
      'selectedTabIndex': _selectedIndex.toString(),
      'themeMode': appearance.themeMode.name,
      'ambientBackdropEnabled': appearance.ambientBackdropEnabled.toString(),
      'windowMaterial': appearance.windowMaterial.name,
      'videoStageOpen': widget.videoStageOpen.value.toString(),
      'audioStageOpen': widget.audioStageOpen.value.toString(),
      'activeMiniKind': _activeMiniKind.value.name,
    };
  }

  void _handleExternalNavRequest() {
    final targetId = widget.requestedSectionId.value.trim();
    if (targetId.isEmpty) return;
    final entries = _resolveNavEntries();
    final idx = entries.indexWhere((e) => e.id == targetId);
    if (idx >= 0 && mounted) {
      setState(() => _selectedIndex = idx);
    }
    widget.requestedSectionId.value = '';
  }

  void _handleSettingsDeepLinkChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _handlePendingToast() {
    final msg = widget.pendingToast.value.trim();
    if (msg.isEmpty) return;
    ref.read(toastControllerProvider).show(msg);
    widget.pendingToast.value = '';
  }

  List<_ShellNavEntry> _resolveNavEntries() {
    final registry = ref.read(featureRegistryProvider);
    final platform = ref.read(konataPlatformProvider);
    final registered = registry.navSectionsFor(platform);
    final entries = <_ShellNavEntry>[
      for (final section in registered)
        _ShellNavEntry(
          id: section.id,
          item: KonataNavItem(
            id: section.id,
            label: section.label,
            icon: KonataIconRegistry.resolve(section.iconKey),
          ),
          contribution: section,
        ),
    ];

    return entries.isEmpty
        ? [
            const _ShellNavEntry(
              id: 'status',
              item: KonataNavItem(
                id: 'status',
                label: 'Konata',
                icon: Icons.info_outline,
              ),
            ),
          ]
        : entries;
  }

  @override
  Widget build(BuildContext context) {
    final toastController = ref.watch(toastControllerProvider);
    final modalRegistry = ref.watch(modalLayerRegistryProvider);
    final registry = ref.watch(featureRegistryProvider);
    final platform = ref.watch(konataPlatformProvider);
    final databases = ref.watch(databaseBundleProvider);

    final lane = KonataLaneConfig.resolveLane();
    final title = lane.isEmpty
        ? 'Konata v3 (${widget.platformLabel})'
        : 'Konata v3 (${widget.platformLabel}) [${lane.toUpperCase()}]';

    final navEntries = _resolveNavEntries();
    final safeIndex = navEntries.isEmpty
        ? 0
        : _selectedIndex.clamp(0, navEntries.length - 1);
    final searchIndex = navEntries.indexWhere(
      (entry) => entry.contribution?.supportsSearch == true,
    );
    final windowHost = widget.windowHost;

    return KonataDesktopWindowChromeScope(
      windowControlsBuilder: windowHost == null
          ? null
          : ({bool forceLightIcons = false, bool showGlassPill = false}) =>
                windowHost.buildWindowControls(
                  forceLightIcons: forceLightIcons,
                  showGlassPill: showGlassPill,
                ),
      dragToMoveBuilder: windowHost == null
          ? null
          : ({required Widget child}) =>
                windowHost.buildDragToMoveArea(child: child),
      child: KonataWindowResizeScope(
        resizingListenable: _windowLiveResizing,
        child: KonataModalLayerScope(
          registry: modalRegistry,
          child: KonataToastScope(
            controller: toastController,
            child: KonataRootBackGate(
              fullscreenMediaActive: widget.fullscreenMediaActive,
              canPopRootNavigator: () =>
                  widget.navigatorKey.currentState?.canPop() ?? false,
              onInterceptBack: () => handleFullscreenMediaBackIntercept(
                ref,
                registry,
                videoStageOpen: widget.videoStageOpen.value,
                audioStageOpen: widget.audioStageOpen.value,
                onPopCurrentRoute: () {
                  unawaited(widget.hostNavigator.pop());
                },
              ),
              child: ValueListenableBuilder<HostAppearanceState>(
                valueListenable: widget.appearanceNotifier,
                builder: (context, appearance, _) {
                  return MaterialApp(
                    navigatorKey: widget.navigatorKey,
                    navigatorObservers: <NavigatorObserver>[
                      _routeObserver,
                      modalRegistry.observer,
                    ],
                    scrollBehavior: const KonataScrollBehavior(),
                    debugShowCheckedModeBanner: false,
                    title: KonataLaneConfig.resolveDesktopWindowTitle(),
                    locale: const Locale('zh', 'CN'),
                    supportedLocales: const <Locale>[Locale('zh', 'CN')],
                    localizationsDelegates:
                        GlobalMaterialLocalizations.delegates,
                    theme: _lightTheme,
                    darkTheme: _darkTheme,
                    themeMode: appearance.themeMode,
                    builder: (context, child) {
                      final captureScope = AndroidScrollCaptureScope(
                        navigatorKey: widget.navigatorKey,
                        child: buildHostDesktopAudioSurface(
                          registry: registry,
                          platform: platform,
                          audioStageOpen: widget.audioStageOpen,
                          onExpandAudioStage: () => unawaited(
                            widget.hostNavigator.expandActiveAudioStage(),
                          ),
                          onCloseAudioStage: () =>
                              unawaited(widget.hostNavigator.pop()),
                          child: KonataNavigationRefractionScope(
                            enabled:
                                KonataNavigationRefractionScope.prototypeEnabled,
                            demandActivated: true,
                            child: Stack(
                              children: <Widget>[
                                ?child,
                                KonataModalOverlayGate(
                                  registry: modalRegistry,
                                  child: ValueListenableBuilder<bool>(
                                    valueListenable: widget.videoStageOpen,
                                    builder: (context, videoOpened, _) {
                                      return ValueListenableBuilder<bool>(
                                        valueListenable: widget.audioStageOpen,
                                        builder: (context, audioOpened, _) {
                                          return Material(
                                            type: MaterialType.transparency,
                                            child: buildHostFloatingPlaybackOverlay(
                                              registry: registry,
                                              platform: platform,
                                              videoStageOpen: videoOpened,
                                              audioStageOpen: audioOpened,
                                              androidAudioFocusPort: widget
                                                  .bootstrap
                                                  .androidAudioFocusPort,
                                              androidPipPort:
                                                  widget.bootstrap.androidPipPort,
                                              onActiveMiniKindChanged: (kind) {
                                                if (_activeMiniKind.value !=
                                                    kind) {
                                                  _activeMiniKind.value = kind;
                                                }
                                              },
                                              onExpandVideoStage:
                                                  (workId, episodeId, variantId) {
                                                    unawaited(
                                                      widget.hostNavigator
                                                          .openVideoPlayer(
                                                            workId: workId,
                                                            episodeId: episodeId,
                                                            variantId: variantId,
                                                          ),
                                                    );
                                                  },
                                              onExpandAudioStage: () {
                                                unawaited(
                                                  widget.hostNavigator
                                                      .expandActiveAudioStage(),
                                                );
                                              },
                                            ),
                                          );
                                        },
                                      );
                                    },
                                  ),
                                ),
                                const KonataToastViewport(),
                              ],
                            ),
                          ),
                        ),
                      );
                      return KonataSystemBars(
                        statusSurface: context.palette.canvas,
                        navigationSurface: context.palette.canvas,
                        paintSafeArea: false,
                        child: captureScope,
                      );
                    },
                    home: ValueListenableBuilder<FloatingMiniPlayerKind>(
                      valueListenable: _activeMiniKind,
                      builder: (context, activeMiniKind, _) {
                        return KonataAdaptiveShell(
                          navItems: <KonataNavItem>[
                            for (final entry in navEntries) entry.item,
                          ],
                          selectedIndex: safeIndex,
                          onSelectedIndexChanged: (index) {
                            setState(() {
                              _selectedIndex = index;
                              if (navEntries[index].id != 'settings') {
                                _mobileSettingsDetailOpen = false;
                              }
                            });
                          },
                          onToggleTheme: widget.onToggleTheme,
                          searchQuery: _searchQuery,
                          searchPageIndex: searchIndex,
                          onSearchChanged: searchIndex < 0
                              ? null
                              : (value) {
                                  setState(() => _searchQuery = value);
                                },
                          navigationHidden:
                              _mobileSettingsDetailOpen &&
                              navEntries[safeIndex].id == 'settings',
                          desktopAmbientBackdropEnabled:
                              appearance.ambientBackdropEnabled,
                          miniKind: activeMiniKind,
                          windowDragBackground: windowHost?.buildDragToMoveArea(
                            child: const SizedBox.expand(),
                          ),
                          trailingWindowControls: windowHost?.buildWindowControls(
                            showGlassPill:
                                KonataNavigationRefractionScope.prototypeEnabled,
                          ),
                          pages: <Widget>[
                            for (final entry in navEntries)
                              if (entry.contribution != null)
                                Builder(
                                  builder: (slotBuildContext) {
                                    final rendered = entry.contribution!.viewBuilder(
                                      ViewSlotContext(
                                        platformContext: slotBuildContext,
                                        arguments: <String, Object?>{
                                          if (entry
                                              .contribution!
                                              .supportsSearch)
                                            'searchQuery': _searchQuery,
                                          if (entry.id ==
                                              'settings') ...<String, Object?>{
                                            'initialSectionId': widget
                                                .requestedSettingsSectionId
                                                .value,
                                            'deepLinkPulse': widget
                                                .settingsDeepLinkPulse
                                                .value,
                                            'onDetailVisibilityChanged':
                                                (bool visible) {
                                                  if (_mobileSettingsDetailOpen !=
                                                          visible &&
                                                      mounted) {
                                                    setState(
                                                      () =>
                                                          _mobileSettingsDetailOpen =
                                                              visible,
                                                    );
                                                  }
                                                },
                                          },
                                        },
                                      ),
                                    );
                                    return rendered is Widget
                                        ? rendered
                                        : const SizedBox.shrink();
                                  },
                                )
                              else
                                _FoundationStatusPage(
                                  title: title,
                                  sectionLabel: entry.item.label,
                                  registeredFeatures: registry.manifests.length,
                                  cacheDbOpen: databases.isCacheOpen,
                                ),
                          ],
                        );
                      },
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class _ShellNavEntry {
  const _ShellNavEntry({
    required this.id,
    required this.item,
    this.contribution,
  });

  final String id;
  final KonataNavItem item;
  final NavSectionContribution? contribution;
}

final class _FoundationStatusPage extends StatelessWidget {
  const _FoundationStatusPage({
    required this.title,
    required this.sectionLabel,
    required this.registeredFeatures,
    required this.cacheDbOpen,
  });

  final String title;
  final String sectionLabel;
  final int registeredFeatures;
  final bool cacheDbOpen;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Center(
      child: KonataSurfaceCard(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(title, style: KonataTheme.h2Style(p)),
            const SizedBox(height: 8),
            Text(
              '当前分区：$sectionLabel · 扩展模块 $registeredFeatures · '
              '缓存库惰性态=${cacheDbOpen ? '已开' : '未开'}',
              style: KonataTheme.captionStyle(p),
            ),
          ],
        ),
      ),
    );
  }
}
