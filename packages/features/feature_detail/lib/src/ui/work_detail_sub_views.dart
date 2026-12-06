import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'detail_artwork_view.dart';

/// 详情页顶部漂浮返回按钮条（严格 0 实心原生壳，仅保留毛玻璃圆形返回胶囊与可选右侧扩展槽）。
class WorkDetailTopBar extends StatelessWidget {
  /// 创建详情页顶部悬浮条。
  const WorkDetailTopBar({
    super.key,
    required this.onBack,
    this.forceLightChrome = true,
    this.showDesktopChrome = true,
    this.trailing,
  });

  /// 点击返回上一页面回调。
  final VoidCallback onBack;

  /// 是否强制在背景原画之上使用深底高反差白色返回胶囊。
  final bool forceLightChrome;

  /// 是否挂载桌面端窗口控制按钮区（手机端纯竖屏可关闭）。
  final bool showDesktopChrome;

  /// 可选右上角扩展按钮插槽。
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final fg = forceLightChrome ? KonataTheme.pureWhite : p.textPrimary;
    final bg = forceLightChrome
        ? KonataTheme.cinemaObsidian.withValues(alpha: 0.42)
        : p.surface.withValues(alpha: 0.78);
    final border = forceLightChrome
        ? KonataTheme.overlayWhiteBorderStrong
        : p.hairline;

    final desktopControls = showDesktopChrome
        ? KonataDesktopWindowChromeScope.buildWindowControls(
            context,
            showGlassPill: true,
            forceLightIcons: forceLightChrome,
          )
        : null;

    return Row(
      children: [
        Semantics(
          button: true,
          label: '返回',
          child: KonataTooltip(
            message: '返回',
            child: GestureDetector(
              key: const ValueKey<String>('detail_back_button'),
              behavior: HitTestBehavior.opaque,
              onTap: onBack,
              child: KonataGlassPanel(
                corners: const BorderRadius.all(Radius.circular(20)),
                backdropFilter: KonataTheme.blurFilterControl,
                surfaceColor: bg,
                borderColor: border,
                width: 40,
                height: 40,
                child: Icon(Icons.arrow_back_rounded, size: 20, color: fg),
              ),
            ),
          ),
        ),
        Expanded(
          child: KonataDesktopWindowChromeScope.wrapDragToMove(
            context,
            child: const SizedBox(height: 40),
          ),
        ),
        ?trailing,
        if (desktopControls != null) ...[
          if (trailing != null) const SizedBox(width: 8),
          desktopControls,
        ],
      ],
    );
  }
}

/// 当作品记录不存在、已被合并吸收或加载失败时的安全兜底视图。
class MissingWorkFallbackView extends StatelessWidget {
  /// 创建缺失作品安全兜底视图。
  const MissingWorkFallbackView({
    super.key,
    required this.onReturnToLibrary,
    this.title = '该作品记录已变更或移除',
    this.subtitle = '该条目的元数据可能已合并至其他作品或被移出媒体库。',
    this.isError = false,
  });

  /// 返回上一页或媒体库回调。
  final VoidCallback onReturnToLibrary;

  /// 兜底主标题。
  final String title;

  /// 兜底说明文本。
  final String subtitle;

