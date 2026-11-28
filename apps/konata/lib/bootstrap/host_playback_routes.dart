import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'feature_manifest_registry.dart';
import 'host_video_surface.dart';

/// 尝试将当前全屏视频舞台切入跨页悬浮小窗或优雅退场（供 Android 根返回门控调用）。
Future<bool> handleFullscreenMediaBackIntercept(
  WidgetRef ref,
  FeatureRegistry registry, {
  required bool videoStageOpen,
  required bool audioStageOpen,
  required VoidCallback onPopCurrentRoute,
}) async {
  if (videoStageOpen && registry.containsFeature('feature_player_video')) {
    final manager = ref.read(activeVideoSessionManagerProvider);
    if (await manager.closeActiveSession()) onPopCurrentRoute();
    return true;
  }
  if (audioStageOpen && registry.containsFeature('feature_player_audio')) {
    onPopCurrentRoute();
    return true;
  }
  return false;
}

/// 构建作品详情页路由组件。
Widget buildWorkDetailRoutePage({
  required WorkId workId,
  String? initialTabId,
}) {
  return WorkDetailPage(workId: workId, initialTabId: initialTabId);
}

/// 构建全屏视频播放舞台路由组件（复用跨页活跃视频会话总管，收拢小窗时不销毁解码会话）。
Widget buildVideoPlayerRoutePage({
  required WorkId workId,
  EpisodeId? episodeId,
  VariantId? variantId,
  int? initialPositionSeconds,
  bool initialPlaying = true,
  bool hasAudioFeature = true,
  required VoidCallback onClosePage,
}) {
  return _HostVideoStageRoute(
    request: VideoLaunchRequest(
      workId: workId,
      episodeId: episodeId,
      variantId: variantId,
      initialPositionSeconds: initialPositionSeconds,
      initialPlaying: initialPlaying,
    ),
    hasAudioFeature: hasAudioFeature,
    onClosePage: onClosePage,
  );
}

/// 构建全屏流光音频播放舞台路由组件，并按需启动指定作品的音频队列会话。
///
/// 当 [workId] 为 `null` 时表示从悬浮迷你唱片回弹展开当前活跃音频会话，绝不重建解码流。
Widget buildAudioPlayerRoutePage({
  WorkId? workId,
  VariantId? variantId,
  int? initialCueTrackIndex,
  int? initialPositionSeconds,
  bool hasVideoFeature = true,
  required VoidCallback onClosePage,
}) {
  return _HostAudioStageRoute(
    workId: workId,
    variantId: variantId,
    initialCueTrackIndex: initialCueTrackIndex,
    initialPositionSeconds: initialPositionSeconds,
    hasVideoFeature: hasVideoFeature,
    onClosePage: onClosePage,
  );
}

/// 冷启动仅消费有效且仍精确关联到媒体库的本机恢复快照，不回退到其他分集或版本。
Future<
  ({
    WorkId workId,
    EpisodeId episodeId,
    VariantId variantId,
    int positionSeconds,
    bool isPlaying,
  })?
>
takeAndroidVideoRecovery(
  WidgetRef ref,
  FeatureRegistry registry,
  KonataPlatform platform,
) async {
  if (platform == KonataPlatform.windows ||
      !registry.containsFeature('feature_player_video')) {
    return null;
  }
  final manager = ref.read(activeVideoSessionManagerProvider);
  if (manager.hasActiveSession) return null;
  if (registry.containsFeature('feature_player_audio') &&
      ref.read(audioPlaybackControllerProvider).activeListenable.value) {
    return null;
  }
  final deps = ref.read(featurePlayerVideoDependenciesProvider);
  final store = ref.read(videoPipRecoveryStoreProvider);
  final snapshot = await store.readFreshSnapshot();
  if (snapshot == null) return null;
  final workId = WorkId.trusted(snapshot.workId);
  final episodeId = EpisodeId.trusted(snapshot.episodeId);
  final variantId = VariantId.trusted(snapshot.variantId);
  if (!snapshot.matchesLibrary(deps.databases)) {
    await store.clear();
    return null;
  } // 单次消费，避免坏资源或主动退出引发反复冷启动播放。
  await store.clear();
  return (
    workId: workId,
    episodeId: episodeId,
    variantId: variantId,
    positionSeconds: snapshot.positionSeconds,
    isPlaying: snapshot.isPlaying,
  );
}

final class _HostVideoStageRoute extends ConsumerStatefulWidget {
  const _HostVideoStageRoute({
    required this.request,
    required this.hasAudioFeature,
    required this.onClosePage,
  });

  final VideoLaunchRequest request;
  final bool hasAudioFeature;
  final VoidCallback onClosePage;

  @override
  ConsumerState<_HostVideoStageRoute> createState() =>
      _HostVideoStageRouteState();
}

