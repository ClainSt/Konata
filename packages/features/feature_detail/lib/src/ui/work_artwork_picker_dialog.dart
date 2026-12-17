import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/work_artwork_options.dart';
import '../state/work_detail_controller.dart';
import 'artwork_crop_dialog.dart';
import 'detail_artwork_candidate_image.dart';
import 'video_frame_candidates_grid.dart';

/// 作品艺术图编辑目标类型。
enum WorkArtworkKind {
  /// 竖版海报封面（`2:3`）。
  poster,

  /// 横版背景原画（`16:9`）。
  backdrop,

  /// 竖版无字原画（`2:3` / 竖屏沉浸顶栏背景）。
  portraitBackdrop,

  /// 透明标题徽标（ClearLogo）。
  logo,
}

enum _ClearLogoGalleryOrientation {
  landscape(15 / 8, 200),
  portrait(4 / 5, 152),
  compact(4 / 3, 176);

  const _ClearLogoGalleryOrientation(this.tileAspectRatio, this.maxCrossAxisExtent);

  final double tileAspectRatio;
  final double maxCrossAxisExtent;
}

/// 编辑作品封面、背景原画与透明标题徽标的多源挑选与裁切弹窗。
class WorkArtworkPickerDialog extends StatefulWidget {
  /// 创建作品艺术图选择器弹窗。
  const WorkArtworkPickerDialog({
    super.key,
    required this.controller,
    required this.work,
    required this.imageLoader,
    required this.kind,
  });

  /// 详情页状态控制器。
  final WorkDetailController controller;

  /// 目标作品实体。
  final Work work;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;

  /// 当前编辑的图片槽位类型。
  final WorkArtworkKind kind;

  @override
  State<WorkArtworkPickerDialog> createState() => _WorkArtworkPickerDialogState();
}

class _WorkArtworkPickerDialogState extends State<WorkArtworkPickerDialog> {
  final TextEditingController _customPathCtrl = TextEditingController();
  final ScrollController _gridCtrl = ScrollController();
  final GlobalKey _formKey = GlobalKey();
  final GlobalKey _frameGridKey = GlobalKey();

