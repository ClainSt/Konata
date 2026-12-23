import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/artwork_palette_service.dart';
import '../data/audio_playback_models.dart';
import '../data/smart_cover_alignment.dart';
import '../state/audio_playback_controller.dart';
import 'audio_aurora_backdrop.dart';
import 'audio_lyrics_slot.dart';
import 'audio_output_status.dart';
import 'audio_playback_capsule.dart';
import 'immersive_audio_queue_and_safety.dart';
import 'immersive_audio_stages.dart';
import 'mini_audio_bar.dart';

part 'immersive_audio_page_layouts.dart';

/// Salt 风格全屏流光音频舞台主页面。
///
/// 按可用视口在横屏双栏和竖屏单栏之间自适应切换；
/// 封面、歌词及流光舞台固定在暗光域；底部播控采用宿主主题；
/// 仅依赖 `konata_contracts` 动态拼装外挂歌词视口与 `PlayerMediaMode.audio` 面板。
class ImmersiveAudioPage extends StatefulWidget {
  /// 创建全屏沉浸式音频舞台。
  const ImmersiveAudioPage({
    super.key,
    required this.controller,
    required this.paletteCache,
    required this.alignmentCache,
    this.lyricsViewportBuilder,
    this.extraSidePanels = const [],
    this.platform = KonataPlatform.windows,
    this.desktopRelayAvailable = false,
    this.desktopMiniWindowSupported = false,
    this.desktopMiniHostedExternally = false,
    this.onMinimizeToMiniBar,
    this.onClosePage,
  });

  /// 核心音频播放控制器。
  final AudioPlaybackController controller;

  /// 封面聚类流光缓存。
  final ArtworkPaletteCache paletteCache;

  /// 封面智能构图对齐缓存。
  final SmartCoverAlignmentCache alignmentCache;

  /// 可选外部歌词滚动视图构建器（为空时舞台优雅降级为纯音频信息展示）。
  final AudioLyricsViewportBuilder? lyricsViewportBuilder;

  /// 从各插件收集的播放器扩展面板贡献项（内部自动按 `PlayerMediaMode.audio` 与平台过滤）。
  final List<PlayerSidePanelContribution> extraSidePanels;

  /// 当前运行平台枚举。
  final KonataPlatform platform;

  /// 桌面端外部发烧播放器接力是否可用。
  final bool desktopRelayAvailable;

  /// 当前宿主是否支持桌面端置顶迷你小窗切换。
  final bool desktopMiniWindowSupported;

  /// 桌面异形小窗由应用根层独占挂载时隐藏路由内副本。
  final bool desktopMiniHostedExternally;

  /// 点击最小化收拢为悬浮小窗时的回调。
  final VoidCallback? onMinimizeToMiniBar;

  /// 点击彻底退出关闭舞台页面时的回调。
  final VoidCallback? onClosePage;

  @override
  State<ImmersiveAudioPage> createState() => _ImmersiveAudioPageState();
}

class _ImmersiveAudioPageState extends State<ImmersiveAudioPage> {
  final FocusNode _keyboardFocusNode = FocusNode();

  AudioStageRightTab _rightTab = AudioStageRightTab.lyrics;
  bool _portraitShowLyrics = false;
  bool _menuOpen = false;
  bool _topChromeHovered = false;
  bool _relayBusy = false;
  PlayerSidePanelContribution? _activeSidePanel;

  List<PlayerSidePanelContribution> get _eligibleSidePanels {
    final matched = widget.extraSidePanels
        .where((p) => p.isSupportedOn(widget.platform, PlayerMediaMode.audio))
        .toList();
    matched.sort((a, b) => a.order.compareTo(b.order));
    return matched;
  }

  void _handleSidePanelTap(PlayerSidePanelContribution panel) {
    setState(() {
      _menuOpen = false;
      if (_activeSidePanel?.id == panel.id) {
        _activeSidePanel = null;
      } else {
        _rightTab = AudioStageRightTab.lyrics;
        _activeSidePanel = panel;
      }
    });
  }