final class _HostVideoStageRouteState
    extends ConsumerState<_HostVideoStageRoute> {
  late final ActiveVideoSessionManager _sessionManager;
  VideoPlaybackController? _controller;
  final Object _routeOwner = Object();

  @override
  void initState() {
    super.initState();
    _sessionManager = ref.read(activeVideoSessionManagerProvider);
    // 跨页会话会通知根层，路由首帧提交后才允许启动或恢复。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_openSession());
    });
  }

  Future<void> _openSession() async {
    try {
      final request = widget.request;
      final deps = ref.read(featurePlayerVideoDependenciesProvider);
      final active = _sessionManager.controller;
      final current = _sessionManager.activeRequest;
      final reusing =
          active != null &&
          current != null &&
          current.workId == request.workId &&
          (request.episodeId == null ||
              active.state.currentEpisode.id == request.episodeId ||
              current.episodeId == request.episodeId) &&
          (request.variantId == null ||
              active.state.currentVariant.id == request.variantId ||
              current.variantId == request.variantId);
      // 暂停态冷恢复、小窗回弹及移动端始终保持内置会话语义。
      if (!reusing &&
          request.initialPlaying &&
          deps.platform == KonataPlatform.windows &&
          ref
                  .read(videoPlaybackPreferencesStoreProvider)
                  .read()
                  .preferredEngine ==
              PreferredPlaybackEngine.desktopRelay) {
        final service = ref.read(detailExternalVideoProvider);
        final bundle =
            request.initialBundle ??
            await VideoBundleLoader.load(
              databases: deps.databases,
              workId: request.workId,
            );
        if (!mounted) return;
        if (service == null || bundle == null || bundle.variants.isEmpty) {
          showKonataToast(context, '外部播放器不可用或没有可播放的视频，请检查设置', isError: true);
          widget.onClosePage();
          return;
        }
        final target = VideoSeriesHelper.resolveInitialTarget(bundle, request);
        // 明确指定的历史目标失效时不得回退到另一文件。
        if ((request.episodeId != null &&
                target.episode.id != request.episodeId) ||
            (request.variantId != null &&
                target.variant.id != request.variantId)) {
          showKonataToast(context, '指定视频文件已不存在，请重新选择', isError: true);
          widget.onClosePage();
          return;
        }
        final result = await service.launch(
          workId: target.episode.workId,
          episodeId: target.episode.id,
          variantId: target.variant.id,
          initialPositionSeconds: request.initialPositionSeconds,
        );
        if (mounted) {
          showKonataToast(context, result.message, isError: !result.launched);
          widget.onClosePage();
        }
        return;
      }
      if (widget.hasAudioFeature) {
        await ref.read(audioPlaybackControllerProvider).pauseForVideoSession();
      }
      if (!mounted) return;
      final controller = await _sessionManager.openOrReuseSession(
        widget.request,
        routeOwner: _routeOwner,
      );
      if (!mounted) {
        _sessionManager.handleStageRoutePopped(_routeOwner);
        return;
      }
      setState(() => _controller = controller);
    } catch (_) {
      if (mounted) {
        showKonataToast(context, '无法打开播放器，请重试', isError: true);
        widget.onClosePage();
      }
    }
  }

  @override
  void dispose() {
    // 路由卸载仍处于框架锁定期，退出通知移到卸载之后。
    scheduleMicrotask(
      () => _sessionManager.handleStageRoutePopped(_routeOwner),
    );
    super.dispose();
  }

  Future<void> _collapseToMini() async {
    await _sessionManager.collapseToFloatingMini();
    if (mounted && _controller?.state.miniMode == VideoMiniMode.floating) {
      widget.onClosePage();
    }
  }

  Future<void> _closeAndPop() async {
    final closed = await _sessionManager.closeActiveSession();
    if (mounted && closed) {
      widget.onClosePage();
    }
  }

  @override
  Widget build(BuildContext context) {
    final deps = ref.watch(featurePlayerVideoDependenciesProvider);
    final controller = _controller;
    if (controller == null) {
      return const ColoredBox(color: KonataPlaybackTokens.cinemaPureBlack);
    }
    return ListenableBuilder(
      listenable: controller,
      builder: (context, child) => PopScope(
        canPop: controller.state.layoutMiniMode != VideoMiniMode.desktop,
        child: child!,
      ),
      child: EmbeddedVideoPage(
        request: widget.request,
        controller: controller,
        playerSidePanels: deps.playerSidePanels,
        videoSurfaceBuilder: buildSharedVideoTextureSurface,
        onClose: () => unawaited(_closeAndPop()),
        onEnterMiniPlayer: () => unawaited(_collapseToMini()),
      ),
    );
  }
}

final class _HostAudioStageRoute extends ConsumerStatefulWidget {
  const _HostAudioStageRoute({
    this.workId,
    this.variantId,
    this.initialCueTrackIndex,
    this.initialPositionSeconds,
    required this.hasVideoFeature,
    required this.onClosePage,
  });

