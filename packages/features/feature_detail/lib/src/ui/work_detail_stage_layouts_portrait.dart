part of 'work_detail_stage_layouts.dart';

/// 手机纯竖屏与平板竖屏沉浸流式舞台布局（竖版无字原画吸色溶底 + 横向选集卡轨道 + 下置作品简介）。
class DetailPortraitStageLayout extends StatelessWidget {
  /// 创建竖屏流式详情舞台。
  const DetailPortraitStageLayout({
    super.key,
    required this.content,
    required this.scrollController,
    required this.viewport,
    required this.safePad,
    required this.horizontalPadding,
    required this.bottomClearance,
    required this.dissolveColor,
    required this.landscapeBackdrop,
    required this.isPhone,
    required this.showDesktopChrome,
  });

  /// 当前作品与各交互入口。
  final DetailStageContent content;

  /// 竖屏主滚动控制器。
  final ScrollController scrollController;

  /// 当前视口尺寸。
  final Size viewport;

  /// 系统安全区边距。
  final EdgeInsets safePad;

  /// 与横图门槛共用的流式页面左右内容留白。
  final EdgeInsets horizontalPadding;

  /// 底部避让高度。
  final double bottomClearance;

  /// 竖版原画底部吸色合成的主题溶底背景色。
  final Color dissolveColor;

  /// 实际净空间足够时可使用的横版头图。
  final ({String path, String ownerWorkId, bool isShared})? landscapeBackdrop;

  /// 紧凑手机仅有海报时保留完整幅面。

  /// 是否处于手机形态（开启紧凑胶囊与底部系列抽屉）。
  final bool isPhone;

  /// 是否挂载桌面端窗口控制组件。
  final bool showDesktopChrome;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final work = content.bundle.work;
    final isCompactLayout = isPhone || viewport.width < DetailPortraitHeroGeometry.widePortraitWidth;
    final useBottomSheetSeries = isPhone || viewport.width < KonataAdaptiveTokens.compactContentWidth;
    final hasOverview =
        content.displayPreferences.showOverview && work.overview != null && work.overview!.trim().isNotEmpty;

    final stage = Stack(
      fit: StackFit.expand,
      children: [
        SingleChildScrollView(
          key: const ValueKey<String>('detail_scrollable_stage'),
          controller: scrollController,
          padding: EdgeInsets.only(bottom: 24 + math.max(bottomClearance, safePad.bottom)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _PortraitHeroSection(
                work: work,
                artworkPaths: content.bundle.portraitArtwork,
                imageLoader: content.imageLoader,
                viewport: viewport,
                safeTop: safePad.top,
                dissolveColor: dissolveColor,
                showArtwork: content.displayPreferences.showMainHeroBackdrop,
                edgeToEdgePortrait: isPhone && viewport.height > viewport.width,
                landscapeBackdrop: landscapeBackdrop,
                info: Padding(
                  padding: horizontalPadding,
                  child: DetailHeroInfo(
                    bundle: content.bundle,
                    imageLoader: content.imageLoader,
                    rescrapeState: content.rescrapeState,
                    displayPreferences: content.displayPreferences,
                    compact: isCompactLayout,
                    showOverview: false,
                    onDarkBackdrop: p.isDark,
                    useSeriesBottomSheet: useBottomSheetSeries,
                    onPlayPrimary: content.onPlayPrimary,
                    onSelectSeriesWork: content.onSelectSeriesWork,
                    onDismissRescrape: content.onDismissRescrape,
                    onBuiltInAction: content.onBuiltInAction,
                  ),
                ),
              ),
              if (content.reviewBanner != null) ...[
                const SizedBox(height: 12),
                Padding(padding: horizontalPadding, child: content.reviewBanner!),
              ],
              const SizedBox(height: 14),
              Padding(
                padding: horizontalPadding,
                child: content._drawer(inline: true, compact: isCompactLayout, onDarkBackdrop: p.isDark),
              ),
              if (hasOverview) ...[
                const SizedBox(height: 12),
                Padding(
                  key: const Key('detail_portrait_synopsis_section'),
                  padding: horizontalPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '作品简介',
                        style: TextStyle(
                          color: p.textSecondary,
                          fontSize: KonataTheme.fontSizeCaption,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      InlineExpandableSynopsis(text: work.overview!, collapsedMaxLines: 4, maxExpandedHeight: 220),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        Positioned(
          top: safePad.top + 10,
          left: horizontalPadding.left,
          right: horizontalPadding.right,
          child: WorkDetailTopBar(
            showDesktopChrome: showDesktopChrome,
            onBack: content.onBack,
            trailing: content._gear(compact: isCompactLayout),
          ),
        ),
      ],
    );
    return KonataSystemBars(
      statusSurface: content.displayPreferences.showMainHeroBackdrop ? KonataTheme.cinemaObsidian : dissolveColor,
      statusTreatment: KonataStatusBarTreatment.artworkScrim,
      navigationSurface: dissolveColor,
      child: stage,
    );
  }
}

/// 头图与信息区共享同一条候选链，失败后由实际显示的图决定构图。
class _PortraitHeroSection extends StatefulWidget {
  const _PortraitHeroSection({
    required this.work,
    required this.artworkPaths,
    required this.imageLoader,
    required this.viewport,
    required this.safeTop,
    required this.dissolveColor,
    required this.showArtwork,
    required this.edgeToEdgePortrait,
    required this.landscapeBackdrop,
    required this.info,
  });

  final Work work;
  final (String, String) artworkPaths;
  final ManagedImageLoader imageLoader;
  final Size viewport;
  final double safeTop;
  final Color dissolveColor;
  final bool showArtwork;
  final bool edgeToEdgePortrait;
  final ({String path, String ownerWorkId, bool isShared})? landscapeBackdrop;
  final Widget info;

  @override
  State<_PortraitHeroSection> createState() => _PortraitHeroSectionState();
}

class _PortraitHeroSectionState extends State<_PortraitHeroSection> {
  final _failed = <DetailPortraitHeroArtwork>{};
  int _generation = 0;

  @override
  void didUpdateWidget(covariant _PortraitHeroSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.work.id != widget.work.id ||
        oldWidget.artworkPaths != widget.artworkPaths ||
        oldWidget.landscapeBackdrop != widget.landscapeBackdrop ||
        oldWidget.showArtwork != widget.showArtwork ||
        oldWidget.imageLoader != widget.imageLoader) {
      _generation++;
      _failed.clear();
    }
  }

  DetailPortraitHeroArtwork? _preferredArtwork() {
    if (!widget.showArtwork) return null;
    final (portrait, poster) = widget.artworkPaths;
    final landscape = widget.landscapeBackdrop;
    final candidates = <DetailPortraitHeroArtwork>[
      if (landscape != null)
        (kind: DetailPortraitHeroKind.landscape, path: landscape.path, ownerWorkId: landscape.ownerWorkId),
      if (portrait.isNotEmpty) (kind: DetailPortraitHeroKind.portrait, path: portrait, ownerWorkId: widget.work.id),
      if (poster.isNotEmpty) (kind: DetailPortraitHeroKind.poster, path: poster, ownerWorkId: widget.work.id),
    ];
    return candidates.where((item) => !_failed.contains(item)).firstOrNull;
  }

  void _onFailure(DetailPortraitHeroArtwork artwork, int generation) {
    // 受管图片可能同步回报错误；帧末切换候选，不接受上一作品或上一视口的回调。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _generation || _failed.contains(artwork)) {
        return;
      }
      setState(() => _failed.add(artwork));
    });
  }

