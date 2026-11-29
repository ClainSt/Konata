import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/clear_logo_legibility.dart';
import '../data/detail_title_typography.dart';
import 'detail_artwork_view.dart';

/// 详情页主舞台标题区：
/// - 若存在官方透明标题徽标（ClearLogo），根据透明前景像素生成必要的轮廓柔光，不添加矩形底衬；
/// - 若无官方徽标或图片加载失败，自动降级为海报级排版字号与衬底文字标题。
class DetailStylizedTitleBlock extends StatefulWidget {
  /// 创建详情页标题展示区。
  const DetailStylizedTitleBlock({
    super.key,
    required this.work,
    required this.imageLoader,
    required this.isCompactViewport,
    this.logoAlignment = Alignment.bottomLeft,
    this.maxLogoHeight,
    this.maxLogoWidth,
    this.onTapEditLogo,
    this.showTitleLogo = true,
    this.onDarkBackdrop = true,
  });

  /// 目标作品。
  final Work work;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;

  /// 是否紧凑视口。
  final bool isCompactViewport;

  /// 徽标图片对齐方式。
  final Alignment logoAlignment;

  /// 可选徽标最大高度限制。
  final double? maxLogoHeight;

  /// 可选徽标最大宽度限制。
  final double? maxLogoWidth;

  /// 可选交互编辑徽标回调。
  final VoidCallback? onTapEditLogo;

  /// 是否显示透明标题徽标。
  final bool showTitleLogo;

  /// 是否处于深色原画护字遮罩之上（用于前景对比度判断）。
  final bool onDarkBackdrop;

  @override
  State<DetailStylizedTitleBlock> createState() =>
      _DetailStylizedTitleBlockState();
}

class _DetailStylizedTitleBlockState extends State<DetailStylizedTitleBlock> {
  String? _analyzedUrl;
  bool _logoLoadFailed = false;
  ClearLogoLumaStats? _logoStats;
  ui.Image? _outlineImage;
  int _analysisGeneration = 0;