  /// 是否为加载异常错误态。
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isError
                    ? Icons.error_outline_rounded
                    : Icons.auto_stories_outlined,
                size: 48,
                color: isError ? p.danger : p.textMuted,
              ),
              const SizedBox(height: 14),
              Text(
                title,
                textAlign: TextAlign.center,
                style: KonataTheme.h2Style(p),
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: KonataTheme.captionStyle(p).copyWith(
                  color: p.textSecondary,
                  fontSize: KonataTheme.fontSizeBodySm,
                ),
              ),
              const SizedBox(height: 22),
              KonataPillButton.primary(
                label: '返回媒体库',
                icon: Icons.arrow_back_rounded,
                onPressed: onReturnToLibrary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 宽舞台的真实暗幕快照；未稳定时前景不能借这份渐变。
typedef DetailWideScrimPlan = ({
  BoxDecoration corner,
  BoxDecoration drawer,
  bool settled,
  bool Function() isCurrent,
});

/// 宽舞台原有定向角暗幕，供背景和已确认的单按钮材质共享。
BoxDecoration detailWideCornerScrim() => BoxDecoration(
  gradient: LinearGradient(
    begin: Alignment.bottomLeft,
    end: const Alignment(-0.08, 0.14),
    stops: const [0.0, 0.42, 0.78, 1.0],
    colors: [
      KonataTheme.cinemaObsidian.withValues(alpha: 0.70),
      KonataTheme.cinemaObsidian.withValues(alpha: 0.38),
      KonataTheme.cinemaObsidian.withValues(alpha: 0.08),
      Colors.transparent,
    ],
  ),
);

/// 宽舞台抽屉展开或收起时的原有下方暗幕目标。
BoxDecoration detailWideDrawerScrim(bool expanded) => BoxDecoration(
  gradient: LinearGradient(
    begin: Alignment.bottomCenter,
    end: Alignment.topCenter,
    stops: expanded ? const [0.0, 0.24, 0.52] : const [0.0, 0.18, 0.42],
    colors: [
      KonataTheme.cinemaObsidian.withValues(alpha: expanded ? 0.82 : 0.44),
      KonataTheme.cinemaObsidian.withValues(alpha: expanded ? 0.36 : 0.14),
      Colors.transparent,
    ],
  ),
);

/// 桌面与平板宽屏详情页全幅背景原画与定向暗幕层。
class DetailWideBackdropStage extends StatelessWidget {
  /// 创建宽屏背景原画舞台。
  const DetailWideBackdropStage({
    super.key,
    required this.workId,
    required this.bgPath,
    required this.hasBackdrop,
    required this.imageLoader,
    this.backdropOwnerWorkId,
    this.fallbackPosterPath = '',
    this.showHeroBackdrop = true,
    this.isDrawerExpanded = true,
    this.paintedFrameFeed,
    this.sceneArtwork,
    this.scrimPlan,
  });

  /// 作品唯一主键。
  final String workId;

  /// 实际横版背景缓存归属主键（同系列复用母剧横图时指向源作品主键）。
  final String? backdropOwnerWorkId;

  /// 横版背景路径（或无横图时回退海报路径）。
  final String bgPath;

  /// 是否持有真实 `16:9` 横版背景画作。
  final bool hasBackdrop;

  /// 是否允许渲染背景原画。
  final bool showHeroBackdrop;

  /// 底部选集抽屉是否处于展开状态（收起时进一步减弱底部遮罩，清澈透出全幅 16:9 原画）。
  final bool isDrawerExpanded;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;

  /// 横版原画解码失败时的海报模糊兜底路径。
  final String fallbackPosterPath;

  /// 同场见证开启时使用现有横版原画作为唯一发布者。
  final KonataManagedImageFrameFeed? paintedFrameFeed;

  /// 仅由宽版试验父层提供同一个 Image 构建出的原背景子节点。
  final Widget? sceneArtwork;

  /// 只有预载材质的宽舞台才共享插值结果，普通背景保留原动画。
  final DetailWideScrimPlan? scrimPlan;

  /// 常规路径和宽版组合路径共用原画加载、裁切及失败回退。
  static Widget originalArtwork({
    required String workId,
    required String? backdropOwnerWorkId,
    required String bgPath,
    required String fallbackPosterPath,
    required ManagedImageLoader imageLoader,
    KonataManagedImageFrameFeed? paintedFrameFeed,
    KonataManagedImageSceneFrameBuilder? sceneFrameBuilder,
  }) {
    final trimmedFallback = fallbackPosterPath.trim();
    final primaryOwner = (backdropOwnerWorkId?.trim().isNotEmpty ?? false)
        ? backdropOwnerWorkId!.trim()
        : workId;
    return DetailManagedImage(
      bgPath,
      loader: imageLoader,
      owner: primaryOwner,
      artwork: ManagedArtwork.backdrop,
      isHeroBackdrop: true,
      paintedFrameFeed: paintedFrameFeed,
      sceneFrameBuilder: sceneFrameBuilder,
      imageSize: TmdbImageSize.original,
      fit: BoxFit.cover,
      alignment: Alignment.center,
      errorBuilder: (_, _, _) =>
          trimmedFallback.isNotEmpty && trimmedFallback != bgPath
          ? _BlurredPosterBackdrop(
              posterPath: trimmedFallback,
              workId: workId,
              imageLoader: imageLoader,
              blurFilter: KonataTheme.blurFilterCapsule,
              scrimColor: KonataTheme.scrimBlackMedium,
            )
          : const ColoredBox(color: KonataTheme.cinemaObsidian),
    );
  }

  @override
  Widget build(BuildContext context) {

    // 只有见证路径不能保留独立背景栅格，默认布局仍保原边界。
    Widget retainWhenUnobserved(Widget child) => paintedFrameFeed == null
        ? RepaintBoundary(child: child)
        : child;

    return retainWhenUnobserved(
      Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: KonataTheme.cinemaObsidian),
          if (sceneArtwork != null)
            sceneArtwork!
          else if (showHeroBackdrop && bgPath.isNotEmpty && hasBackdrop)
            originalArtwork(
              workId: workId,
              backdropOwnerWorkId: backdropOwnerWorkId,
              bgPath: bgPath,
              fallbackPosterPath: fallbackPosterPath,
              imageLoader: imageLoader,
              paintedFrameFeed: paintedFrameFeed,
            )
          else if (showHeroBackdrop && bgPath.isNotEmpty)
            _BlurredPosterBackdrop(
              posterPath: bgPath,
              workId: workId,
              imageLoader: imageLoader,
              blurFilter: KonataTheme.blurFilterCapsule,
              scrimColor: KonataTheme.scrimBlackMedium,
            ),
          IgnorePointer(
            child: DecoratedBox(
              key: const ValueKey<String>('detail_wide_corner_scrim'),
              decoration: scrimPlan?.corner ?? detailWideCornerScrim(),
            ),
          ),
          IgnorePointer(
            child: scrimPlan == null
                ? AnimatedContainer(
                    duration: KonataTheme.motionDuration(
                      context,
                      KonataTheme.motionNormal,
                    ),
                    curve: KonataTheme.interactionCurve,
                    decoration: detailWideDrawerScrim(isDrawerExpanded),
                  )
                : DecoratedBox(
                    key: const ValueKey<String>('detail_wide_drawer_scrim'),
                    decoration: scrimPlan!.drawer,
                  ),
          ),
        ],
      ),
    );
  }
}

