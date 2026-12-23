part of 'work_artwork_picker_dialog.dart';

extension _CandidateLayout on _WorkArtworkPickerDialogState {
  _ClearLogoGalleryOrientation _resolveLogoOrientation() {
    var landscape = 0;
    var portrait = 0;
    for (final c in _candidates) {
      final w = c.width ?? 0;
      final h = c.height ?? 0;
      if (w <= 0 || h <= 0) continue;
      final ratio = w / h;
      if (ratio >= 1.25) {
        landscape++;
      } else if (ratio < 0.85) {
        portrait++;
      }
    }
    if (portrait > landscape) return _ClearLogoGalleryOrientation.portrait;
    return landscape > 0 ? _ClearLogoGalleryOrientation.landscape : _ClearLogoGalleryOrientation.compact;
  }

  String _buildCandidateHeaderText() {
    final hasBgm = _candidates.any((e) => e.isBangumi);
    final hasFanart = _candidates.any((e) => e.isFanart);
    final hasTmdb = _candidates.any((e) => !e.isBangumi && !e.isFanart);
    if (hasFanart) {
      final sources = <String>[if (hasBgm) 'Bangumi', if (hasTmdb) 'TMDB', 'Fanart.tv'];
      return '${sources.join(' / ')} 候选图片 (${_candidates.length})';
    }
    if (hasBgm && hasTmdb) {
      return 'Bangumi / TMDB 官方候选图片 (${_candidates.length})';
    }
    if (hasBgm) {
      return 'Bangumi 官方候选图片 (${_candidates.length})';
    }
    return 'TMDB 官方候选图集 (${_candidates.length})';
  }

  (SliverGridDelegate, EdgeInsets) _artworkGridLayout(
    BuildContext context,
    BoxConstraints constraints, {
    required bool isPoster,
    required bool isLogo,
    required _ClearLogoGalleryOrientation logoOrientation,
  }) {
    const spacing = 12.0;
    const padding = EdgeInsets.fromLTRB(4, 0, 4, 6);
    final usable = constraints.deflate(padding).biggest;
    final ratio = isPoster ? 2 / 3 : (isLogo ? logoOrientation.tileAspectRatio : 16 / 9);
    final badgeSize = MediaQuery.textScalerOf(context).scale(KonataTheme.fontSizeBadge);
    // 角标在单张卡片内换行，列数只考虑画幅、字号和实际可用空间。
    final minWidth = ratio < 1 ? math.max(112.0, 6 * badgeSize) : math.max(168.0, 9 * badgeSize);
    int columnsFor(double width) =>
        KonataLayoutSpace.columnsFor(usableWidth: usable.width, minTileWidth: width, spacing: spacing);
    int columnsToFit(double width) => ((usable.width + spacing) / (width + spacing)).ceil();
    final preferred = isPoster || isLogo
        ? columnsToFit(isPoster ? 152.0 : logoOrientation.maxCrossAxisExtent)
        : columnsFor(240);

    // 矮窗口优先多排一列，窄至无法加列时将整行居中，避免卡片底部落到操作栏下方。
    final widthByHeight = math.max(minWidth, usable.height * ratio);
    final count = math.max(preferred, columnsToFit(widthByHeight)).clamp(1, columnsFor(minWidth));
    final rowWidth = count * widthByHeight + (count - 1) * spacing;
    final inset = math.max(0.0, (usable.width - rowWidth) / 2);
    return (
      SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: count,
        mainAxisSpacing: spacing,
        crossAxisSpacing: spacing,
        childAspectRatio: ratio,
      ),
      padding + EdgeInsets.symmetric(horizontal: inset),
    );
  }
}
