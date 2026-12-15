import 'dart:async';
import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:path/path.dart' as p;

import '../data/detail_cd_artwork.dart';
import '../data/media_display_formatter.dart';
import 'detail_artwork_view.dart';

String _stripAssetExtension(String fileName) {
  final trimmed = fileName.trim();
  final dot = trimmed.lastIndexOf('.');
  return dot > 0 ? trimmed.substring(0, dot) : trimmed;
}

/// 详情页底部抽屉与完整列表共用的音乐 CD 专辑卡片（`1:1` 方正封面 + 光学唱片缺省态）。
///
/// 共享封面加载器按专辑目录串行读取，本地直读仅作为未注入加载器时的回退；
/// 无独立封面时优先使用防切头作品海报，缺少可用图片才显示唱片占位。
class CdDrawerCard extends StatefulWidget {
  /// 创建 `1:1` 音乐 CD 卡片。
  const CdDrawerCard({
    super.key,
    required this.variant,
    required this.showSeriesSharedBadge,
    required this.onTap,
    this.source,
    this.workId,
    this.workPosterPath,
    this.imageLoader,
    this.coverLoader,
    this.displayTitleOverride,
    this.onDarkBackdrop = true,
    this.cardWidth = 148.0,
    this.resolvedMaxTextWidth,
    this.textScaler,
    this.deferTooltipToHover = false,
  });

  /// 目标 CD 物理音轨或清单变体。
  final MediaVariant variant;

  /// 所属媒体源（用于判断是否为安全本地磁盘探测）。
  final MediaSource? source;

  /// 所属作品主键。
  final String? workId;

  /// 所属作品竖版封面路径。
  final String? workPosterPath;

  /// 受管图片加载器。
  final ManagedImageLoader? imageLoader;

  /// 共享专辑封面加载器。
  final DetailCdCoverLoader? coverLoader;

  /// 是否展示「系列共用」角标。
  final bool showSeriesSharedBadge;

  /// 点击起播全屏流光音频舞台回调。
  final VoidCallback onTap;

  /// 可选标题覆写文案。
  final String? displayTitleOverride;

  /// 是否处于暗色背景舞台。
  final bool onDarkBackdrop;

  /// 卡片逻辑宽度。
  final double cardWidth;

  /// 外层网格预计算的文本可用宽度（跳过 `LayoutBuilder`）。
  final double? resolvedMaxTextWidth;

  /// 外层预读取的文本缩放器。
  final TextScaler? textScaler;

  /// 延迟 `Tooltip` 挂载至实际悬停。
  final bool deferTooltipToHover;

  @override
  State<CdDrawerCard> createState() => _CdDrawerCardState();
}

class _CdDrawerCardState extends State<CdDrawerCard> {
  bool _hovered = false;
  ImageProvider<Object>? _cover;
  int _loadEpoch = 0;

  // 物理条目 ID 可在文件映射或归属变化后保持不变，封面请求须按实际媒体身份隔离。
  static Object _coverIdentity(CdDrawerCard card) => (
    card.variant.id,
    card.variant.workId,
    card.variant.sourceId,
    card.variant.relativePath,
    card.variant.remoteFileId,
    card.variant.fileSize,
    card.source?.id,
    card.source?.kind,
    card.source?.location,
    card.source?.username,
    card.source?.updatedAtMs,
  );

  @override
  void initState() {
    super.initState();
    _loadLocalCoverIfSafe();
  }