/// 竖版原画及文字重叠区共用的尺寸策略。
abstract final class DetailPortraitHeroGeometry {
  static const double widePortraitWidth = 560;

  /// 统一解析竖版原画与海报回退候选。
  static (String, String) artworkPaths(Work work) => (
    (work.portraitBackdropPath ?? '').trim(),
    (work.posterPath?.trim().isNotEmpty ?? false)
        ? work.posterPath!.trim()
        : (work.bangumiPosterPath?.trim() ?? ''),
  );

  static double heightFor(double width, double height) =>
      width >= widePortraitWidth
      ? (height * 0.46).clamp(300.0, 520.0)
      : (height * 0.48).clamp(290.0, 420.0);
}

/// 流式详情头图当前使用的艺术图槽位。
enum DetailPortraitHeroKind { landscape, portrait, poster }

/// 当前头图的实际来源，系列横图保留其原作品归属。
typedef DetailPortraitHeroArtwork = ({
  DetailPortraitHeroKind kind,
  String path,
  String ownerWorkId,
});

/// 流式详情页的单一头图表面，由实际上屏的艺术图决定构图。
class DetailPortraitHeroHeader extends StatelessWidget {
  /// 创建流式详情头图。
  const DetailPortraitHeroHeader({
    super.key,
    required this.artwork,
    required this.imageLoader,
    required this.height,
    required this.edgeToEdgePortrait,
    this.dissolveColor,
    this.onArtworkFailed,
  });

