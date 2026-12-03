import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/data.dart';
import '../state/state.dart';
import 'audio_aurora_backdrop.dart';
import 'audio_lyrics_slot.dart';
import 'immersive_audio_queue_and_safety.dart';

// 单栏与双栏均从可容纳倒影的净边长等比留白，不缩小外部舞台和交互热区。
const double _stageCoverScale = .85;

/// 音频舞台右侧面板展示标签页枚举。
enum AudioStageRightTab {
  /// 沉浸滚动歌词面板。
  lyrics,

  /// 专辑曲目队列与 `.cue` 分轨清单面板。
  queue,
}

/// 渲染可选外挂歌词视口；若未注入歌词模块，则退化为安静独立的音轨元数据视图，绝不报错。
class AudioLyricsSlotPane extends StatelessWidget {
  /// 创建可插拔歌词渲染槽位。
  const AudioLyricsSlotPane({
    super.key,
    required this.controller,
    required this.snapshot,
    this.lyricsViewportBuilder,
    this.compact = false,
    this.centerAligned = false,
    this.onTapEmptyArea,
  });

  final AudioPlaybackController controller;
  final AudioPlaybackSnapshot snapshot;
  final AudioLyricsViewportBuilder? lyricsViewportBuilder;
  final bool compact;
  final bool centerAligned;
  final VoidCallback? onTapEmptyArea;

