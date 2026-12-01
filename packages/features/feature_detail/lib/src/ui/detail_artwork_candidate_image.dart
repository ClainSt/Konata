import 'dart:async';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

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

  Widget _failure(BuildContext context, Object error, StackTrace? stackTrace) {
    final reason = error is ArtworkFetchFailure
        ? switch (error.kind) {
            ArtworkFetchFailureKind.network => '网络请求失败',
            ArtworkFetchFailureKind.httpResponse => '图源响应异常',
            ArtworkFetchFailureKind.notFound => '图源返回不存在',
            ArtworkFetchFailureKind.invalidData => '图片数据无效',
            ArtworkFetchFailureKind.localMissing => '本地图片不存在',
            ArtworkFetchFailureKind.localRead => '本地图片读取失败',
            ArtworkFetchFailureKind.invalidPath => '图片地址无效',
            ArtworkFetchFailureKind.cancelled => '图片请求已取消',
          }
        : error is KonataManagedImageFailure
        ? switch (error.kind) {
            KonataManagedImageFailureKind.emptyAddress => '图片地址为空',
            KonataManagedImageFailureKind.emptyBytes => '图片字节为空',
            KonataManagedImageFailureKind.decode =>
              error.fromMemoryCache ? '缓存图片解码失败' : '图片解码失败',
          }
        : '图片加载失败';
    final cacheReason = error is ArtworkFetchFailure
        ? switch (error.cacheIssue) {
            ArtworkCacheReadIssue.readFailed => '缓存读取失败',
            ArtworkCacheReadIssue.invalidPayload => '缓存数据无效',
            null => null,
          }
        : null;
    final message = [reason, ?cacheReason, '点击重试'].join('，');
    return ArtworkErrorFallback(
      compact: widget.compact,
      message: message,
      onRetry: () => setState(() => _retryEpoch++),
    );
  }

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
      if (error is ArtworkFetchFailure &&
          error.kind == ArtworkFetchFailureKind.cancelled) {
        return _failure(context, error, stackTrace);
      }
      if (original != null &&
          original.isNotEmpty &&
          original != widget.previewPath.trim()) {
        return _image(original, _failure);
      }
      return _failure(context, error, stackTrace);
    });
  }
}
