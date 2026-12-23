part of 'immersive_audio_page.dart';

extension _ImmersiveAudioPageStateLayouts on _ImmersiveAudioPageState {
  Widget _buildWidescreenTopBar({
    required BuildContext context,
    required AudioPlaybackSnapshot snap,
    required AudioQueueItem? currentItem,
    required List<PlayerSidePanelContribution> sidePanels,
  }) {
    final activeChrome =
        _topChromeHovered || _menuOpen || _rightTab == AudioStageRightTab.queue || _activeSidePanel != null;
    final quickPanels = sidePanels.where((p) => p.id != 'lyrics_control').toList(growable: false);
    final windowControls = KonataDesktopWindowChromeScope.buildWindowControls(context, forceLightIcons: true);

    return MouseRegion(
      onEnter: (_) => _updateIfMounted(() => _topChromeHovered = true),
      onExit: (_) => _updateIfMounted(() => _topChromeHovered = false),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        opacity: activeChrome ? 1.0 : 0.85,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 16, 4),
          child: Row(
            children: [
              if (widget.onMinimizeToMiniBar != null) ...[
                KonataCapsuleIconButton(
                  key: const ValueKey('audio_minimize_button'),
                  icon: Icons.keyboard_arrow_down_rounded,
                  tooltip: '悬浮小窗',
                  color: Colors.white.withValues(alpha: 0.92),
                  size: 24,
                  fixedSize: 38.0,
                  onTap: widget.onMinimizeToMiniBar,
                ),
                const SizedBox(width: 6),
              ],
              if (widget.desktopMiniWindowSupported) ...[
                KonataCapsuleIconButton(
                  icon: snap.layoutDesktopMiniWindow
                      ? Icons.open_in_full_rounded
                      : Icons.picture_in_picture_alt_rounded,
                  tooltip: snap.layoutDesktopMiniWindow ? '恢复窗口' : '桌面小窗',
                  color: Colors.white.withValues(alpha: 0.90),
                  highlighted: snap.layoutDesktopMiniWindow,
                  size: 19,
                  fixedSize: 36.0,
                  onTap: () => unawaited(_toggleDesktopMiniWindow(!snap.layoutDesktopMiniWindow)),
                ),
                const SizedBox(width: 8),
              ],
              if (widget.onClosePage != null) ...[
                const SizedBox(width: 4),
                KonataCapsuleIconButton(
                  icon: Icons.close_rounded,
                  tooltip: '关闭',
                  color: Colors.white.withValues(alpha: 0.88),
                  size: 20,
                  fixedSize: 36.0,
                  onTap: () => unawaited(_closePlayback()),
                ),
              ],
              Expanded(
                child: KonataDesktopWindowChromeScope.wrapDragToMove(
                  context,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (snap.errorMessage != null)
                        Text(
                          snap.errorMessage!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Color(0xFFFFB4AB), fontSize: 11.5),
                        ),
                    ],
                  ),
                ),
              ),
              if (snap.limiterConfigured)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () =>
                        unawaited(showAudiophileSafetyDialog(context, widget.controller, forceDarkTheme: true)),
                    child: const KonataSpecBadge(
                      label: '-12 dBFS',
                      icon: Icons.verified_user_outlined,
                      highlighted: true,
                      darkOverlay: true,
                    ),
                  ),
                ),
              for (final panel in quickPanels) ...[
                KonataCapsuleIconButton(
                  icon: KonataIconRegistry.resolve(panel.iconKey),
                  tooltip: panel.label,
                  color: Colors.white.withValues(alpha: 0.90),
                  highlighted: _activeSidePanel?.id == panel.id,
                  size: 19,
                  fixedSize: 36.0,
                  onTap: () => _handleSidePanelTap(panel),
                ),
                const SizedBox(width: 4),
              ],
              KonataCapsuleIconButton(
                key: const ValueKey('audio_top_menu_button'),
                icon: Icons.tune_rounded,
                tooltip: '播放设置',
                color: Colors.white.withValues(alpha: _menuOpen ? 1.0 : 0.92),
                showHoverBackground: false,
                size: 19,
                fixedSize: 36.0,
                onTap: () => _updateIfMounted(() {
                  _rightTab = AudioStageRightTab.lyrics;
                  _activeSidePanel = null;
                  _menuOpen = !_menuOpen;
                }),
              ),
              if (widget.desktopRelayAvailable)
                KonataCapsuleIconButton(
                  key: const ValueKey('audio_top_external_relay'),
                  icon: Icons.open_in_new_rounded,
                  tooltip: '外部播放器',
                  color: Colors.white,
                  fixedSize: 36,
                  size: 19,
                  onTap: () => unawaited(_relayToDesktop()),
                ),
              if (windowControls != null) ...[const SizedBox(width: 8), windowControls],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPortraitTopBar({
    required BuildContext context,
    required AudioPlaybackSnapshot snap,
    required AudioQueueItem? currentItem,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
      child: Row(
        children: [
          if (widget.onMinimizeToMiniBar != null)
            KonataCapsuleIconButton(
              key: const ValueKey('audio_minimize_button'),
              icon: Icons.keyboard_arrow_down_rounded,
              tooltip: '悬浮小窗',
              color: Colors.white.withValues(alpha: 0.90),
              size: 26,
              fixedSize: 44.0,
              onTap: widget.onMinimizeToMiniBar,
            )
          else
            const SizedBox(width: 44, height: 44),
          Expanded(
            child: Center(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                child: _portraitShowLyrics && _rightTab != AudioStageRightTab.queue
                    ? GestureDetector(
                        key: const ValueKey('portrait_top_mini_cover_pill'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _updateIfMounted(() => _portraitShowLyrics = false),
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(5, 4, 12, 4),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ImmersiveMicroCover(cover: snap.cover, coverKey: snap.coverVariantTag, size: 28),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  currentItem?.title ?? '返回封面',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.92),
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : const SizedBox.shrink(key: ValueKey('portrait_top_empty_center')),
              ),
            ),
          ),
          KonataCapsuleIconButton(
            key: const ValueKey('audio_top_menu_button'),
            icon: Icons.tune_rounded,
            tooltip: '播放设置',
            color: Colors.white.withValues(alpha: _menuOpen ? 1.0 : 0.90),
            showHoverBackground: false,
            size: 21,
            fixedSize: 44.0,
            onTap: () => _updateIfMounted(() {
              _rightTab = AudioStageRightTab.lyrics;
              _menuOpen = !_menuOpen;
            }),
          ),
          if (widget.onClosePage != null) ...[
            const SizedBox(width: 2),
            KonataCapsuleIconButton(
              icon: Icons.close_rounded,
              tooltip: '关闭',
              color: Colors.white.withValues(alpha: 0.84),
              size: 20,
              fixedSize: 40.0,
              onTap: () => unawaited(_closePlayback()),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPortraitBottomControls({
    required BuildContext context,
    required AudioPlaybackSnapshot snap,
    required bool isTabletPortrait,
  }) {
    final p = context.palette;
    final loopIcon = switch (snap.loopMode) {
      AudioLoopMode.sequence => Icons.trending_flat_rounded,
      AudioLoopMode.loopAll => Icons.repeat_rounded,
      AudioLoopMode.loopOne => Icons.repeat_one_rounded,
      AudioLoopMode.shuffle => Icons.shuffle_rounded,
    };
    final loopTooltip = switch (snap.loopMode) {
      AudioLoopMode.sequence => '顺序播放',
      AudioLoopMode.loopAll => '列表循环',
      AudioLoopMode.loopOne => '单曲循环',
      AudioLoopMode.shuffle => '随机播放',
    };
    final loopActive = snap.loopMode != AudioLoopMode.sequence;

    return Padding(
      key: const ValueKey('salt_portrait_bottom_controls'),
      padding: EdgeInsets.fromLTRB(isTabletPortrait ? 56 : 24, 4, isTabletPortrait ? 56 : 24, 18),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: isTabletPortrait ? 640 : 520),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            // 浅色前景不直接叠在恒暗的流光上；背层只绘制，不参与测量或命中。
            if (!p.isDark)
              Positioned.fill(
                left: -10,
                top: -6,
                right: -10,
                bottom: -3,
                child: IgnorePointer(
                  child: KonataGlassCapsule(
                    radius: KonataTheme.radiusSm,
                    enableBackdropBlur: false,
                    alreadySoftBackdrop: true,
                    showBorder: false,
                    child: ColoredBox(color: p.elevatedSurface.withValues(alpha: .22), child: const SizedBox.expand()),
                  ),
                ),
              ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListenableBuilder(
                  listenable: widget.controller.stageListenable,
                  builder: (_, _) => AudioTrackHeading(snapshot: widget.controller.snapshot),
                ),
                const SizedBox(height: 6),
                AudioLeafDurationScrubber(
                  key: ValueKey(snap.currentItem?.itemId),
                  positionListenable: widget.controller.positionListenable,
                  durationListenable: widget.controller.durationListenable,
                  onSeekTo: widget.controller.seekToTrackPosition,
                  compact: true,
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    KonataCapsuleIconButton(
                      icon: loopIcon,
                      tooltip: loopTooltip,
                      color: loopActive ? p.textPrimary : p.textMuted,
                      onTap: widget.controller.cycleLoopMode,
                      showHoverBackground: false,
                      size: isTabletPortrait ? 25 : 21,
                      fixedSize: isTabletPortrait ? 56 : 44,
                    ),
                    KonataCapsuleIconButton(
                      icon: Icons.skip_previous_rounded,
                      tooltip: '上一曲',
                      color: p.textSecondary,
                      onTap: () => unawaited(widget.controller.previous()),
                      size: isTabletPortrait ? 36 : 30,
                      fixedSize: isTabletPortrait ? 60 : 48,
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: widget.controller.playingListenable,
                      builder: (context, isPlaying, _) {
                        return KonataCapsuleIconButton(
                          key: const ValueKey('audio_portrait_play_pause_button'),
                          icon: isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          tooltip: isPlaying ? '暂停' : '继续播放',
                          color: p.textPrimary,
                          fixedSize: isTabletPortrait ? 72 : 60,
                          size: isTabletPortrait ? 42 : 34,
                          showHoverBackground: false,
                          onTap: () => unawaited(widget.controller.togglePlayPause()),
                        );
                      },
                    ),
                    KonataCapsuleIconButton(
                      icon: Icons.skip_next_rounded,
                      tooltip: '下一曲',
                      color: p.textSecondary,
                      onTap: () => unawaited(widget.controller.next(manual: true)),
                      size: isTabletPortrait ? 36 : 30,
                      fixedSize: isTabletPortrait ? 60 : 48,
                    ),
                    KonataCapsuleIconButton(
                      key: const ValueKey('audio_portrait_queue_button'),
                      icon: (_rightTab == AudioStageRightTab.queue) ? Icons.lyrics_outlined : Icons.queue_music_rounded,
                      tooltip: (_rightTab == AudioStageRightTab.queue) ? '歌词' : '播放队列',
                      color: p.textSecondary,
                      onTap: _handleToggleQueue,
                      showHoverBackground: false,
                      size: isTabletPortrait ? 25 : 21,
                      fixedSize: isTabletPortrait ? 56 : 44,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUnifiedMenuOverlay({
    required BuildContext context,
    required AudioPlaybackSnapshot snap,
    required AudioQueueItem? currentItem,
    required List<PlayerSidePanelContribution> sidePanels,
    required bool isVertical,
    required double viewportW,
    required double viewportH,
  }) {
    final menuBody = SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 无损输出链路信息与发烧安全控制卡片。
          KonataSurfaceCard(
            key: const ValueKey('audio_lossless_chain_card'),
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.graphic_eq_rounded, size: 18, color: Colors.white.withValues(alpha: 0.90)),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '音频格式与输出',
                        style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700),
                      ),
                    ),
                    KonataSpecBadge(
                      label: snap.safetyStatus.badge,
                      highlighted: snap.limiterConfigured,
                      darkOverlay: true,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ListenableBuilder(
                  listenable: widget.controller.stageListenable,
                  builder: (_, _) {
                    final current = widget.controller.snapshot;
                    final spec = current.audioSpecDescription;
                    return Text(
                      [
                        if (spec.isNotEmpty) spec,
                        if (current.outputReady) '输出模式：${current.outputRouteLabel}（当前策略）',
                        if (current.limiterConfigured) '-12 dBFS 末级限幅',
                      ].join(' · '),
                      style: TextStyle(color: Colors.white.withValues(alpha: 0.72), fontSize: 12.5),
                    );
                  },
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    KonataPillButton.secondary(
                      key: const ValueKey('audio_menu_safety_button'),
                      label: '安全链与设备输出',
                      icon: Icons.verified_user_outlined,
                      compact: true,
                      onPressed: () {
                        _updateIfMounted(() => _menuOpen = false);
                        unawaited(showAudiophileSafetyDialog(context, widget.controller, forceDarkTheme: true));
                      },
                    ),
                    if (widget.desktopRelayAvailable)
                      KonataPillButton.secondary(
                        key: const ValueKey('audio_menu_relay_button'),
                        label: '桌面外发接力',
                        icon: Icons.open_in_new_rounded,
                        compact: true,
                        onPressed: _relayBusy ? null : () => unawaited(_relayToDesktop()),
                      ),
                  ],
                ),
              ],
            ),
          ),
          // 动态渲染所有与音频舞台协作的扩展控制面板（如 feature_lyrics 的歌词控制面板）。
          for (final panel in sidePanels) ...[
            const SizedBox(height: 12),
            _buildSidePanelContent(context, panel, currentItem, embedded: true),
          ],
        ],
      ),
    );

    final panelWidth = isVertical ? math.min(540.0, viewportW) : math.min(440.0, viewportW - 32.0);
    final panelMaxHeight = isVertical ? math.min(620.0, viewportH * 0.82) : math.max(240.0, viewportH - 130.0);

    return Positioned.fill(
      key: const ValueKey('audio_unified_menu_overlay'),
      child: Stack(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _updateIfMounted(() => _menuOpen = false),
            child: ColoredBox(color: Colors.black.withValues(alpha: 0.44)),
          ),
          Align(
            alignment: isVertical ? Alignment.bottomCenter : Alignment.topRight,
            child: Padding(
              padding: isVertical ? EdgeInsets.zero : const EdgeInsets.fromLTRB(16, 54, 18, 16),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: panelWidth, maxHeight: panelMaxHeight),
                child: KonataGlassPanel(
                  corners: isVertical
                      ? const BorderRadius.vertical(top: Radius.circular(24))
                      : BorderRadius.circular(22),
                  backdropFilter: KonataTheme.blurFilterOverlay,
                  surfaceColor: const Color(0xE014111C),
                  borderColor: Colors.white.withValues(alpha: 0.14),
                  insetContentForBorder: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 14, 12, 8),
                        child: Row(
                          children: [
                            const Text(
                              '歌词与音频菜单',
                              style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
                            ),
                            const Spacer(),
                            KonataGlassCloseButton(onPressed: () => _updateIfMounted(() => _menuOpen = false)),
                          ],
                        ),
                      ),
                      Flexible(child: menuBody),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