  @override
  Widget build(BuildContext context) {
    final artwork = _preferredArtwork();
    final edgeToEdge =
        widget.edgeToEdgePortrait &&
        (artwork?.kind == DetailPortraitHeroKind.poster || artwork?.kind == DetailPortraitHeroKind.portrait);
    final minimumClearance = widget.safeTop + 88.0;
    final heroHeight = switch (artwork?.kind) {
      DetailPortraitHeroKind.landscape => math.max(
        minimumClearance,
        math.min(widget.viewport.width * 9 / 16, widget.viewport.height * 0.58),
      ),
      DetailPortraitHeroKind.portrait || DetailPortraitHeroKind.poster =>
        edgeToEdge
            ? math.max(minimumClearance, math.min(widget.viewport.width * 1.35, widget.viewport.height * 0.66))
            : DetailPortraitHeroGeometry.heightFor(widget.viewport.width, widget.viewport.height),
      null => minimumClearance,
    };
    final clearance = math.max(minimumClearance, heroHeight * (edgeToEdge ? 0.88 : 0.62));
    final generation = _generation;
    return Stack(
      children: [
        DetailPortraitHeroHeader(
          artwork: artwork,
          imageLoader: widget.imageLoader,
          dissolveColor: widget.dissolveColor,
          height: heroHeight,
          edgeToEdgePortrait: edgeToEdge,
          onArtworkFailed: artwork == null ? null : () => _onFailure(artwork, generation),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: clearance),
            widget.info,
          ],
        ),
      ],
    );
  }
}

/// 弹出「移出媒体库」二次确认毛玻璃弹窗，返回是否确认删除与是否加入忽略扫描名单。
Future<({bool confirmed, bool addToIgnore})?> showConfirmDeleteWorkDialog(
  BuildContext context, {
  required String workTitle,
}) async {
  var addToIgnore = false;
  final confirmed = await showKonataGlassDialog<bool>(
    context: context,
    builder: (dialogCtx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        final p = ctx.palette;
        return KonataGlassDialog(
          width: 440,
          title: '移出媒体库 · $workTitle',
          onClose: () => Navigator.of(ctx).pop(false),
          actions: [
            KonataPillButton.ghost(label: '取消', compact: true, onPressed: () => Navigator.of(ctx).pop(false)),
            KonataPillButton.danger(label: '确认移出', compact: true, onPressed: () => Navigator.of(ctx).pop(true)),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '将移除作品索引并清理图片缓存。媒体源文件、播放记录和本机手选图片都会保留。',
                style: KonataTheme.bodyLabelStyle(p, color: p.textSecondary, height: 1.5),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  KonataSwitch(value: addToIgnore, onChanged: (v) => setDialogState(() => addToIgnore = v)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '后续扫描时忽略所在目录。共享目录或源根目录只忽略本作品的文件。',
                      style: KonataTheme.captionStyle(p).copyWith(color: p.textPrimary),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    ),
  );
  if (confirmed != true) return null;
  return (confirmed: true, addToIgnore: addToIgnore);
}