  @override
  void didUpdateWidget(covariant CdDrawerCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_coverIdentity(oldWidget) != _coverIdentity(widget) ||
        oldWidget.coverLoader != widget.coverLoader) {
      _loadEpoch++;
      _cover = null;
      _loadLocalCoverIfSafe();
    }
  }

  void _loadLocalCoverIfSafe() {
    final src = widget.source;

    final variant = widget.variant;
    if (src == null || src.id != variant.sourceId) return;
    final loader = widget.coverLoader;
    final epoch = ++_loadEpoch;
    unawaited(
      _loadCover(src, variant, loader).then((cover) {
        if (mounted && epoch == _loadEpoch && cover != null) {
          setState(() => _cover = cover);
        }
      }),
    );
  }

  static Future<ImageProvider<Object>?> _loadCover(
    MediaSource source,
    MediaVariant variant,
    DetailCdCoverLoader? loader,
  ) async {
    try {
      if (loader != null) {
        final bytes = await loader(variant, source);
        return bytes == null || bytes.isEmpty ? null : MemoryImage(bytes);
      }
      if (!MediaSourceLocation.usesDirectPath(source.kind, source.location)) {
        return null;
      }
      final absPath = LocalSourceGateway(
        rootPath: source.location,
      ).resolveAbsolutePath(variant.relativePath);
      final audioFile = File(absPath);
      final raf = await audioFile.open();
      try {
        final dir = audioFile.parent;
        const coverNames = <String>[
          'cover.jpg',
          'cover.png',
          'cover.webp',
          'folder.jpg',
          'folder.png',
          'front.jpg',
          'front.png',
        ];
        for (final name in coverNames) {
          final candidate = File(p.join(dir.path, name));
          // 目录原图按卡片宽度解码，避免额外保留整张文件字节或长期缓存缺图状态。
          try {
            if (await candidate.length() > 0) return FileImage(candidate);
          } on FileSystemException {
            continue;
          }
        }

        final header = await raf.read(1536 * 1024);
        if (header.isEmpty) return null;
        final bytes = AudioAssetExtractor.extractEmbeddedCoverFromHeaderBytes(
          header,
        );
        return bytes == null || bytes.isEmpty ? null : MemoryImage(bytes);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final v = widget.variant;
    final ext = MediaDisplayFormatter.fileExtensionUpper(v.fileName);
    final subLine = MediaDisplayFormatter.formatBytes(v.fileSize);
    final shared =
        widget.showSeriesSharedBadge &&
        v.assetScope == SupplementaryAssetScope.seriesShared;
    final displayTitle =
        (widget.displayTitleOverride != null &&
            widget.displayTitleOverride!.trim().isNotEmpty)
        ? widget.displayTitleOverride!.trim()
        : _stripAssetExtension(v.fileName);
    final borderColor = _hovered
        ? KonataPlaybackTokens.activeGlassBorder(palette)
        : KonataPlaybackTokens.glassBorder(palette);

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.15,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: SizedBox(
            width: widget.cardWidth,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedContainer(
                  duration: KonataTheme.motionDuration(
                    context,
                    KonataTheme.motionFast,
                  ),
                  curve: Curves.easeOutCubic,
                  decoration: BoxDecoration(
                    borderRadius: KonataTheme.borderRadiusCard,
                    border: Border.all(color: borderColor, width: 1.0),
                    boxShadow: [
                      BoxShadow(
                        color: KonataPlaybackTokens.shadowColor(palette),
                        blurRadius: 14,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: KonataTheme.borderRadiusTile,
                    child: AspectRatio(
                      aspectRatio: 1.0,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (_cover case final cover?)
                            Image(
                              image: ResizeImage.resizeIfNeeded(
                                ((widget.resolvedMaxTextWidth ??
                                            (widget.cardWidth.isFinite
                                                ? widget.cardWidth
                                                : 176.0)) *
                                        (MediaQuery.maybeDevicePixelRatioOf(
                                              context,
                                            ) ??
                                            2.0))
                                    .round()
                                    .clamp(160, 420),
                                null,
                                cover,
                              ),
                              fit: BoxFit.cover,
                              filterQuality: FilterQuality.medium,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) =>
                                  _buildOpticalDiscFallback(),
                            )
                          else
                            _buildOpticalDiscFallback(),
                          if (!KonataAdaptiveTokens.isAndroid && _hovered)
                            const IgnorePointer(
                              child: ColoredBox(
                                color: KonataTheme.scrimBlackLight,
                              ),
                            ),
                          if (shared || ext.isNotEmpty)
                            Positioned(
                              top: 6,
                              left: 6,
                              right: 6,
                              child: Wrap(
                                alignment: shared
                                    ? WrapAlignment.spaceBetween
                                    : WrapAlignment.end,
                                spacing: 4,
                                runSpacing: 4,
                                children: [
                                  if (shared) const _MiniTag(label: '系列共用'),
                                  if (ext.isNotEmpty) _MiniTag(label: ext),
                                ],
                              ),
                            ),
                          if (!KonataAdaptiveTokens.isAndroid && _hovered)
                            Center(
                              child: Container(
                                width: 36,
                                height: 36,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: KonataTheme.scrimBlackDense,
                                  border: Border.all(
                                    color: KonataTheme.overlayWhiteBorderStrong,
                                    width: 1,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: const Icon(
                                  Icons.play_arrow_rounded,
                                  size: 20,
                                  color: KonataTheme.pureWhite,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                EllipsisTextWithTooltip(
                  text: displayTitle,
                  maxLines: 1,
                  maxWidth: widget.resolvedMaxTextWidth,
                  textScaler: widget.textScaler,
                  deferTooltipToHover: widget.deferTooltipToHover,
                  style: KonataTheme.detailTextStyle(
                    palette: palette,
                    color: (widget.onDarkBackdrop || palette.isDark)
                        ? (_hovered
                              ? KonataTheme.pureWhite
                              : KonataTheme.overlayWhiteTextStrong)
                        : palette.textPrimary,
                    fontSize: KonataTheme.fontSizeBodyXs,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (subLine.isNotEmpty) ...[
                  const SizedBox(height: 1.5),
                  EllipsisTextWithTooltip(
                    text: subLine,
                    maxLines: 1,
                    maxWidth: widget.resolvedMaxTextWidth,
                    textScaler: widget.textScaler,
                    deferTooltipToHover: widget.deferTooltipToHover,
                    style: KonataTheme.detailTextStyle(
                      palette: palette,
                      color: (widget.onDarkBackdrop || palette.isDark)
                          ? KonataTheme.overlayWhiteTextMuted
                          : palette.textMuted,
                      fontSize: KonataTheme.fontSizeCaptionXs,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOpticalDiscFallback() {
    final poster = widget.workPosterPath?.trim() ?? '';
    final loader = widget.imageLoader;
    if (poster.isEmpty || loader == null) {
      return KonataCdDiscPlaceholder(hovered: _hovered);
    }
    final owner = widget.workId ?? widget.variant.workId;
    return KonataCoverAlignmentBuilder(
      url: poster,
      owner: owner,
      loader: detailArtworkLoader(loader, owner: owner),
      isPosterFallback: true,
      targetAspectRatio: 1.0,
      builder: (context, alignment) => DetailManagedImage(
        poster,
        loader: loader,
        owner: owner,
        artwork: ManagedArtwork.poster,
        fit: BoxFit.cover,
        alignment: alignment,
        decodeWidth: 512,
        errorBuilder: (_, _, _) => KonataCdDiscPlaceholder(hovered: _hovered),
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  const _MiniTag({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
      decoration: BoxDecoration(
        color: KonataPlaybackTokens.glassSurface(p),
        border: Border.all(
          color: KonataPlaybackTokens.glassBorder(p),
          width: 0.8,
        ),
        borderRadius: KonataTheme.borderRadiusChip,
      ),
      child: KonataCapsuleText(
        label,
        style: TextStyle(
          color: p.textPrimary,
          fontSize: KonataTheme.fontSizeBadge,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