  void _handleToggleQueue() {
    setState(() {
      _menuOpen = false;
      _activeSidePanel = null;
      _rightTab = _rightTab == AudioStageRightTab.lyrics ? AudioStageRightTab.queue : AudioStageRightTab.lyrics;
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.space:
        unawaited(widget.controller.togglePlayPause());
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowLeft:
        final nextPos = (widget.controller.currentTrackPositionSeconds - 5.0).clamp(0.0, 86400.0);
        unawaited(widget.controller.seekRelativeTrackSeconds(nextPos));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowRight:
        unawaited(widget.controller.seekRelativeTrackSeconds(widget.controller.currentTrackPositionSeconds + 5.0));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        unawaited(widget.controller.setVolume((widget.controller.snapshot.volume + 5.0).clamp(0.0, 100.0)));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        unawaited(widget.controller.setVolume((widget.controller.snapshot.volume - 5.0).clamp(0.0, 100.0)));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.escape:
        if (widget.controller.snapshot.layoutDesktopMiniWindow) {
          unawaited(_toggleDesktopMiniWindow(false));
          return KeyEventResult.handled;
        }
        if (_menuOpen || _activeSidePanel != null || _rightTab == AudioStageRightTab.queue) {
          setState(() {
            _menuOpen = false;
            _activeSidePanel = null;
            _rightTab = AudioStageRightTab.lyrics;
          });
          return KeyEventResult.handled;
        }
        widget.onMinimizeToMiniBar?.call();
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  Widget _buildSidePanelContent(
    BuildContext context,
    PlayerSidePanelContribution panel,
    AudioQueueItem? currentItem, {
    bool embedded = false,
  }) {
    final built = panel.viewBuilder(
      ViewSlotContext(
        platformContext: context,
        workId: currentItem?.workId,
        variantId: currentItem?.variantId,
        arguments: <String, Object?>{
          'trackKey': currentItem?.itemId,
          'title': currentItem?.title,
          'artist': currentItem?.artist,
          'album': currentItem?.album,
          'controller': widget.controller,
          'embedded': embedded,
        },
      ),
    );
    return built is Widget ? built : const SizedBox.shrink();
  }

  @override
  void dispose() {
    _keyboardFocusNode.dispose();
    super.dispose();
  }

  Future<void> _closePlayback() async {
    try {
      await widget.controller.stopAndClose();
      if (mounted) widget.onClosePage?.call();
    } catch (_) {
      if (mounted) showKonataToast(context, '关闭失败，请重试', isError: true);
    }
  }

  Future<void> _relayToDesktop() async {
    if (_relayBusy) return;
    setState(() => _relayBusy = true);
    try {
      var result = await widget.controller.relayActiveToDesktop();
      if (!mounted) return;
      if (result?.requiresBeefwebPrompt == true) {
        final proceed = await confirmFoobarWithoutBeefweb(context);
        if (!mounted || proceed != true) return;
        result = await widget.controller.relayActiveToDesktop(allowWithoutBeefweb: true);
      }
      if (!mounted) return;
      showKonataToast(context, result?.message ?? '外部播放器不可用', isError: result?.launched != true);
      if (result?.launched == true && !widget.controller.activeListenable.value) {
        widget.onClosePage?.call();
      }
    } catch (_) {
      if (mounted) {
        showKonataToast(context, '外部播放移交失败，请检查播放器配置', isError: true);
      }
    } finally {
      if (mounted) setState(() => _relayBusy = false);
    }
  }

  Future<void> _toggleDesktopMiniWindow(bool enabled) async {
    try {
      await widget.controller.setDesktopMiniWindow(enabled);
    } catch (_) {
      if (mounted) {
        showKonataToast(context, '窗口切换失败，请重试', isError: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controlTheme = Theme.of(context);
    return Focus(
      focusNode: _keyboardFocusNode,
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: ListenableBuilder(
        listenable: widget.controller.stageContentListenable,
        builder: (context, _) {
          final snap = widget.controller.snapshot;
          if (snap.layoutDesktopMiniWindow) {
            if (widget.desktopMiniHostedExternally) {
              return const SizedBox.shrink();
            }
            return MiniAudioBar(
              controller: widget.controller,
              desktopMiniWindowSupported: true,
              onClose: widget.onClosePage,
              onReturnToInternal: widget.onMinimizeToMiniBar,
            );
          }
          final currentItem = snap.currentItem;
          final sidePanels = _eligibleSidePanels;

          // 沉浸舞台保持独立暗光域，桌面小窗继承宿主实际主题。
          final stage = Theme(
            data: KonataTheme.darkTheme(),
            child: KonataNavigationRefractionScope(
              enabled: KonataNavigationRefractionScope.prototypeEnabled,
              child: AudioAuroraBackdrop(
                cover: snap.cover,
                coverVariantTag: snap.coverVariantTag,
                paletteCache: widget.paletteCache,
                child: SafeArea(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final width = constraints.maxWidth;
                      final height = constraints.maxHeight;
                      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
                      final touch = widget.platform != KonataPlatform.windows;
                      // 横屏至少容纳五个播控热区、两侧曲目信息、时钟和边距；短横屏仍保留双栏。
                      final isVertical =
                          !KonataLayoutSpace.fromConstraints(constraints, fallback: MediaQuery.sizeOf(context)).fits(
                            minWidth: touch ? 600 + 80 * (scale - 1).clamp(0, 1) : 720 + 120 * (scale - 1).clamp(0, 1),
                            minHeight: touch ? 280 : 440,
                            minAspectRatio: 1,
                          );
                      final isTabletPortrait = isVertical && width >= 600;
                      return Stack(
                        children: [
                          Column(
                            children: [
                              // 顶栏：手机竖屏封面态极简留白（左 ⌄ + 右菜单），歌词态顶部中央淡入迷你封面胶囊；
                              // 宽屏顶栏常态静默隐形（0.36 -> 悬停 0.92）并完整保留宿主窗口控制。
                              isVertical
                                  ? _buildPortraitTopBar(context: context, snap: snap, currentItem: currentItem)
                                  : _buildWidescreenTopBar(
                                      context: context,
                                      snap: snap,
                                      currentItem: currentItem,
                                      sidePanels: sidePanels,
                                    ),
                              // 核心舞台：横屏共享双栏，竖屏保留单栏封面与歌词切换。
                              Expanded(
                                child: isVertical
                                    ? AnimatedSwitcher(
                                        duration: KonataTheme.motionStandard,
                                        child: (_rightTab == AudioStageRightTab.queue)
                                            ? Padding(
                                                key: const ValueKey('audio_portrait_queue_stage'),
                                                padding: const EdgeInsets.symmetric(horizontal: 18),
                                                child: AudioQueueListView(
                                                  controller: widget.controller,
                                                  snapshot: snap,
                                                ),
                                              )
                                            : PortraitPhoneAudioStage(
                                                controller: widget.controller,
                                                snapshot: snap,
                                                alignmentCache: widget.alignmentCache,
                                                showingLyrics: _portraitShowLyrics,
                                                isTabletPortrait: isTabletPortrait,
                                                onToggleShowLyrics: () =>
                                                    setState(() => _portraitShowLyrics = !_portraitShowLyrics),
                                                lyricsViewportBuilder: widget.lyricsViewportBuilder,
                                              ),
                                      )
                                    : DesktopAudioDualStage(
                                        controller: widget.controller,
                                        snapshot: snap,
                                        alignmentCache: widget.alignmentCache,
                                        rightTab: _rightTab,

                                        lyricsViewportBuilder: widget.lyricsViewportBuilder,
                                      ),
                              ),
                              // 仅恢复底部播控的宿主主题，不改变封面、歌词或顶栏。
                              isVertical
                                  ? Theme(
                                      data: controlTheme,
                                      child: Builder(
                                        builder: (context) => _buildPortraitBottomControls(
                                          context: context,
                                          snap: snap,
                                          isTabletPortrait: isTabletPortrait,
                                        ),
                                      ),
                                    )
                                  : Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        24,
                                        4,
                                        24,
                                        KonataPlaybackTokens.capsuleBottomOffset,
                                      ),
                                      child: Center(
                                        child: ConstrainedBox(
                                          constraints: BoxConstraints(
                                            maxWidth:
                                                KonataPlaybackTokens.capsuleAudioMaxWidth +
                                                240 * (scale - 1).clamp(0, 1),
                                          ),
                                          child: Theme(
                                            data: controlTheme,
                                            child: ListenableBuilder(
                                              listenable: widget.controller.stageListenable,
                                              builder: (_, _) => AudioPlaybackCapsule(
                                                controller: widget.controller,
                                                snapshot: widget.controller.snapshot,
                                                platform: widget.platform,
                                                sidePanels: const [],
                                                compact: false,
                                                isQueueOpen: _rightTab == AudioStageRightTab.queue,
                                                activeSidePanelId: _activeSidePanel?.id,
                                                onToggleQueue: () => _handleToggleQueue(),

                                                onOpenSidePanel: _handleSidePanelTap,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                            ],
                          ),
                          // 独立扩展面板不占用歌词与队列的舞台切换路径。
                          if (_activeSidePanel != null && !isVertical)
                            Positioned.fill(
                              child: KonataGlassSideSheet(
                                title: _activeSidePanel!.label,
                                width: math.min(420.0, width * 0.46),
                                bottomInset: 96.0,
                                onClose: () => setState(() => _activeSidePanel = null),
                                child: _buildSidePanelContent(context, _activeSidePanel!, currentItem),
                              ),
                            ),
                          // 右上角菜单统一弹层：整合双语译文、歌词延迟、词源切换与无损输出链路信息。
                          if (_menuOpen)
                            _buildUnifiedMenuOverlay(
                              context: context,
                              snap: snap,
                              currentItem: currentItem,
                              sidePanels: sidePanels,
                              isVertical: isVertical,
                              viewportW: width,
                              viewportH: height,
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          return KonataSystemBars(
            statusSurface: KonataTheme.cinemaObsidian,
            navigationSurface: KonataTheme.cinemaObsidian,
            child: stage,
          );
        },
      ),
    );
  }

  void _updateIfMounted(VoidCallback update) {
    if (mounted) setState(update);
  }
}
