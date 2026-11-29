import 'dart:async';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';

import 'detail_artwork_view.dart';
import 'video_frame_candidates_grid.dart';

/// 候选图片按预览、同资源原图、显式重试的顺序加载，保留候选身份及其他图片缓存。
class DetailArtworkCandidateImage extends StatefulWidget {
  const DetailArtworkCandidateImage({
    super.key,
    required this.previewPath,
    this.originalPath,
    required this.loader,
    required this.owner,
    required this.artwork,
    required this.decodeWidth,
    required this.fit,
    required this.compact,
    required this.keyPrefix,
    this.onImageResolved,
  });

  final String previewPath;
  final String? originalPath;
  final ManagedImageLoader loader;
  final String owner;
  final ManagedArtwork artwork;
  final int decodeWidth;
  final BoxFit fit;
  final bool compact;
  final String keyPrefix;
  final FutureOr<void> Function(ui.Image, ImageProvider)? onImageResolved;

  @override
  State<DetailArtworkCandidateImage> createState() =>
      _DetailArtworkCandidateImageState();
}

class _DetailArtworkCandidateImageState
    extends State<DetailArtworkCandidateImage> {
  int _retryEpoch = 0;

  @override
  void didUpdateWidget(covariant DetailArtworkCandidateImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.previewPath != widget.previewPath ||
        oldWidget.originalPath != widget.originalPath ||
        oldWidget.loader != widget.loader ||
        oldWidget.owner != widget.owner ||
        oldWidget.artwork != widget.artwork) {
      _retryEpoch = 0;
    }
  }

  Widget _failure(BuildContext context, Object error, StackTrace? stackTrace) =>
      ArtworkErrorFallback(
        compact: widget.compact,
        onRetry: () => setState(() => _retryEpoch++),
      );

  DetailManagedImage _image(String path, ImageErrorWidgetBuilder onError) =>
      DetailManagedImage(
        path,
        key: ValueKey('${widget.keyPrefix}_${path}_$_retryEpoch'),
        retryEpoch: _retryEpoch,
        loader: widget.loader,
        owner: widget.owner,
        artwork: widget.artwork,
        decodeWidth: widget.decodeWidth,
        fit: widget.fit,
        onImageResolved: widget.onImageResolved,
        errorBuilder: onError,
      );

  @override
  Widget build(BuildContext context) {
    final original = widget.originalPath?.trim();
    return _image(widget.previewPath, (context, error, stackTrace) {
      if (original != null &&
          original.isNotEmpty &&
          original != widget.previewPath.trim()) {
        return _image(original, _failure);
      }
      return _failure(context, error, stackTrace);
    });
  }
}
