part of 'embedded_video_overlays.dart';

enum _VideoHudSlot { top, bottom, probe }

/// 在同一次布局内先测实胶囊，再把统计限制在它们之间；自隐时直接回到安全左上。
class _VideoHudLayout extends MultiChildLayoutDelegate {
  _VideoHudLayout({
    required this.horizontalInset,
    required this.topInset,
    required this.bottomInset,
    required this.probeInsets,
  });

  final double horizontalInset;
  final double topInset;
  final double bottomInset;
  final EdgeInsets probeInsets;

  @override
  void performLayout(Size size) {
    const chromeGap = 8.0;
    const safeGap = 12.0;
    final controlsWidth = math.max(0.0, size.width - 2 * horizontalInset);
    var probeTop = probeInsets.top + safeGap;
    var probeBottom = size.height - probeInsets.bottom - safeGap;
    if (hasChild(_VideoHudSlot.top)) {
      final topSize = layoutChild(_VideoHudSlot.top, BoxConstraints.tightFor(width: controlsWidth));
      positionChild(_VideoHudSlot.top, Offset(horizontalInset, topInset));
      probeTop = math.max(probeTop, topInset + topSize.height + chromeGap);
    }
    if (hasChild(_VideoHudSlot.bottom)) {
      final bottomSize = layoutChild(_VideoHudSlot.bottom, BoxConstraints(maxWidth: controlsWidth));
      final bottomTop = size.height - bottomInset - bottomSize.height;
      positionChild(_VideoHudSlot.bottom, Offset((size.width - bottomSize.width) / 2, bottomTop));
      probeBottom = math.min(probeBottom, bottomTop - chromeGap);
    }
    if (hasChild(_VideoHudSlot.probe)) {
      final left = probeInsets.left + safeGap;
      final right = size.width - probeInsets.right - safeGap;
      layoutChild(
        _VideoHudSlot.probe,
        BoxConstraints(maxWidth: math.max(0.0, right - left), maxHeight: math.max(0.0, probeBottom - probeTop)),
      );
      positionChild(_VideoHudSlot.probe, Offset(left, probeTop));
    }
  }