  final DetailPortraitHeroArtwork? artwork;
  final ManagedImageLoader imageLoader;
  final double height;
  final bool edgeToEdgePortrait;
  final Color? dissolveColor;
  final VoidCallback? onArtworkFailed;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final stage = artwork;
    final baseCanvas = dissolveColor ?? p.canvas;
    final poster = stage?.kind == DetailPortraitHeroKind.poster;

    final Widget image;
    if (stage != null) {
      final isLandscape = stage.kind == DetailPortraitHeroKind.landscape;
      image = DetailManagedImage(
        stage.path,
        key: ValueKey<String>(switch (stage.kind) {
          DetailPortraitHeroKind.landscape => 'detail_portrait_hero_landscape',
          DetailPortraitHeroKind.portrait => 'detail_portrait_hero_artwork',
          DetailPortraitHeroKind.poster =>
            'detail_portrait_hero_poster_fallback',
        }),
        loader: imageLoader,
        owner: stage.ownerWorkId,
        artwork: isLandscape ? ManagedArtwork.backdrop : ManagedArtwork.poster,
        imageSize: TmdbImageSize.original,
        isHeroBackdrop: isLandscape,
        fit: BoxFit.cover,
        alignment: isLandscape
            ? Alignment.center
            : poster
            ? KonataSmartCoverFraming.defaultPosterAlignment
            : const Alignment(0, -0.25),
        errorBuilder: (_, _, _) {
          onArtworkFailed?.call();
          return ColoredBox(color: baseCanvas);
        },
      );
    } else {
      image = DecoratedBox(
        key: const ValueKey<String>('detail_portrait_hero_neutral'),
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: const Alignment(0, -0.35),
            radius: 1.15,
            colors: [
              p.accent.withValues(alpha: p.isDark ? 0.16 : 0.10),
              baseCanvas,
            ],
          ),
        ),
      );
    }

    return SizedBox(
      key: const ValueKey<String>('detail_portrait_hero_header'),
      height: height,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: baseCanvas),
          ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (bounds) => LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: edgeToEdgePortrait
                  ? const [0, 0.61, 0.78, 0.90, 0.98, 1]
                  : poster
                  ? const [0, 0.30, 0.50, 0.72, 0.96, 1]
                  : const [0, 0.42, 0.66, 0.86, 0.96, 1],
              colors: [
                const Color(0xFFFFFFFF),
                const Color(0xFFFFFFFF),
                const Color(0xFFFFFFFF).withValues(alpha: poster ? 0.44 : 0.48),
                const Color(0xFFFFFFFF).withValues(alpha: poster ? 0.06 : 0.10),
                const Color(0x00FFFFFF),
                const Color(0x00FFFFFF),
              ],
            ).createShader(bounds),
            child: image,
          ),
          IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0, 0.16],
                  colors: [
                    KonataTheme.cinemaObsidian.withValues(
                      alpha: poster ? 0.36 : 0.34,
                    ),
                    const Color(0x00000000),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BlurredPosterBackdrop extends StatelessWidget {
  const _BlurredPosterBackdrop({
    required this.posterPath,
    required this.workId,
    required this.imageLoader,
    required this.scrimColor,
    this.blurFilter,
  });

  final String posterPath;
  final String workId;
  final ManagedImageLoader imageLoader;
  final Color scrimColor;
  final ui.ImageFilter? blurFilter;

  @override
  Widget build(BuildContext context) {
    final trimmed = posterPath.trim();
    if (trimmed.isEmpty) {
      return const ColoredBox(color: KonataTheme.cinemaObsidian);
    }
    return RepaintBoundary(
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            ImageFiltered(
              imageFilter: blurFilter ?? KonataTheme.blurFilterMedium,
              child: DetailManagedImage(
                trimmed,
                loader: imageLoader,
                owner: workId,
                artwork: ManagedArtwork.poster,
                decodeWidth: 480,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) =>
                    const ColoredBox(color: KonataTheme.cinemaObsidian),
              ),
            ),
            ColoredBox(color: scrimColor),
          ],
        ),
      ),
    );
  }
}
