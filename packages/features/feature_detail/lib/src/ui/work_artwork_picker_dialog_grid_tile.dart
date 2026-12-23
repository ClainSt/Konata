part of 'work_artwork_picker_dialog.dart';

class _ArtworkGridTile extends StatefulWidget {
  const _ArtworkGridTile({
    super.key,
    required this.option,
    required this.kind,
    required this.workId,
    required this.imageLoader,
    required this.selected,
    required this.isCurrentSaved,
    required this.onTap,
  });

  final WorkArtworkOption option;
  final WorkArtworkKind kind;
  final String workId;
  final ManagedImageLoader imageLoader;
  final bool selected;
  final bool isCurrentSaved;
  final VoidCallback onTap;

  @override
  State<_ArtworkGridTile> createState() => _ArtworkGridTileState();
}

class _ArtworkGridTileState extends State<_ArtworkGridTile> {
  bool _hovered = false;
  Size? _resolvedSize;
  int _resolutionEpoch = 0;

  @override
  void didUpdateWidget(covariant _ArtworkGridTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.option.filePath != widget.option.filePath ||
        oldWidget.option.previewPath != widget.option.previewPath ||
        oldWidget.imageLoader != widget.imageLoader ||
        oldWidget.workId != widget.workId ||
        oldWidget.kind != widget.kind) {
      _resolutionEpoch++;
      _resolvedSize = null;
    }
  }

  void _observeResolution(ui.Image image, ImageProvider provider) {
    if (!mounted || _resolvedSize != null) return;
    final epoch = _resolutionEpoch;
    final size = Size(image.width.toDouble(), image.height.toDouble());
    // 缓存首帧可能在构建期同步送达，仅保留尺寸并在本帧布局后更新同一候选。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || epoch != _resolutionEpoch || _resolvedSize != null) {
        return;
      }
      setState(() => _resolvedSize = size);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final option = widget.option;
    final selected = widget.selected;
    final isLogo = widget.kind == WorkArtworkKind.logo;
    final isPoster = widget.kind == WorkArtworkKind.poster || widget.kind == WorkArtworkKind.portraitBackdrop;
    final previewUrl = option.previewPath?.trim().isNotEmpty == true ? option.previewPath!.trim() : option.filePath;
    final resolutionText =
        option.resolutionLabel ??
        (_resolvedSize != null ? '${_resolvedSize!.width.round()}×${_resolvedSize!.height.round()}' : null);
    final badges = [
      _buildSourceBadge(option),
      if (option.langTag?.trim().isNotEmpty ?? false)
        ArtworkOverlayMiniBadge(text: option.langTag!, backgroundColor: KonataTheme.scrimBlackDeep),
    ];

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: KonataOverlayStyle.reduced(context) ? Duration.zero : KonataTheme.motionFast,
          decoration: BoxDecoration(borderRadius: KonataTheme.borderRadiusControl, color: p.softFill),
          padding: const EdgeInsets.all(1),
          foregroundDecoration: BoxDecoration(
            borderRadius: KonataTheme.borderRadiusControl,
            border: Border.all(
              color: selected ? p.accent : (_hovered ? p.hoverBorder : p.posterBorder),
              width: selected ? 2.2 : 1.0,
            ),
          ),
          child: ClipRRect(
            borderRadius: KonataTheme.borderRadiusThumb,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (isLogo) const DarkLogoCheckerBackground(),
                Padding(
                  padding: isLogo ? const EdgeInsets.all(12) : EdgeInsets.zero,
                  child: DetailArtworkCandidateImage(
                    previewPath: previewUrl,
                    originalPath: option.filePath,
                    keyPrefix: 'tile',
                    loader: widget.imageLoader,
                    owner: widget.workId,
                    artwork: isLogo
                        ? ManagedArtwork.logo
                        : (isPoster ? ManagedArtwork.poster : ManagedArtwork.backdrop),
                    decodeWidth: isLogo ? 720 : 480,
                    fit: BoxFit.contain,
                    compact: true,
                    onImageResolved: resolutionText == null ? _observeResolution : null,
                  ),
                ),
                ArtworkCandidateBadges(
                  labels: badges,
                  status: selected || widget.isCurrentSaved
                      ? ArtworkOverlayMiniBadge(
                          text: selected ? '已选' : '当前',
                          backgroundColor: selected ? p.accent : KonataTheme.scrimBlackDeep,
                          borderColor: selected ? KonataTheme.overlayWhiteTextMid : null,
                          fontWeight: FontWeight.w700,
                        )
                      : null,
                  resolution: resolutionText,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _compactSourceLabel(String raw) {
    final trimmed = raw.trim();
    if (trimmed == 'TMDB 第0季' || RegExp(r'^TMDB\s*第\s*0\s*季$').hasMatch(trimmed)) {
      return 'TMDB·SP';
    }
    final seasonMatch = RegExp(r'^TMDB\s*第\s*(\d+)\s*季$').firstMatch(trimmed);
    if (seasonMatch != null) {
      return 'TMDB·S${seasonMatch.group(1)}';
    }
    return trimmed;
  }

  Widget _buildSourceBadge(WorkArtworkOption option) {
    final displayLabel = _compactSourceLabel(option.sourceLabel);
    final isBangumi = option.isBangumi || displayLabel.startsWith('Bangumi');
    if (isBangumi) {
      return ArtworkOverlayMiniBadge(
        text: displayLabel,
        backgroundColor: KonataTheme.bangumiPink,
        fontWeight: FontWeight.w700,
        borderColor: KonataTheme.overlayWhiteStroke,
      );
    }
    if (displayLabel.startsWith('TMDB')) {
      return ArtworkOverlayMiniBadge(
        text: displayLabel,
        backgroundColor: KonataTheme.tmdbNavy,
        textGradient: KonataTheme.tmdbBrandGradient,
        fontWeight: FontWeight.w700,
        borderColor: KonataTheme.tmdbCyan.withValues(alpha: 0.28),
      );
    }
    if (option.isFanart || displayLabel.startsWith('Fanart')) {
      return ArtworkOverlayMiniBadge(
        text: displayLabel,
        backgroundColor: KonataTheme.specReleaseBlue.withValues(alpha: 0.24),
        fontWeight: FontWeight.w700,
        borderColor: KonataTheme.specReleaseBlue.withValues(alpha: 0.55),
      );
    }
    return ArtworkOverlayMiniBadge(text: displayLabel, backgroundColor: KonataTheme.scrimBlackDense);
  }
}