  @override
  bool shouldRelayout(_VideoHudLayout oldDelegate) =>
      horizontalInset != oldDelegate.horizontalInset ||
      topInset != oldDelegate.topInset ||
      bottomInset != oldDelegate.bottomInset ||
      probeInsets != oldDelegate.probeInsets;
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    super.key,
    required this.title,
    required this.state,
    required this.isTouchPlatform,
    required this.onBack,
    required this.onCollapseToMini,
    required this.onEnterMini,
    required this.onToggleAudioOnly,
    required this.onToggleProbe,
    required this.onOpenFullProbe,
    required this.fullProbeFocusNode,
    required this.onOpenVideoSettings,
    required this.onLaunchExternal,
    required this.hasExternalRelay,
  });

  final String title;
  final VideoPlaybackState state;
  final bool isTouchPlatform;
  final VoidCallback onBack;
  final VoidCallback? onCollapseToMini;
  final VoidCallback onEnterMini;
  final VoidCallback onToggleAudioOnly;
  final VoidCallback onToggleProbe;
  final VoidCallback onOpenFullProbe;
  final FocusNode? fullProbeFocusNode;
  final VoidCallback onOpenVideoSettings;
  final VoidCallback onLaunchExternal;
  final bool hasExternalRelay;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final fg = p.textPrimary;

    final probeRes = PlaybackFormatters.formatResolutionBadge(
      state.probeStats.videoWidth,
      state.probeStats.videoHeight,
    );
    final resBadge = probeRes.isNotEmpty ? probeRes : (state.currentVariant.resolution ?? '').trim();

    final rawCodec = state.probeStats.videoCodec.isNotEmpty
        ? state.probeStats.videoCodec
        : (state.currentVariant.videoCodec ?? '');
    final codecBadge = PlaybackFormatters.formatCodecShortLabel(rawCodec);
    final probeBitDepth = PlaybackFormatters.formatVideoBitDepthLabel(
      state.probeStats.videoHwPixelFormat.isNotEmpty
          ? state.probeStats.videoHwPixelFormat
          : state.probeStats.videoPixelFormat,
    );
    final bitDepthBadge = probeBitDepth.isNotEmpty ? probeBitDepth : (state.currentVariant.bitDepth ?? '').trim();
    final codecSpecLabel = [
      if (codecBadge.isNotEmpty) codecBadge,
      if (bitDepthBadge.isNotEmpty) bitDepthBadge,
    ].join(' · ');

    final hwdecCurrent = state.probeStats.hwdecCurrent.trim();
    final hwActive = hwdecCurrent.isNotEmpty && hwdecCurrent != 'no';
    final hwdecLabel = hwActive
        ? '硬解 ($hwdecCurrent)'
        : (state.renderBackend == 'sw' ? 'SW 兼容' : (hwdecCurrent == 'no' && state.hasFirstFrame ? '软解' : ''));

    final desktopControls = KonataDesktopWindowChromeScope.buildWindowControls(context);
    final btnSize = isTouchPlatform ? 40.0 : 32.0;
    final sharedProbeAction = fullProbeFocusNode != null;
    final probeButton = KonataCapsuleIconButton(
      key: const ValueKey('video_probe_toggle_button'),
      icon: Icons.analytics_outlined,
      tooltip: sharedProbeAction ? '查看全部统计' : '详细信息',
      color: fg,
      highlighted: state.probeOverlayVisible,
      highlightColor: p.accent,
      size: 18,
      fixedSize: sharedProbeAction && isTouchPlatform ? 48.0 : btnSize,
      padding: EdgeInsets.zero,
      onTap: sharedProbeAction ? onOpenFullProbe : onToggleProbe,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final barWidth = constraints.maxWidth.isFinite ? constraints.maxWidth : 1000.0;
        final embedded = !state.isExternalRelayActive;
        final showCodecBadge = embedded && barWidth >= 520.0 && codecSpecLabel.isNotEmpty;
        final showHwdecBadge = embedded && barWidth >= 700.0 && hwdecLabel.isNotEmpty && (!isTouchPlatform || hwActive);

        return KonataGlassCapsule(
          radius: KonataTheme.radiusPill,
          showShadow: true,
          enableBackdropBlur: !isTouchPlatform || state.audioOnlyMode,
          solidBackdropColor: p.isDark ? KonataPlaybackTokens.osdSurfaceDark : null,
          padding: EdgeInsets.symmetric(
            horizontal: 10,
            // 同一步占用原来的上下留白，放大入口但不抬高整条触屏胶囊。
            vertical: sharedProbeAction && isTouchPlatform ? 0 : 4,
          ),
          child: Row(
            children: [
              if (onCollapseToMini != null)
                KonataCapsuleIconButton(
                  key: const ValueKey('video_collapse_button'),
                  icon: Icons.keyboard_arrow_down_rounded,
                  tooltip: '悬浮小窗',
                  color: fg,
                  size: 22,
                  fixedSize: btnSize,
                  padding: EdgeInsets.zero,
                  onTap: onCollapseToMini,
                ),
              KonataCapsuleIconButton(
                key: const ValueKey('video_back_button'),
                icon: onCollapseToMini != null ? Icons.close_rounded : Icons.arrow_back_rounded,
                tooltip: onCollapseToMini != null ? '关闭视频' : '返回',
                color: fg,
                size: onCollapseToMini != null ? 19 : 21,
                fixedSize: btnSize,
                padding: EdgeInsets.zero,
                onTap: onBack,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: KonataDesktopWindowChromeScope.wrapDragToMove(
                  context,
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: fg, fontSize: 14, fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (embedded && resBadge.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        KonataSpecBadge(label: resBadge, darkOverlay: true),
                      ],
                      if (showCodecBadge) ...[
                        const SizedBox(width: 6),
                        KonataSpecBadge(label: codecSpecLabel, darkOverlay: true),
                      ],
                      if (showHwdecBadge) ...[
                        const SizedBox(width: 6),
                        KonataSpecBadge(label: hwdecLabel, darkOverlay: true),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              KonataCapsuleIconButton(
                key: const ValueKey('video_mini_mode_button'),
                icon: Icons.picture_in_picture_alt_rounded,
                tooltip: isTouchPlatform ? '悬浮小窗' : '桌面小窗',
                color: fg,
                size: 18,
                fixedSize: btnSize,
                padding: EdgeInsets.zero,
                onTap: onEnterMini,
              ),
              if (embedded)
                KonataCapsuleIconButton(
                  key: const ValueKey('video_audio_only_button'),
                  icon: Icons.headphones_rounded,
                  tooltip: state.audioOnlyMode ? '恢复画面' : '纯音频模式',
                  color: fg,
                  highlighted: state.audioOnlyMode,
                  highlightColor: p.accent,
                  size: 18,
                  fixedSize: btnSize,
                  padding: EdgeInsets.zero,
                  onTap: onToggleAudioOnly,
                ),
              if (embedded && sharedProbeAction)
                Focus(
                  focusNode: fullProbeFocusNode,
                  onKeyEvent: (_, event) {
                    if (event is KeyDownEvent &&
                        (event.logicalKey == LogicalKeyboardKey.enter ||
                            event.logicalKey == LogicalKeyboardKey.space)) {
                      onOpenFullProbe();
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: Semantics(
                    label: '查看全部统计',
                    button: true,
                    excludeSemantics: true,
                    onTap: onOpenFullProbe,
                    child: ListenableBuilder(
                      listenable: fullProbeFocusNode!,
                      builder: (context, child) => DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: BoxDecoration(
                          borderRadius: KonataTheme.borderRadiusPill,
                          border: fullProbeFocusNode!.hasPrimaryFocus ? Border.all(color: p.accent, width: 1.5) : null,
                        ),
                        child: child,
                      ),
                      child: probeButton,
                    ),
                  ),
                )
              else if (embedded)
                probeButton,
              if (embedded && hasExternalRelay)
                KonataCapsuleIconButton(
                  key: const ValueKey('video_external_relay_button'),
                  icon: Icons.open_in_new_rounded,
                  tooltip: '外部播放器',
                  color: fg,
                  size: 18,
                  fixedSize: btnSize,
                  padding: EdgeInsets.zero,
                  onTap: onLaunchExternal,
                ),
              if (embedded)
                KonataCapsuleIconButton(
                  key: const ValueKey('video_top_video_sheet_button'),
                  icon: Icons.tune_rounded,
                  tooltip: '画面设置',
                  color: fg,
                  size: 18,
                  fixedSize: btnSize,
                  padding: EdgeInsets.zero,
                  onTap: onOpenVideoSettings,
                ),
              if (desktopControls != null) ...[const SizedBox(width: 6), desktopControls],
            ],
          ),
        );
      },
    );
  }
}

class _TransientNoticePill extends StatelessWidget {
  const _TransientNoticePill({required this.notice});

  final VideoTransientNotice notice;

  @override
  Widget build(BuildContext context) {
    final bgColor = notice.isError ? const Color(0xD87A1D24) : KonataPlaybackTokens.osdSurfaceDark;
    return IgnorePointer(
      child: Container(
        key: const ValueKey('video_transient_notice_pill'),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: KonataPlaybackTokens.osdBorderLight, width: 1),
        ),
        child: Text(
          notice.message,
          style: const TextStyle(color: KonataPlaybackTokens.osdTextPrimary, fontSize: 13, fontWeight: FontWeight.w500),
        ),
      ),
    );
  }
}
