import 'dart:async';
import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/data.dart';
import '../state/state.dart';

part 'audio_playback_progress.dart';

/// 沉浸式音频舞台底部 Salt 超轻烟熏玻璃隐形播控胶囊。
class AudioPlaybackCapsule extends StatelessWidget {
  /// 构造沉浸音频控制胶囊。
  const AudioPlaybackCapsule({
    super.key,
    required this.controller,
    required this.snapshot,
    required this.platform,
    required this.sidePanels,
    required this.onToggleQueue,

    required this.onOpenSidePanel,
    this.onRelayToDesktop,
    this.onToggleDesktopMini,
    this.isQueueOpen = false,
    this.activeSidePanelId,
    this.compact = false,
  });

  /// 音频播放控制器。
  final AudioPlaybackController controller;

  /// 低频不可变会话快照。
  final AudioPlaybackSnapshot snapshot;

  /// 宿主平台决定触控尺寸与音量入口，不以屏幕宽度推断平台。
  final KonataPlatform platform;

  /// 按 `PlayerMediaMode.audio` 过滤后的声明式扩展侧栏按钮。
  final List<PlayerSidePanelContribution> sidePanels;

  /// 开关队列侧栏或底部队列弹窗回调。
  final VoidCallback onToggleQueue;

  /// 点击打开外部扩展侧栏回调。
  final ValueChanged<PlayerSidePanelContribution> onOpenSidePanel;

  /// 桌面端外发接力回调（非空时显示接力按钮）。
  final VoidCallback? onRelayToDesktop;

  /// 桌面端切换顶置迷你窗回调。
  final VoidCallback? onToggleDesktopMini;

  /// 当前是否正展开队列面板。
  final bool isQueueOpen;

  /// 当前正打开的扩展侧栏标识。
  final String? activeSidePanelId;