  final WorkId? workId;
  final VariantId? variantId;
  final int? initialCueTrackIndex;
  final int? initialPositionSeconds;
  final bool hasVideoFeature;
  final VoidCallback onClosePage;

  @override
  ConsumerState<_HostAudioStageRoute> createState() =>
      _HostAudioStageRouteState();
}

final class _HostAudioStageRouteState
    extends ConsumerState<_HostAudioStageRoute> {
  bool _launched = false;

  @override
  void initState() {
    super.initState();
    if (widget.workId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _launched) return;
        _launched = true;
        unawaited(_startAudioSession());
      });
    }
  }

  Future<void> _startAudioSession() async {
    final targetWorkId = widget.workId;
    if (targetWorkId == null) return;
    final deps = ref.read(featurePlayerAudioDependenciesProvider);
    final databases = deps.database;
    if (databases == null) return;
    final work = databases.library.works.findById(targetWorkId);
    if (work == null) return;
    final variants = databases.library.mediaVariants.listByWork(targetWorkId);
    final sources = await databases.library.createReadPort().listMediaSources();
    MediaVariantRecord? initialVariant;
    if (widget.variantId != null) {
      for (final variant in variants) {
        if (variant.id == widget.variantId) {
          initialVariant = variant;
          break;
        }
      }
    }
    if (!mounted) return;
    // 历史续播不应在目标文件失效时把旧断点应用到其它曲目。
    if ((widget.variantId != null ||
            widget.initialPositionSeconds != null ||
            widget.initialCueTrackIndex != null) &&
        (initialVariant == null ||
            initialVariant.isDeleted ||
            initialVariant.assetKind != AssetKind.cdAlbum)) {
      showKonataToast(context, '未找到对应 CD 音频文件', isError: true);
      widget.onClosePage();
      return;
    }
    if (widget.hasVideoFeature) {
      final videoMgr = ref.read(activeVideoSessionManagerProvider);
      if (videoMgr.hasActiveSession) {
        // 启动独立音乐会话前先有序释放既有视频会话及其桌面渲染表面，避免残留失效悬浮视频小窗。
        if (!await videoMgr.closeActiveSession()) return;
      }
    }
    if (!mounted) return;
    final controller = ref.read(audioPlaybackControllerProvider);
    if (deps.platform == KonataPlatform.windows &&
        ref.read(audioPlaybackPrefsRepoProvider).read().preferredAudioEngine ==
            PreferredPlaybackEngine.desktopRelay) {
      try {
        Future<LaunchPlaybackResult?> launch({
          bool allowWithoutBeefweb = false,
        }) => controller.relayCdCollectionToDesktop(
          work: work,
          variants: variants,
          sources: sources,
          initialVariant: initialVariant,
          initialCueTrackIndex: widget.initialCueTrackIndex,
          startPositionSeconds: widget.initialPositionSeconds?.toDouble(),
          allowWithoutBeefweb: allowWithoutBeefweb,
        );
        var result = await launch();
        if (!mounted) return;
        if (result?.requiresBeefwebPrompt == true) {
          final proceed = await confirmFoobarWithoutBeefweb(context);
          if (!mounted) return;
          if (proceed != true) {
            widget.onClosePage();
            return;
          }
          result = await launch(allowWithoutBeefweb: true);
        }
        if (mounted) {
          showKonataToast(
            context,
            result?.message ?? '外部播放器不可用',
            isError: result?.launched != true,
          );
          widget.onClosePage();
        }
      } catch (_) {
        if (mounted) {
          showKonataToast(context, '外部音频启动失败，请检查播放器配置', isError: true);
          widget.onClosePage();
        }
      }
      return;
    }
    await controller.playCdCollection(
      work: work,
      variants: variants,
      sources: sources,
      initialVariant: initialVariant,
      initialCueTrackIndex: widget.initialCueTrackIndex,
      startPositionSeconds: widget.initialPositionSeconds?.toDouble(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final deps = ref.watch(featurePlayerAudioDependenciesProvider);
    final controller = ref.watch(audioPlaybackControllerProvider);
    final paletteCache = ref.watch(artworkPaletteCacheProvider);
    final alignmentCache = ref.watch(smartCoverAlignmentCacheProvider);
    return ImmersiveAudioPage(
      controller: controller,
      paletteCache: paletteCache,
      alignmentCache: alignmentCache,
      lyricsViewportBuilder: deps.lyricsViewportBuilder,
      extraSidePanels: deps.extraSidePanels,
      platform: deps.platform,
      desktopRelayAvailable: deps.desktopRelayGateway != null,
      desktopMiniWindowSupported: deps.platform == KonataPlatform.windows,
      desktopMiniHostedExternally: deps.platform == KonataPlatform.windows,
      onMinimizeToMiniBar: widget.onClosePage,
      onClosePage: widget.onClosePage,
    );
  }
}