  List<WorkArtworkOption> _candidates = const <WorkArtworkOption>[];
  List<VideoFrameSample> _extractedFrames = const <VideoFrameSample>[];
  String? _selectedPath;
  int? _selectedVideoFrameIndex;
  String? _initialAppliedPath;
  bool _loading = false;
  bool _saving = false;
  bool _localPickerBusy = false;
  bool _pickerChildVisible = false;
  bool _extractingFrames = false;
  int _extractBatchCount = 0;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _initialAppliedPath = switch (widget.kind) {
      WorkArtworkKind.poster => widget.work.posterPath?.trim(),
      WorkArtworkKind.backdrop => widget.work.backdropPath?.trim(),
      WorkArtworkKind.portraitBackdrop => widget.work.portraitBackdropPath?.trim(),
      WorkArtworkKind.logo => widget.work.logoPath?.trim(),
    };
    _selectedPath = _initialAppliedPath;
    if (_initialAppliedPath != null && _initialAppliedPath!.isNotEmpty) {
      _customPathCtrl.text = _initialAppliedPath!;
    }
    unawaited(_loadCandidates());
  }

  @override
  void dispose() {
    _disposed = true;
    _customPathCtrl.dispose();
    _gridCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadCandidates() async {
    // 重复触控可能发生在下一帧之前；先占用加载状态，不依赖按钮重绘去重。
    if (_loading || _saving || _disposed) return;
    setState(() => _loading = true);
    try {
      final options = await widget.controller.fetchArtworkOptions(includeLogos: widget.kind == WorkArtworkKind.logo);
      if (!mounted || ModalRoute.of(context)?.isActive == false) return;
      final list = switch (widget.kind) {
        WorkArtworkKind.poster => options.posters,
        WorkArtworkKind.backdrop => options.backdrops,
        WorkArtworkKind.portraitBackdrop => options.portraitBackdrops,
        WorkArtworkKind.logo => options.logos,
      };
      setState(() {
        _candidates = list;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || ModalRoute.of(context)?.isActive == false) return;
      setState(() => _loading = false);
      showKonataToast(context, '加载候选图片列表失败：$error', isError: true);
    }
  }

  Future<bool?> _openPickerChild(
    WidgetBuilder builder, {
    bool keepHiddenAfterSave = false,
    FocusNode? focusedBeforeOpening,
  }) async {
    if (_pickerChildVisible) return null;
    final parentRoute = ModalRoute.of(context);
    final previousFocus = focusedBeforeOpening ?? FocusScope.of(context).focusedChild;
    ModalRoute<bool>? childRoute;
    bool? saved;
    setState(() => _pickerChildVisible = true);
    try {
      saved = await showKonataGlassDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (childContext) {
          childRoute ??= ModalRoute.of<bool>(childContext);
          return builder(childContext);
        },
      );
      // 弹窗返回结果时反向动画仍在绘制，等到覆盖层移除再恢复父表面或释放裁切图片。
      await childRoute?.completed;
      return saved;
    } finally {
      if (mounted && !(keepHiddenAfterSave && saved == true)) {
        setState(() => _pickerChildVisible = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !_pickerChildVisible &&
              parentRoute?.isCurrent == true &&
              previousFocus?.context?.mounted == true) {
            previousFocus!.requestFocus();
          }
        });
      }
    }
  }

  Future<void> _pickLocalImage() async {
    if (_saving || _localPickerBusy || _pickerChildVisible) return;
    // 系统文件选择与原图解码期间也要拦截同一入口的重复激活。
    final focusedBeforeOpening = FocusScope.of(context).focusedChild;
    setState(() => _localPickerBusy = true);
    final parentRoute = ModalRoute.of(context);
    final isLogo = widget.kind == WorkArtworkKind.logo;
    try {
      final dialogTitle = switch (widget.kind) {
        WorkArtworkKind.poster => '选择本地封面海报图片',
        WorkArtworkKind.backdrop => '选择本地背景原画图片',
        WorkArtworkKind.portraitBackdrop => '选择本地竖版无字原画图片',
        WorkArtworkKind.logo => '选择本地透明标题徽标 (PNG/WebP)',
      };
      final picked = await widget.controller.pickLocalImageFile(dialogTitle: dialogTitle);
      if (!mounted || parentRoute?.isCurrent == false || picked == null || picked.trim().isEmpty) {
        return;
      }
      final sourcePath = picked.trim();

      if (isLogo) {
        setState(() => _saving = true);
        await widget.controller.saveLocalLogoArtwork(sourcePath, expected: widget.work);
        if (mounted && parentRoute?.isActive != false) {
          PaintingBinding.instance.imageCache.clear();
          completeKonataDialog(context, true);
        }
        return;
      }

      final loaded = await widget.controller.loadLocalArtworkForCrop(sourcePath);
      try {
        if (!mounted || parentRoute?.isCurrent == false) return;
        final savedFromCrop = await _openPickerChild(
          (_) => ArtworkCropDialog(
            source: loaded,
            isPoster: widget.kind == WorkArtworkKind.poster || widget.kind == WorkArtworkKind.portraitBackdrop,
            onSaveCrop: (rect) async {
              await widget.controller.cropAndSaveLocalArtwork(
                expected: widget.work,
                isPoster: widget.kind == WorkArtworkKind.poster,
                isPortraitBackdrop: widget.kind == WorkArtworkKind.portraitBackdrop,
                source: loaded,
                cropRect: rect,
              );
            },
          ),
          keepHiddenAfterSave: true,
          focusedBeforeOpening: focusedBeforeOpening,
        );
        if (savedFromCrop == true && mounted && parentRoute?.isActive != false) {
          PaintingBinding.instance.imageCache.clear();
          completeKonataDialog(context, true);
        }
      } finally {
        loaded.dispose();
      }
    } catch (error) {
      if (mounted && parentRoute?.isActive != false) {
        if (isLogo) setState(() => _saving = false);
        showKonataToast(context, '${isLogo ? '导入本地标题徽标失败' : '读取本地图片失败'}：$error', isError: true);
      }
    } finally {
      if (mounted) setState(() => _localPickerBusy = false);
    }
  }

  Future<void> _showCompletePoster() async {
    final path = _selectedPath?.trim();
    if (path == null || path.isEmpty || _saving || _localPickerBusy) return;
    final candidateIndex = _findMatchedCandidateIndex(path, _candidates);
    final originalPath = candidateIndex < 0 ? path : _candidates[candidateIndex].filePath;
    await _openPickerChild(
      (previewContext) => KonataGlassDialog(
        key: const ValueKey('detail_complete_poster_preview'),
        title: widget.kind == WorkArtworkKind.poster ? '完整海报' : '完整原画',
        width: 680,
        height: 620,
        actions: [
          KonataPillButton.ghost(compact: true, label: '关闭预览', onPressed: () => Navigator.of(previewContext).pop()),
        ],
        child: SizedBox.expand(
          child: DetailArtworkCandidateImage(
            previewPath: originalPath,
            keyPrefix: 'complete_poster_preview',
            loader: widget.imageLoader,
            owner: widget.work.id,
            artwork: ManagedArtwork.poster,
            decodeWidth: 1200,
            fit: BoxFit.contain,
            compact: false,
          ),
        ),
      ),
    );
  }

  Future<void> _extractMainVideoFrames() async {
    if (_extractingFrames || _saving) return;
    final batch = _extractBatchCount;
    setState(() {
      _extractingFrames = true;
      _extractBatchCount++;
    });
    try {
      final offset = (batch * 0.13) % 1.0;
      final frames = await widget.controller.extractBackdropFrameCandidates(
        sampleCount: 8,
        phaseOffset: offset,
        isCancelled: () => _disposed || !mounted,
      );
      if (!mounted) return;
      if (frames.isEmpty) {
        setState(() => _extractingFrames = false);
        showKonataToast(context, '未在正片文件中提取到可用的视频帧', isError: true);
        return;
      }
      setState(() {
        _extractedFrames = frames;
        _selectedVideoFrameIndex = 0;
        _selectedPath = null;
        _customPathCtrl.clear();
        _extractingFrames = false;
      });
      // 新一批默认选中第一帧。定位到整段抽帧网格，在滚动表单下也能直接看到选中的画面。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _selectedVideoFrameIndex != 0 || !identical(_extractedFrames, frames)) return;
        final grid = _frameGridKey.currentContext;
        if (grid != null) unawaited(Scrollable.ensureVisible(grid));
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _extractingFrames = false);
      showKonataToast(context, '正片视频抽帧失败：$error', isError: true);
    }
  }

  Future<void> _applySelection() async {
    if (_saving || _localPickerBusy) return;
    final frameIdx = _selectedVideoFrameIndex;
    if (frameIdx != null && frameIdx >= 0 && frameIdx < _extractedFrames.length) {
      setState(() => _saving = true);
      try {
        await widget.controller.applyExtractedBackdropFrame(
          _extractedFrames[frameIdx].imageBytes,
          expected: widget.work,
        );
        if (mounted) {
          PaintingBinding.instance.imageCache.clear();
          completeKonataDialog(context, true);
        }
      } catch (error) {
        if (mounted) {
          setState(() => _saving = false);
          showKonataToast(context, '保存视频抽帧失败：$error', isError: true);
        }
      }
      return;
    }

    final raw = (_selectedPath ?? _customPathCtrl.text).trim();
    if (raw.isEmpty) {
      showKonataToast(context, '请先选择候选图片或输入图片路径', isError: true);
      return;
    }
    setState(() => _saving = true);
    try {
      await switch (widget.kind) {
        WorkArtworkKind.poster => widget.controller.updateWorkArtwork(expected: widget.work, posterPath: raw),
        WorkArtworkKind.backdrop => widget.controller.updateWorkArtwork(expected: widget.work, backdropPath: raw),
        WorkArtworkKind.portraitBackdrop => widget.controller.updateWorkArtwork(
          expected: widget.work,
          portraitBackdropPath: raw,
        ),
        WorkArtworkKind.logo => widget.controller.updateWorkArtwork(expected: widget.work, logoPath: raw),
      };
      if (mounted) {
        PaintingBinding.instance.imageCache.clear();
        completeKonataDialog(context, true);
      }
    } catch (error) {
      if (mounted) {
        setState(() => _saving = false);
        showKonataToast(context, '应用选中图片失败：$error', isError: true);
      }
    }
  }

  Future<void> _resetToAuto({required bool reselect}) async {
    if (_saving || _localPickerBusy) return;
    setState(() => _saving = true);
    try {
      await widget.controller.resetArtworkLockToAuto(
        expected: widget.work,
        resetPoster: widget.kind == WorkArtworkKind.poster,
        resetBackdrop: widget.kind == WorkArtworkKind.backdrop,
        resetPortraitBackdrop: widget.kind == WorkArtworkKind.portraitBackdrop,
        resetLogo: widget.kind == WorkArtworkKind.logo,
      );
      if (mounted) {
        if (!reselect) PaintingBinding.instance.imageCache.clear();
        completeKonataDialog(context, true);
      }
    } catch (error) {
      if (mounted) {
        setState(() => _saving = false);
        showKonataToast(context, '${reselect ? '重新自动选图' : '恢复自动默认'}失败：$error', isError: true);
      }
    }
  }

  int _findMatchedCandidateIndex(String? path, List<WorkArtworkOption> candidates) {
    final target = path?.trim();
    if (target == null || target.isEmpty) return -1;
    for (var i = 0; i < candidates.length; i++) {
      final opt = candidates[i];
      if (opt.filePath.trim() == target || opt.previewPath?.trim() == target) {
        return i;
      }
    }
    return -1;
  }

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

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final isPoster = widget.kind == WorkArtworkKind.poster || widget.kind == WorkArtworkKind.portraitBackdrop;
    final isLogo = widget.kind == WorkArtworkKind.logo;
    final work = widget.work;
    final isLocked = switch (widget.kind) {
      WorkArtworkKind.poster => work.posterLocked,
      WorkArtworkKind.backdrop => work.backdropLocked,
      WorkArtworkKind.portraitBackdrop => work.portraitBackdropLocked,
      WorkArtworkKind.logo => work.logoLocked,
    };
    final canResetToAuto = isLocked && (work.tmdbId != null || work.bangumiId != null || work.tvdbId != null);
    final canReselect =
        !isLocked &&
        (widget.kind == WorkArtworkKind.poster || widget.kind == WorkArtworkKind.backdrop) &&
        (((work.tmdbId ?? 0) > 0 && work.tmdbMediaType != null) ||
            (work.bangumiId ?? 0) > 0 ||
            (work.tvdbId ?? 0) > 0) &&
        ArtworkRefCodec.isKnownRemotePath(_initialAppliedPath);

    final selectedIndex = _findMatchedCandidateIndex(_selectedPath, _candidates);
    final currentSavedIndex = _findMatchedCandidateIndex(_initialAppliedPath, _candidates);
    final logoOrientation = isLogo ? _resolveLogoOrientation() : _ClearLogoGalleryOrientation.landscape;
    final relayHealth = widget.controller.fanartRelayHealth;
    final dialogTitle = switch (widget.kind) {
      WorkArtworkKind.poster => '编辑作品封面海报',
      WorkArtworkKind.backdrop => '编辑作品背景原画',
      WorkArtworkKind.portraitBackdrop => '编辑竖版无字原画',
      WorkArtworkKind.logo => '编辑作品标题徽标',
    };

    final needsPosterPreview = isPoster && (_selectedPath?.trim().isNotEmpty ?? false);
    final body = KonataGlassDialog(
      width: 680,
      maxHeight: 620,
      title: dialogTitle,
      headerTrailing: needsPosterPreview
          ? KonataPillButton.ghost(
              label: widget.kind == WorkArtworkKind.poster ? '查看完整海报' : '查看完整原画',
              icon: Icons.fullscreen_rounded,
              compact: true,
              onPressed: (_saving || _localPickerBusy) ? null : _showCompletePoster,
            )
          : null,
      onClose: _saving ? null : () => Navigator.of(context).pop(false),
      actions: [
        if (canResetToAuto || canReselect)
          KonataPillButton.ghost(
            label: canReselect ? '重新自动选图' : '恢复自动抓取默认',
            compact: true,
            onPressed: (_saving || _localPickerBusy) ? null : () => _resetToAuto(reselect: canReselect),
          ),
        KonataPillButton.ghost(
          label: '取消',
          compact: true,
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
        ),
        KonataPillButton.primary(
          label: _saving ? '应用中...' : '应用选中图片',
          compact: true,
          onPressed: (_saving || _localPickerBusy) ? null : _applySelection,
        ),
      ],
      child: LayoutBuilder(
        builder: (context, constraints) {
          final scale = MediaQuery.textScalerOf(context).scale(KonataTheme.fontSizeBody) / KonataTheme.fontSizeBody;
          // 矮视口或大字体时让表单随候选区滚动，避免固定表单挤占图片操作空间。
          final scrollForm = constraints.maxHeight < 180 + 140 * scale;
          final form = KeyedSubtree(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LayoutBuilder(
                  builder: (context, constraints) {
                    final hasFrameAction = widget.kind == WorkArtworkKind.backdrop;
                    final narrow = constraints.maxWidth < (hasFrameAction ? 480 : 320);
                    final pathField = KonataSoftTextField(
                      controller: _customPathCtrl,
                      label: isLogo ? '透明徽标 URL、TMDB 路径或本地 PNG/WebP 路径' : '图片 URL、TMDB 路径或本地路径',
                      hintText: 'https://... 或本地图片路径',
                      onChanged: (value) => setState(() {
                        _selectedVideoFrameIndex = null;
                        _selectedPath = value.trim();
                      }),
                    );
                    final buttons = Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        KonataPillButton.secondary(
                          key: const ValueKey('artwork_picker_local_image_btn'),
                          label: '本地图片',
                          icon: Icons.folder_open_rounded,
                          compact: true,
                          onPressed: (_saving || _localPickerBusy) ? null : _pickLocalImage,
                        ),
                        if (hasFrameAction)
                          KonataPillButton.secondary(
                            key: const ValueKey('artwork_picker_extract_video_frames_btn'),
                            label: _extractingFrames ? '抽帧中...' : (_extractedFrames.isEmpty ? '视频抽帧' : '换一批'),
                            icon: _extractedFrames.isEmpty ? Icons.movie_filter_rounded : Icons.refresh_rounded,
                            compact: true,
                            onPressed: (_saving || _extractingFrames) ? null : _extractMainVideoFrames,
                          ),
                      ],
                    );
                    if (narrow) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          pathField,
                          const SizedBox(height: 8),
                          Align(alignment: Alignment.centerRight, child: buttons),
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(child: pathField),
                        const SizedBox(width: 8),
                        buttons,
                      ],
                    );
                  },
                ),
                if (relayHealth.isDegraded && relayHealth.message != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(
                      color: p.warning.withValues(alpha: 0.14),
                      borderRadius: KonataTheme.borderRadiusSm,
                      border: Border.all(color: p.warning.withValues(alpha: 0.35), width: 0.9),
                    ),
                    child: Text(
                      relayHealth.message!,
                      style: KonataTheme.captionStyle(p).copyWith(color: p.warning, height: 1.4),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                if (_extractedFrames.isNotEmpty || _candidates.isNotEmpty)
                  Text(
                    _extractedFrames.isNotEmpty ? '正片视频抽帧候选 (${_extractedFrames.length})' : _buildCandidateHeaderText(),
                    style: KonataTheme.bodyLabelStyle(p, color: p.textSecondary, fontSize: KonataTheme.fontSizeBodyXs),
                  ),
                if (!_loading && _candidates.isEmpty)
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '暂无在线候选图片',
                        style: KonataTheme.bodyLabelStyle(
                          p,
                          color: p.textSecondary,
                          fontSize: KonataTheme.fontSizeBodyXs,
                        ),
                      ),
                      KonataPillButton.secondary(
                        label: '重新加载候选',
                        compact: true,
                        onPressed: _saving ? null : _loadCandidates,
                      ),
                    ],
                  ),
                const SizedBox(height: 10),
              ],
            ),
          );
          final gallery = _buildGalleryBody(
            p: p,
            isPoster: isPoster,
            isLogo: isLogo,
            logoOrientation: logoOrientation,
            selectedIndex: selectedIndex,
            currentSavedIndex: currentSavedIndex,
            scrollHeader: scrollForm ? form : null,
          );
          if (scrollForm) return gallery;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              form,
              Expanded(child: gallery),
            ],
          );
        },
      ),
    );
    return Offstage(
      offstage: _pickerChildVisible,
      child: ExcludeFocus(
        excluding: _pickerChildVisible,
        child: ExcludeSemantics(excluding: _pickerChildVisible, child: body),
      ),
    );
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

  Widget _buildGalleryBody({
    required KonataPalette p,
    required bool isPoster,
    required bool isLogo,
    required _ClearLogoGalleryOrientation logoOrientation,
    required int selectedIndex,
    required int currentSavedIndex,
    Widget? scrollHeader,
  }) {
    Widget wrapGalleryState(Widget child) {
      if (scrollHeader == null) return child;
      return KonataDraggableScrollbar(
        controller: _gridCtrl,
        builder: (_, ctrl) => CustomScrollView(
          controller: ctrl,
          slivers: [
            SliverToBoxAdapter(child: scrollHeader),
            SliverFillRemaining(hasScrollBody: false, child: child),
          ],
        ),
      );
    }

    if (_loading || (_extractingFrames && _extractedFrames.isEmpty && _candidates.isEmpty)) {
      return wrapGalleryState(
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              if (_extractingFrames) ...[
                const SizedBox(height: 12),
                Text(
                  '正在从正片视频抽取候选画面（严格跳过特典）...',
                  style: KonataTheme.bodyLabelStyle(p, color: p.textSecondary, fontSize: KonataTheme.fontSizeBodyXs),
                ),
              ],
            ],
          ),
        ),
      );
    }

    if (_extractedFrames.isEmpty && _candidates.isEmpty) {
      return wrapGalleryState(_buildSinglePreview(p, isPoster: isPoster, isLogo: isLogo));
    }

    return KonataDraggableScrollbar(
      controller: _gridCtrl,
      builder: (_, ctrl) => LayoutBuilder(
        builder: (context, constraints) {
          final (gridDelegate, gridPadding) = _artworkGridLayout(
            context,
            constraints,
            isPoster: isPoster,
            isLogo: isLogo,
            logoOrientation: logoOrientation,
          );
          return CustomScrollView(
            controller: ctrl,
            slivers: [
              if (scrollHeader != null) SliverToBoxAdapter(child: scrollHeader),
              if (_extractedFrames.isNotEmpty)
                SliverPadding(
                  key: _frameGridKey,
                  padding: gridPadding.copyWith(top: 4, bottom: 10),
                  sliver: SliverGrid(
                    gridDelegate: gridDelegate,
                    delegate: SliverChildBuilderDelegate((_, index) {
                      return VideoFrameCandidateTile(
                        key: ValueKey('video_frame_candidate_$index'),
                        sample: _extractedFrames[index],
                        selected: _selectedVideoFrameIndex == index,
                        onTap: () => setState(() {
                          _selectedVideoFrameIndex = index;
                          _selectedPath = null;
                          _customPathCtrl.clear();
                        }),
                      );
                    }, childCount: _extractedFrames.length),
                  ),
                ),
              if (_candidates.isNotEmpty) ...[
                if (_extractedFrames.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(4, 6, 4, 10),
                      child: Text(
                        _buildCandidateHeaderText(),
                        style: KonataTheme.bodyLabelStyle(
                          p,
                          color: p.textSecondary,
                          fontSize: KonataTheme.fontSizeBodyXs,
                        ),
                      ),
                    ),
                  ),
                SliverPadding(
                  padding: gridPadding,
                  sliver: SliverGrid(
                    gridDelegate: gridDelegate,
                    delegate: SliverChildBuilderDelegate((_, index) {
                      final item = _candidates[index];
                      return _ArtworkGridTile(
                        key: ValueKey(item.filePath),
                        option: item,
                        kind: widget.kind,
                        workId: widget.work.id,
                        imageLoader: widget.imageLoader,
                        selected: _selectedVideoFrameIndex == null && index == selectedIndex,
                        isCurrentSaved: index == currentSavedIndex,
                        onTap: () => setState(() {
                          _selectedVideoFrameIndex = null;
                          _selectedPath = item.filePath;
                          _customPathCtrl.text = item.filePath;
                        }),
                      );
                    }, childCount: _candidates.length),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildSinglePreview(KonataPalette p, {required bool isPoster, required bool isLogo}) {
    final preview = _selectedPath ?? '';
    if (preview.isEmpty) {
      if (widget.kind != WorkArtworkKind.backdrop) {
        return const SizedBox.shrink();
      }
      return Center(
        child: Text(
          '可点击「视频抽帧」从正片取帧，或选择本地图片',
          textAlign: TextAlign.center,
          style: KonataTheme.bodyLabelStyle(p, color: p.textMuted),
        ),
      );
    }

    return Center(
      child: AspectRatio(
        aspectRatio: isPoster ? 2 / 3 : 16 / 9,
        child: ClipRRect(
          borderRadius: KonataTheme.borderRadiusCard,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (isLogo) const DarkLogoCheckerBackground(),
              Padding(
                padding: isLogo ? const EdgeInsets.all(16) : EdgeInsets.zero,
                child: DetailArtworkCandidateImage(
                  previewPath: preview,
                  keyPrefix: 'single_preview',
                  loader: widget.imageLoader,
                  owner: widget.work.id,
                  artwork: isLogo ? ManagedArtwork.logo : (isPoster ? ManagedArtwork.poster : ManagedArtwork.backdrop),
                  decodeWidth: isLogo ? 1200 : 780,
                  fit: BoxFit.contain,
                  compact: false,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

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