  /// 紧凑宽度模式（适配独立紧凑视图）。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final loopIcon = switch (snapshot.loopMode) {
      AudioLoopMode.sequence => Icons.trending_flat_rounded,
      AudioLoopMode.loopAll => Icons.repeat_rounded,
      AudioLoopMode.loopOne => Icons.repeat_one_rounded,
      AudioLoopMode.shuffle => Icons.shuffle_rounded,
    };
    final loopTooltip = switch (snapshot.loopMode) {
      AudioLoopMode.sequence => '顺序播放',
      AudioLoopMode.loopAll => '列表循环',
      AudioLoopMode.loopOne => '单曲循环',
      AudioLoopMode.shuffle => '随机播放',
    };
    final loopActive = snapshot.loopMode != AudioLoopMode.sequence;
    final quickSidePanels = sidePanels
        .where((panel) => panel.id != 'lyrics_control')
        .toList(growable: false);

    if (compact) {
      return KonataGlassCapsule(
        key: const ValueKey('audio_compact_glass_capsule'),
        radius: 24,
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
        backdropFilter: KonataTheme.blurFilterOverlay,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AudioLeafDurationScrubber(
              key: ValueKey(snapshot.currentItem?.itemId),
              positionListenable: controller.positionListenable,
              durationListenable: controller.durationListenable,
              onSeekTo: controller.seekToTrackPosition,
              compact: true,
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                KonataCapsuleIconButton(
                  icon: loopIcon,
                  tooltip: loopTooltip,
                  color: loopActive ? p.textPrimary : p.textMuted,
                  showHoverBackground: false,
                  onTap: controller.cycleLoopMode,
                  size: 18,
                  fixedSize: 34.0,
                ),
                KonataCapsuleIconButton(
                  icon: Icons.skip_previous_rounded,
                  tooltip: '上一曲',
                  color: p.textSecondary,
                  onTap: () => unawaited(controller.previous()),
                  size: 24,
                  fixedSize: 40.0,
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: controller.playingListenable,
                  builder: (context, playing, _) => KonataCapsuleIconButton(
                    key: const ValueKey('audio_compact_play_pause_button'),
                    icon: playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    tooltip: playing ? '暂停' : '继续播放',
                    color: p.textPrimary,
                    fixedSize: 46,
                    size: 26,
                    showHoverBackground: false,
                    onTap: () => unawaited(controller.togglePlayPause()),
                  ),
                ),
                KonataCapsuleIconButton(
                  icon: Icons.skip_next_rounded,
                  tooltip: '下一曲',
                  color: p.textSecondary,
                  onTap: () => unawaited(controller.next(manual: true)),
                  size: 24,
                  fixedSize: 40.0,
                ),
                KonataCapsuleIconButton(
                  icon: isQueueOpen
                      ? Icons.lyrics_outlined
                      : Icons.queue_music_rounded,
                  tooltip: isQueueOpen ? '歌词' : '播放队列',
                  color: p.textSecondary,
                  showHoverBackground: false,
                  onTap: onToggleQueue,
                  size: 18,
                  fixedSize: 34.0,
                ),
              ],
            ),
          ],
        ),
      );
    }

    final touch = platform != KonataPlatform.windows;
    final title = snapshot.currentItem?.title ?? '未选择音轨';
    final spec = snapshot.formattedAudioSpec;
    final hasExtraActions =
        quickSidePanels.isNotEmpty ||
        onRelayToDesktop != null ||
        onToggleDesktopMini != null;
    return LayoutBuilder(
      builder: (context, constraints) {
        final gap = constraints.maxWidth < 640 ? 4.0 : 8.0;
        final controlsWidth = touch ? 256.0 : 229.0;
        final metadataWidth =
            constraints.maxWidth - 38 - controlsWidth - 3 * gap;
        return KonataGlassCapsule(
          key: const ValueKey('salt_smoke_playback_capsule'),
          radius: 999,
          showShadow: true,
          backdropFilter: KonataTheme.blurFilterOverlay,
          child: Stack(
            children: [
              // 在浅色播控的原玻璃上补一层轻衬，保留外缘描边与进度线。
              if (!p.isDark)
                Positioned.fill(
                  left: 1,
                  top: 1,
                  right: 1,
                  bottom: 1,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: p.elevatedSurface.withValues(alpha: .22),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 18, 10),
                child: Row(
                  children: [
                    Expanded(
                      flex: 2,
                      child: KonataTooltip(
                        message: title,
                        child: Text(
                          title,
                          key: const ValueKey('audio_track_heading_title'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: p.textPrimary,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(width: gap),
                    _LeafCapsuleClock(
                      key: const ValueKey('audio_capsule_clock'),
                      positionListenable: controller.positionListenable,
                      durationListenable: controller.durationListenable,
                      metadataWidth: metadataWidth,
                    ),
                    SizedBox(width: gap),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        KonataCapsuleIconButton(
                          icon: loopIcon,
                          tooltip: loopTooltip,
                          color: loopActive ? p.textPrimary : p.textMuted,
                          showHoverBackground: false,
                          onTap: controller.cycleLoopMode,
                          size: 18,
                          fixedSize: touch ? 48 : 34,
                        ),
                        const SizedBox(width: 4),
                        KonataCapsuleIconButton(
                          icon: Icons.skip_previous_rounded,
                          tooltip: '上一曲',
                          color: p.textSecondary,
                          onTap: () => unawaited(controller.previous()),
                          size: 22,
                          fixedSize: touch ? 48 : 38,
                        ),
                        const SizedBox(width: 6),
                        ValueListenableBuilder<bool>(
                          valueListenable: controller.playingListenable,
                          builder: (context, playing, _) =>
                              KonataCapsuleIconButton(
                                key: const ValueKey(
                                  'audio_desktop_play_pause_button',
                                ),
                                showHoverBackground: false,
                                icon: playing
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                tooltip: playing ? '暂停' : '播放',
                                color: p.textPrimary,
                                fixedSize: touch ? 48 : 40,
                                size: 24,
                                onTap: () =>
                                    unawaited(controller.togglePlayPause()),
                              ),
                        ),
                        const SizedBox(width: 6),
                        KonataCapsuleIconButton(
                          icon: Icons.skip_next_rounded,
                          tooltip: '下一曲',
                          color: p.textSecondary,
                          onTap: () => unawaited(controller.next(manual: true)),
                          size: 22,
                          fixedSize: touch ? 48 : 38,
                        ),
                        KonataCapsuleIconButton(
                          key: const ValueKey('audio_desktop_queue_button'),
                          icon: isQueueOpen
                              ? Icons.lyrics_outlined
                              : Icons.queue_music_rounded,
                          tooltip: isQueueOpen ? '歌词' : '播放队列',
                          color: p.textPrimary,
                          fixedSize: touch ? 48 : 34,
                          size: 19,
                          showHoverBackground: false,
                          onTap: onToggleQueue,
                        ),
                        if (!touch)
                          ValueListenableBuilder(
                            valueListenable: controller.volumeListenable,
                            builder: (context, level, _) => KonataVolumeControl(
                              volume: level.volume / 100.0,
                              isMuted: level.isMuted,
                              onVolumeChanged: (v) =>
                                  unawaited(controller.setVolume(v * 100.0)),
                              onToggleMute: () =>
                                  unawaited(controller.toggleMute()),
                            ),
                          ),
                      ],
                    ),
                    SizedBox(width: gap),
                    Expanded(
                      flex: 3,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          if (hasExtraActions)
                            Expanded(
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    for (final panel in quickSidePanels)
                                      KonataCapsuleIconButton(
                                        icon: KonataIconRegistry.resolve(
                                          panel.iconKey,
                                        ),
                                        tooltip: panel.label,
                                        color: p.textSecondary,
                                        highlighted:
                                            activeSidePanelId == panel.id,
                                        size: 18,
                                        fixedSize: touch ? 48 : 34,
                                        onTap: () => onOpenSidePanel(panel),
                                      ),
                                    if (onRelayToDesktop != null)
                                      KonataCapsuleIconButton(
                                        icon: Icons.open_in_new_rounded,
                                        tooltip: '外部播放器',
                                        color: p.textSecondary,
                                        size: 18,
                                        fixedSize: 34,
                                        onTap: onRelayToDesktop,
                                      ),
                                    if (onToggleDesktopMini != null)
                                      KonataCapsuleIconButton(
                                        icon: snapshot.layoutDesktopMiniWindow
                                            ? Icons.open_in_full_rounded
                                            : Icons
                                                  .picture_in_picture_alt_rounded,
                                        tooltip:
                                            snapshot.layoutDesktopMiniWindow
                                            ? '恢复窗口'
                                            : '桌面小窗',
                                        color: p.textSecondary,
                                        highlighted:
                                            snapshot.layoutDesktopMiniWindow,
                                        size: 18,
                                        fixedSize: 34,
                                        onTap: onToggleDesktopMini,
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          if (spec.isNotEmpty)
                            Flexible(
                              child: KonataTooltip(
                                message: snapshot.audioSpecDescription,
                                child: KonataSpecBadge(
                                  key: const ValueKey('audio_format_badge'),
                                  label: spec,
                                  highlighted: snapshot
                                      .audiophilePlan
                                      .safetyLimiterEngaged,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              // 顶边进度线保持在胶囊原有边缘，独立监听与定位行为不变。
              Positioned(
                left: 30,
                right: 30,
                top: 0,
                child: AudioLeafDurationScrubber._topEdge(
                  key: ValueKey(snapshot.currentItem?.itemId),
                  positionListenable: controller.positionListenable,
                  durationListenable: controller.durationListenable,
                  onSeekTo: controller.seekToTrackPosition,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
