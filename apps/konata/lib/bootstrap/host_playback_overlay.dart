import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'feature_manifest_registry.dart';
import 'host_video_surface.dart';
import 'playback_audio_focus_coordinator.dart';

/// 从悬浮视频小窗回弹展开全屏舞台的定位回调签名。
typedef ExpandVideoStageCallback =
    void Function(WorkId workId, EpisodeId? episodeId, VariantId? variantId);

/// 桌面音频小窗独占客户区，保留原导航树与正常布局尺寸。
Widget buildHostDesktopAudioSurface({
  required FeatureRegistry registry,
  required KonataPlatform platform,
  required Widget child,
  required ValueNotifier<bool> audioStageOpen,
  required VoidCallback onExpandAudioStage,
  required VoidCallback onCloseAudioStage,
}) {
  if (platform != KonataPlatform.windows ||
      !registry.containsFeature('feature_player_audio')) {
    return child;
  }
  return Consumer(
    builder: (context, ref, _) => _HostDesktopAudioSurface(
      controller: ref.watch(audioPlaybackControllerProvider),
      audioStageOpen: audioStageOpen,
      onExpandAudioStage: onExpandAudioStage,
      onCloseAudioStage: onCloseAudioStage,
      child: child,
    ),
  );
}

class _HostDesktopAudioSurface extends StatefulWidget {
  const _HostDesktopAudioSurface({
    required this.controller,
    required this.audioStageOpen,
    required this.onExpandAudioStage,
    required this.onCloseAudioStage,
    required this.child,
  });

  final AudioPlaybackController controller;
  final ValueNotifier<bool> audioStageOpen;
  final VoidCallback onExpandAudioStage;
  final VoidCallback onCloseAudioStage;
  final Widget child;

  @override
  State<_HostDesktopAudioSurface> createState() =>
      _HostDesktopAudioSurfaceState();
}