  @override
  Widget build(BuildContext context) {
    final current = snapshot.currentItem;
    if (lyricsViewportBuilder != null && current != null) {
      return lyricsViewportBuilder!(
        context,
        AudioLyricsViewportContext(
          trackKey: current.itemId,
          positionListenable: controller.positionListenable,
          isPlayingListenable: controller.playingListenable,
          onSeekTo: controller.seekToTrackPosition,
          compact: compact,
          centerAligned: centerAligned,
          onTapEmptyArea: onTapEmptyArea,
        ),
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: onTapEmptyArea,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.music_note_rounded,
                size: compact ? 30 : 38,
                color: Colors.white.withValues(alpha: 0.42),
              ),
              const SizedBox(height: 12),
              Text(
                current?.title ?? '等待音频曲目装填',
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.88),
                  fontSize: compact ? 15 : 18,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (current != null &&
                  (current.artist.isNotEmpty || current.album.isNotEmpty)) ...[
                const SizedBox(height: 6),
                Text(
                  [
                    if (current.artist.isNotEmpty) current.artist,
                    if (current.album.isNotEmpty) current.album,
                  ].join(' · '),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.60),
                    fontSize: compact ? 12.5 : 13.5,
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Text(
                '当前处于纯音频独立舞台（未接入实时歌词视图插件）',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.42),
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 桌面与平板横屏双栏舞台：左侧占比更大的无硬白边 1:1 封面与水面倒影，右侧大空气感纯白歌词与一键切换队列。
class DesktopAudioDualStage extends StatelessWidget {
  /// 构造桌面双栏舞台。
  const DesktopAudioDualStage({
    super.key,
    required this.controller,
    required this.snapshot,
    required this.alignmentCache,
    required this.rightTab,
    this.lyricsViewportBuilder,
  });

  /// 核心音频播放控制器。
  final AudioPlaybackController controller;

  /// 当前音频会话不可变快照。
  final AudioPlaybackSnapshot snapshot;

  /// 智能构图对齐缓存。
  final SmartCoverAlignmentCache alignmentCache;

  /// 右栏当前展示模式（歌词或队列）。
  final AudioStageRightTab rightTab;

  /// 可选外部歌词视口构建器。
  final AudioLyricsViewportBuilder? lyricsViewportBuilder;
  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final hGap = (constraints.maxWidth * 0.032).clamp(22.0, 48.0);
        final hPad = (constraints.maxWidth * 0.038).clamp(24.0, 52.0);
        final coverWidth = (constraints.maxWidth - hPad * 2 - hGap) * .46;
        final coverHeight = math.max(0.0, constraints.maxHeight - 20) / 1.24;
        final fittedCoverSize = math.max(
          0.0,
          math.min(460.0, math.min(coverWidth, coverHeight)),
        );
        final coverSize = fittedCoverSize * _stageCoverScale;
        final reflectionH = coverSize * .24;
        return Padding(
          padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 10),
          child: Row(
            children: [
              // 左侧：大占比无硬白边专辑封面 + 水面倒影 + 精炼元数据。
              Expanded(
                flex: 46,
                child: Center(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ImmersiveCoverWithReflection(
                          cover: snapshot.cover,
                          coverKey: snapshot.coverVariantTag,
                          alignmentCache: alignmentCache,
                          size: coverSize,
                          borderRadius: 14.0,
                          reflectionHeight: reflectionH,
                          showBorder: false,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              SizedBox(width: hGap),
              // 右侧：大空气感纯白逐字歌词与一键切换播放队列。
              Expanded(
                flex: 54,
                child: Column(
                  children: [
                    Expanded(
                      child: AnimatedSwitcher(
                        duration: KonataTheme.motionStandard,
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeInCubic,
                        child: rightTab == AudioStageRightTab.lyrics
                            ? AudioLyricsSlotPane(
                                key: const ValueKey(
                                  'audio_desktop_lyrics_stage',
                                ),
                                controller: controller,
                                snapshot: snapshot,
                                lyricsViewportBuilder: lyricsViewportBuilder,
                              )
                            : AudioQueueListView(
                                key: const ValueKey(
                                  'audio_desktop_queue_stage',
                                ),
                                controller: controller,
                                snapshot: snapshot,
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 单栏舞台（竖屏或无法容纳双栏的视口）：支持封面态与居中歌词态切换。
class PortraitPhoneAudioStage extends StatelessWidget {
  /// 构造竖屏舞台。
  const PortraitPhoneAudioStage({
    super.key,
    required this.controller,
    required this.snapshot,
    required this.alignmentCache,
    required this.showingLyrics,
    required this.onToggleShowLyrics,
    this.lyricsViewportBuilder,
    this.isTabletPortrait = false,
  });

  /// 核心音频播放控制器。
  final AudioPlaybackController controller;

  /// 当前音频会话不可变快照。
  final AudioPlaybackSnapshot snapshot;

  /// 智能构图对齐缓存。
  final SmartCoverAlignmentCache alignmentCache;

  /// 当前是否正显示居中歌词视口。
  final bool showingLyrics;

  /// 封面与歌词视图切换回调。
  final VoidCallback onToggleShowLyrics;

  /// 可选外部歌词视口构建器。
  final AudioLyricsViewportBuilder? lyricsViewportBuilder;

  /// 是否处于平板竖屏高宽口模式（适当放大封面与水平留白）。
  final bool isTabletPortrait;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final pad = isTabletPortrait ? 48.0 : 24.0;
        final fittedCoverSize = math.max(
          0.0,
          math.min(
            isTabletPortrait ? 460.0 : 380.0,
            math.min(
              constraints.maxWidth - pad * 2,
              (constraints.maxHeight - 16) / 1.2,
            ),
          ),
        );
        final coverSize = fittedCoverSize * _stageCoverScale;
        final reflectionH = coverSize * .2;
        return AnimatedSwitcher(
          duration: const Duration(milliseconds: 260),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          child: showingLyrics
              ? Padding(
                  key: const ValueKey('portrait_lyrics'),
                  padding: EdgeInsets.symmetric(
                    horizontal: isTabletPortrait ? 44 : 18,
                    vertical: 4,
                  ),
                  child: AudioLyricsSlotPane(
                    controller: controller,
                    snapshot: snapshot,
                    lyricsViewportBuilder: lyricsViewportBuilder,
                    centerAligned: true,
                    onTapEmptyArea: onToggleShowLyrics,
                  ),
                )
              : GestureDetector(
                  key: const ValueKey('portrait_cover'),
                  behavior: HitTestBehavior.opaque,
                  onTap: onToggleShowLyrics,
                  child: Center(
                    child: SingleChildScrollView(
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: isTabletPortrait ? 48 : 24,
                          vertical: 8,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ImmersiveCoverWithReflection(
                              cover: snapshot.cover,
                              coverKey: snapshot.coverVariantTag,
                              alignmentCache: alignmentCache,
                              size: coverSize,
                              borderRadius: 14.0,
                              reflectionHeight: reflectionH,
                              showBorder: false,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }
}

/// 竖屏播控信息与进度轨道共用宽度，长曲名保持单行并提供完整标题提示。
class AudioTrackHeading extends StatelessWidget {
  const AudioTrackHeading({super.key, required this.snapshot});

  final AudioPlaybackSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final title = snapshot.currentItem?.title ?? '未选择音轨';
    final spec = snapshot.formattedAudioSpec;
    final theme = Theme.of(context);
    return LayoutBuilder(
      key: const ValueKey('audio_track_heading'),
      builder: (context, constraints) => Row(
        children: [
          Expanded(
            child: Theme(
              data: theme.copyWith(
                tooltipTheme: theme.tooltipTheme.copyWith(
                  preferBelow: false,
                  triggerMode: TooltipTriggerMode.longPress,
                  margin: const EdgeInsets.symmetric(horizontal: 12),
                ),
              ),
              child: KonataTooltip(
                message: title,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                constraints: const BoxConstraints(maxWidth: 420),
                textStyle: theme.textTheme.bodyMedium?.copyWith(
                  color: KonataTheme.tooltipTextColor(context.palette),
                  fontSize: KonataTheme.fontSizeCaption,
                  fontWeight: FontWeight.w500,
                  height: 1.35,
                ),
                decoration: BoxDecoration(
                  color: KonataTheme.tooltipSurface(context.palette),
                  borderRadius: KonataTheme.borderRadiusSm,
                  border: Border.all(
                    color: KonataTheme.tooltipBorder(context.palette),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: KonataTheme.tooltipShadow(context.palette),
                      blurRadius: 16,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Text(
                  title,
                  key: const ValueKey('audio_track_heading_title'),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .96),
                    fontSize: 19.5,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                  ),
                ),
              ),
            ),
          ),
          if (spec.isNotEmpty) ...[
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth * .55),
              child: KonataTooltip(
                message: snapshot.audioSpecDescription,
                child: KonataSpecBadge(
                  key: const ValueKey('audio_portrait_format_badge'),
                  label: spec,
                  highlighted: snapshot.audiophilePlan.safetyLimiterEngaged,
                  darkOverlay: true,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