  @override
  void didUpdateWidget(covariant DetailStylizedTitleBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.work.id != widget.work.id ||
        oldWidget.work.logoPath != widget.work.logoPath ||
        oldWidget.showTitleLogo != widget.showTitleLogo ||
        oldWidget.imageLoader != widget.imageLoader) {
      _analyzedUrl = null;
      _logoLoadFailed = false;
      _analysisGeneration++;
      _logoStats = null;
      _outlineImage?.dispose();
      _outlineImage = null;
    }
  }

  @override
  void dispose() {
    _outlineImage?.dispose();
    super.dispose();
  }

  Future<void> _handleLogoResolved(ui.Image image, String url) async {
    if (_analyzedUrl == url) return;
    _analyzedUrl = url;
    final generation = _analysisGeneration;
    final stats = await ClearLogoLegibility.analyzeImage(image);
    if (!mounted ||
        generation != _analysisGeneration ||
        !widget.showTitleLogo ||
        widget.work.logoPath?.trim() != url ||
        _logoLoadFailed) {
      return;
    }
    final outline = stats.opaquePixelCount > 0 ? image.clone() : null;
    setState(() {
      _logoStats = stats;
      _outlineImage?.dispose();
      _outlineImage = outline;
    });
  }

  @override
  Widget build(BuildContext context) {
    final logoUrl = widget.work.logoPath?.trim() ?? '';
    if (widget.showTitleLogo && logoUrl.isNotEmpty && !_logoLoadFailed) {
      return _buildLogoView(context, logoUrl);
    }
    return _buildStylizedTextTitle(context);
  }

  Widget _buildLogoView(BuildContext context, String logoUrl) {
    final p = context.palette;
    final maxH =
        widget.maxLogoHeight ?? (widget.isCompactViewport ? 72.0 : 124.0);
    final maxW =
        widget.maxLogoWidth ?? (widget.isCompactViewport ? 280.0 : 520.0);

    final stats = _logoStats;
    final outline = _outlineImage;
    final darkSurface = widget.onDarkBackdrop || p.isDark;
    final tint = stats == null
        ? null
        : ClearLogoLegibility.resolvePreviewGlowTint(
            stats: stats,
            isDarkSurface: darkSurface,
          );
    final rawLogo = _buildRawLogoImage(logoUrl, maxW: maxW, maxH: maxH);
    // 轮廓只使用解码图像的透明通道，不改变原图像素或布局几何。
    final logo = Stack(
      fit: StackFit.passthrough,
      clipBehavior: Clip.none,
      children: [
        if (tint != null && outline != null)
          Positioned.fill(
            child: IgnorePointer(
              child: ImageFiltered(
                key: const ValueKey('detail_title_logo_outline'),
                imageFilter: ui.ImageFilter.blur(sigmaX: 2.5, sigmaY: 2.5),
                child: RawImage(
                  image: outline,
                  fit: BoxFit.contain,
                  alignment: widget.logoAlignment,
                  color: tint,
                  colorBlendMode: BlendMode.srcIn,
                ),
              ),
            ),
          ),
        KeyedSubtree(
          key: const ValueKey('detail_title_logo_image'),
          child: rawLogo,
        ),
      ],
    );
    if (widget.onTapEditLogo == null) return logo;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTap: widget.onTapEditLogo,
      child: logo,
    );
  }

  Widget _buildRawLogoImage(
    String logoUrl, {
    required double maxW,
    required double maxH,
  }) {
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
      child: DetailManagedImage(
        logoUrl,
        loader: widget.imageLoader,
        owner: widget.work.id,
        artwork: ManagedArtwork.logo,
        imageSize: TmdbImageSize.original,
        fit: BoxFit.contain,
        alignment: widget.logoAlignment,
        onImageResolved: (img, _) => _handleLogoResolved(img, logoUrl),
        errorBuilder: (_, _, _) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                widget.showTitleLogo &&
                widget.work.logoPath?.trim() == logoUrl &&
                !_logoLoadFailed) {
              setState(() {
                _logoLoadFailed = true;
                _analysisGeneration++;
                _logoStats = null;
                _outlineImage?.dispose();
                _outlineImage = null;
              });
            }
          });
          return _buildStylizedTextTitle(context);
        },
      ),
    );
  }

  Widget _buildStylizedTextTitle(BuildContext context) {
    final p = context.palette;
    final textScaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.hasBoundedWidth
            ? math.min(constraints.maxWidth, 520.0)
            : (widget.isCompactViewport ? 320.0 : 540.0);
        final plan = DetailTitleTypographyResolver.resolve(
          title: widget.work.title,
          originalTitle: widget.work.originalTitle,
          maxWidth: maxW,
          isCompactViewport: widget.isCompactViewport,
          textScaler: textScaler,
          locale: locale,
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              plan.primaryText,
              maxLines: plan.primaryMaxLines,
              overflow: TextOverflow.ellipsis,
              style: KonataTheme.detailTextStyle(
                palette: p,
                fontSize: plan.primaryFontSize,
                fontWeight: plan.useCondensedWeight
                    ? FontWeight.w700
                    : FontWeight.w800,
                height: plan.primaryLineHeight,
                letterSpacing: plan.primaryLetterSpacing,
                color: (widget.onDarkBackdrop || p.isDark)
                    ? KonataTheme.pureWhite
                    : KonataTheme.detailPrimaryTextColor(p),
              ),
            ),
            if (plan.secondaryText != null) ...[
              const SizedBox(height: 5),
              Text(
                plan.secondaryText!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: KonataTheme.detailTextStyle(
                  palette: p,
                  fontSize: widget.isCompactViewport
                      ? KonataTheme.fontSizeBodyXs
                      : KonataTheme.fontSizeSubtitle,
                  fontWeight: FontWeight.w500,
                  letterSpacing: 0.4,
                  color: (widget.onDarkBackdrop || p.isDark)
                      ? KonataTheme.overlayWhiteTextSub
                      : KonataTheme.detailSecondaryTextColor(p),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