class _HostDesktopAudioSurfaceState extends State<_HostDesktopAudioSurface> {
  Size _normalSize = const Size(1360, 820);
  bool _wasAudioMini = false;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: widget.controller.desktopMiniLayoutListenable,
      builder: (context, mini, _) => LayoutBuilder(
        builder: (context, constraints) {
          final viewport = constraints.biggest;
          // 恢复时原生尺寸事件可能晚于会话状态，继续保留正常布局直至尺寸到位。
          final compactWindow =
              viewport.width < KonataAdaptiveTokens.compactContentWidth ||
              viewport.height < KonataAdaptiveTokens.desktopRestoreHeight;
          if (!mini && !compactWindow) _normalSize = viewport;
          final hideNormal = mini || (_wasAudioMini && compactWindow);
          if (!mini && !compactWindow) _wasAudioMini = false;
          if (mini) _wasAudioMini = true;
          final layoutSize = hideNormal ? _normalSize : viewport;
          return Stack(
            fit: StackFit.expand,
            children: [
              Offstage(
                offstage: hideNormal,
                child: OverflowBox(
                  minWidth: layoutSize.width,
                  maxWidth: layoutSize.width,
                  minHeight: layoutSize.height,
                  maxHeight: layoutSize.height,
                  child: MediaQuery(
                    data: MediaQuery.of(context).copyWith(size: layoutSize),
                    child: TickerMode(
                      enabled: !hideNormal,
                      child: ExcludeFocus(
                        excluding: hideNormal,
                        child: widget.child,
                      ),
                    ),
                  ),
                ),
              ),
              if (mini)
                Material(
                  type: MaterialType.transparency,
                  child: MiniAudioBar(
                    controller: widget.controller,
                    desktopMiniWindowSupported: true,
                    onExpandFullStage: () {
                      if (!widget.audioStageOpen.value) {
                        widget.onExpandAudioStage();
                      }
                    },
                    onReturnToInternal: () {
                      if (widget.audioStageOpen.value) {
                        widget.onCloseAudioStage();
                      }
                    },
                    onClose: () {
                      if (widget.audioStageOpen.value) {
                        widget.onCloseAudioStage();
                      }
                    },
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// 构建常驻应用根层的音视频悬浮小窗与系统桥接层（含 16:9 跨页悬浮视频小窗、迷你音频条与 Android 音频焦点/PiP 联动）。
Widget buildHostFloatingPlaybackOverlay({
  required FeatureRegistry registry,
  required KonataPlatform platform,
  required bool videoStageOpen,
  required bool audioStageOpen,
  required ValueChanged<FloatingMiniPlayerKind> onActiveMiniKindChanged,
  required ExpandVideoStageCallback onExpandVideoStage,
  required VoidCallback onExpandAudioStage,
  AndroidAudioFocusPort? androidAudioFocusPort,
  AndroidPipPort? androidPipPort,
}) {
  return _HostFloatingPlaybackOverlay(
    registry: registry,
    platform: platform,
    videoStageOpen: videoStageOpen,
    audioStageOpen: audioStageOpen,
    onActiveMiniKindChanged: onActiveMiniKindChanged,
    onExpandVideoStage: onExpandVideoStage,
    onExpandAudioStage: onExpandAudioStage,
    androidAudioFocusPort: androidAudioFocusPort,
    androidPipPort: androidPipPort,
  );
}

final class _HostFloatingPlaybackOverlay extends ConsumerStatefulWidget {
  const _HostFloatingPlaybackOverlay({
    required this.registry,
    required this.platform,
    required this.videoStageOpen,
    required this.audioStageOpen,
    required this.onActiveMiniKindChanged,
    required this.onExpandVideoStage,
    required this.onExpandAudioStage,
    this.androidAudioFocusPort,
    this.androidPipPort,
  });

  final FeatureRegistry registry;
  final KonataPlatform platform;
  final bool videoStageOpen;
  final bool audioStageOpen;
  final ValueChanged<FloatingMiniPlayerKind> onActiveMiniKindChanged;
  final ExpandVideoStageCallback onExpandVideoStage;
  final VoidCallback onExpandAudioStage;
  final AndroidAudioFocusPort? androidAudioFocusPort;
  final AndroidPipPort? androidPipPort;

  @override
  ConsumerState<_HostFloatingPlaybackOverlay> createState() =>
      _HostFloatingPlaybackOverlayState();
}

final class _HostFloatingPlaybackOverlayState
    extends ConsumerState<_HostFloatingPlaybackOverlay>
    with WidgetsBindingObserver {
  ActiveVideoSessionManager? _videoManager;
  AudioPlaybackController? _audioController;
  FloatingMiniPlayerKind _lastNotifiedMiniKind = FloatingMiniPlayerKind.none;

  PlaybackAudioFocusCoordinator? _audioFocus;
  VideoPlaybackController? _duckedVideo;

  @override
  void initState() {
    super.initState();
    _bindAudioFocus();
    _bindControllers();
    WidgetsBinding.instance.addObserver(this);
  }

  Future<void> _saveActiveProgress() async {
    final video = _videoManager?.controller;
    final audio = _audioController;
    await Future.wait([
      if (video != null) video.persistBeforeSuspend(),
      if (audio != null) audio.persistBeforeSuspend(),
    ]);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_saveActiveProgress());
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    // 其他观察者仍可取消退出，不主动关闭会话或释放播放内核。
    await _saveActiveProgress();
    return AppExitResponse.exit;
  }

  @override
  void didUpdateWidget(covariant _HostFloatingPlaybackOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(
      oldWidget.androidAudioFocusPort,
      widget.androidAudioFocusPort,
    )) {
      _handleAudioFocusGain();
      _audioFocus?.dispose();
      _bindAudioFocus();
      _syncPlaybackSideEffects();
    }
    if (oldWidget.videoStageOpen != widget.videoStageOpen ||
        oldWidget.audioStageOpen != widget.audioStageOpen) {
      _syncPlaybackSideEffects();
    }
  }

  void _bindAudioFocus() {
    final port = widget.androidAudioFocusPort;
    _audioFocus = port == null
        ? null
        : PlaybackAudioFocusCoordinator(
            port: port,
            onLoss: _handleAudioFocusLoss,
            onDuck: _handleAudioFocusDuck,
            onGain: _handleAudioFocusGain,
            onDenied: _handleAudioFocusLoss,
          );
  }

  void _bindControllers() {
    if (widget.registry.containsFeature('feature_player_video')) {
      _videoManager = ref.read(activeVideoSessionManagerProvider);
      _videoManager!.addListener(_syncPlaybackSideEffects);
    }
    if (widget.registry.containsFeature('feature_player_audio')) {
      _audioController = ref.read(audioPlaybackControllerProvider);
      _audioController!.activeListenable.addListener(_syncPlaybackSideEffects);
      _audioController!.playingListenable.addListener(_syncPlaybackSideEffects);
    }
    widget.androidPipPort?.bindCallbacks(
      onPipModeChanged: (active) {
        _videoManager?.handleSystemPipModeChanged(active);
      },
      onRemoteAction: _handleAndroidPipAction,
      onPipDismissed: () {
        final manager = _videoManager;
        if (manager != null) unawaited(manager.handleSystemPipDismissed());
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncPlaybackSideEffects();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _videoManager?.removeListener(_syncPlaybackSideEffects);
    _audioController?.activeListenable.removeListener(_syncPlaybackSideEffects);
    _audioController?.playingListenable.removeListener(
      _syncPlaybackSideEffects,
    );
    widget.androidPipPort?.unbindCallbacks();
    _handleAudioFocusGain();
    _audioFocus?.dispose();
    super.dispose();
  }

  void _handleAndroidPipAction(String action) {
    final videoCtrl = _videoManager?.systemPipController;
    if (videoCtrl == null) return;
    switch (action) {
      case 'previous':
        unawaited(videoCtrl.playPreviousEpisode());
      case 'togglePlayPause':
        unawaited(videoCtrl.togglePlayPause());
      case 'next':
        unawaited(videoCtrl.playNextEpisode());
    }
  }

  void _handleAudioFocusLoss() {
    final videoCtrl = _videoManager?.controller;
    if (videoCtrl != null && videoCtrl.state.isPlaying) {
      unawaited(videoCtrl.setPlaying(false));
    }
    final audioCtrl = _audioController;
    if (audioCtrl != null && audioCtrl.playingListenable.value) {
      unawaited(audioCtrl.setPlaying(false));
    }
  }

  void _handleAudioFocusDuck() {
    final videoCtrl = _videoManager?.controller;
    if (videoCtrl != null && videoCtrl.state.isPlaying) {
      if (!identical(_duckedVideo, videoCtrl)) {
        _duckedVideo?.setAudioFocusDucked(false);
        _duckedVideo = videoCtrl;
      }
      videoCtrl.setAudioFocusDucked(true);
    }
    final audioCtrl = _audioController;
    if (audioCtrl != null && audioCtrl.playingListenable.value) {
      audioCtrl.setAudioFocusDucked(true);
    }
  }

  void _handleAudioFocusGain() {
    _duckedVideo?.setAudioFocusDucked(false);
    _duckedVideo = null;
    _audioController?.setAudioFocusDucked(false);
  }

  bool _hadVideo = false;
  bool _hadAudio = false;

  void _syncPlaybackSideEffects() {
    if (!mounted) return;
    final videoMgr = _videoManager;
    final videoCtrl = videoMgr?.controller;
    final audioCtrl = _audioController;

    final videoActive = videoMgr?.hasActiveSession == true;
    final audioActive = audioCtrl?.activeListenable.value == true;
    final stopped = (_hadVideo && !videoActive) || (_hadAudio && !audioActive);
    _hadVideo = videoActive;
    _hadAudio = audioActive;
    if (stopped && widget.registry.containsFeature('feature_sync')) {
      ref.read(syncBackupControllerProvider).notifyPlaybackStopped();
    }

    final showVideoMini =
        videoMgr != null &&
        videoMgr.shouldShowFloatingMiniPlayer &&
        !widget.videoStageOpen;
    final showAudioMini =
        audioCtrl != null &&
        audioCtrl.activeListenable.value &&
        !widget.audioStageOpen &&
        !widget.videoStageOpen &&
        videoMgr?.hasActiveSession != true;

    final nextMiniKind = showVideoMini
        ? FloatingMiniPlayerKind.video
        : (showAudioMini
              ? FloatingMiniPlayerKind.audio
              : FloatingMiniPlayerKind.none);
    if (nextMiniKind != _lastNotifiedMiniKind) {
      _lastNotifiedMiniKind = nextMiniKind;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.onActiveMiniKindChanged(nextMiniKind);
        }
      });
    }

    final videoPlaying = videoCtrl?.state.isPlaying ?? false;
    final audioPlaying = audioCtrl?.playingListenable.value ?? false;
    final anyPlaying = videoPlaying || audioPlaying;

    _audioFocus?.update(anyPlaying);

    final pipPort = widget.androidPipPort;
    if (pipPort != null) {
      final eligible =
          videoCtrl?.canAutoEnterSystemPip(
            stageExpanded:
                videoMgr?.isStageExpanded == true && widget.videoStageOpen,
          ) ??
          false;
      final aspect = PipAspectRatioPolicy.clampRational(
        videoCtrl?.state.probeStats.videoWidth ?? 0,
        videoCtrl?.state.probeStats.videoHeight ?? 0,
      );
      unawaited(
        pipPort.syncState(
          AndroidPipState(
            eligible: eligible,
            aspectNumerator: aspect.numerator,
            aspectDenominator: aspect.denominator,
            isPlaying: videoPlaying,
            canPrevious: videoCtrl?.hasPreviousEpisode ?? false,
            canNext: videoCtrl?.hasNextEpisode ?? false,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasVideo = widget.registry.containsFeature('feature_player_video');
    final hasAudio = widget.registry.containsFeature('feature_player_audio');
    final videoManager = hasVideo
        ? ref.watch(activeVideoSessionManagerProvider)
        : null;
    final audioController = hasAudio
        ? ref.watch(audioPlaybackControllerProvider)
        : null;

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        if (videoManager != null)
          ListenableBuilder(
            listenable: videoManager,
            builder: (context, _) {
              final ctrl = videoManager.controller;
              if (ctrl == null ||
                  widget.videoStageOpen ||
                  !videoManager.shouldShowFloatingMiniPlayer) {
                return const SizedBox.shrink();
              }
              final size = MediaQuery.sizeOf(context);
              final miniWidth = widget.platform == KonataPlatform.androidPhone
                  ? KonataPlaybackTokens.floatingMiniVideoLongSidePhone
                  : KonataPlaybackTokens.floatingMiniVideoWidth;
              final miniHeight = miniWidth * 9.0 / 16.0;
              const margin = KonataPlaybackTokens.floatingMiniEdgeMargin;
              final bottomClearance =
                  widget.platform == KonataPlatform.androidPhone ? 96.0 : 28.0;
              final defaultOffset = Offset(
                (size.width - miniWidth - margin).clamp(
                  margin,
                  double.infinity,
                ),
                (size.height - miniHeight - bottomClearance).clamp(
                  KonataPlaybackTokens.floatingMiniDesktopTopBarClearance,
                  double.infinity,
                ),
              );
              return VideoFloatingMiniPlayer(
                controller: ctrl,
                width: miniWidth,
                viewportSize: size,
                initialOffset: defaultOffset,
                videoSurfaceBuilder: buildSharedVideoTextureSurface,
                onExpand: () {
                  final req = videoManager.activeRequest;
                  if (req != null) {
                    widget.onExpandVideoStage(
                      req.workId,
                      req.episodeId,
                      req.variantId,
                    );
                  }
                },
                onClose: () => unawaited(videoManager.closeActiveSession()),
              );
            },
          ),
        if (audioController != null)
          ListenableBuilder(
            listenable: videoManager ?? const AlwaysStoppedAnimation(0.0),
            builder: (context, _) {
              if (videoManager?.hasActiveSession == true) {
                return const SizedBox.shrink();
              }
              return ValueListenableBuilder<bool>(
                valueListenable: audioController.activeListenable,
                builder: (context, isActive, _) {
                  if (!isActive ||
                      widget.audioStageOpen ||
                      widget.videoStageOpen) {
                    return const SizedBox.shrink();
                  }
                  return ValueListenableBuilder<bool>(
                    valueListenable:
                        audioController.desktopMiniLayoutListenable,
                    builder: (context, mini, _) {
                      if (mini) {
                        return const SizedBox.shrink();
                      }
                      return MiniAudioBar(
                        controller: audioController,
                        visible: true,
                        desktopMiniWindowSupported:
                            widget.platform == KonataPlatform.windows,
                        onExpandFullStage: widget.onExpandAudioStage,
                      );
                    },
                  );
                },
              );
            },
          ),
      ],
    );
  }
}
