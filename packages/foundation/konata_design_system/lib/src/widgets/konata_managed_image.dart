import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show PaintingContext, PipelineOwner, RenderObject, RenderProxyBox;
import 'package:material_ui/material_ui.dart';

import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';

part 'konata_managed_image_cover_framing.dart';
part 'konata_managed_image_frames.dart';

/// 通用受管图片字节加载回调（仅透传地址、物理目标宽度与可选分桶键，严守 0 业务依赖）。
typedef KonataManagedImageLoader =
    Future<Uint8List?> Function(String url, {required int targetWidth, Object? variantKey});

/// 受管图片组件自身能够确定的失败阶段，业务加载异常仍原样传播。
enum KonataManagedImageFailureKind { emptyAddress, emptyBytes, decode }

/// 记录解码阶段及已确认的内存字节缓存命中，不推断网络或磁盘缓存原因。
final class KonataManagedImageFailure extends StateError {
  KonataManagedImageFailure(this.kind, {this.fromMemoryCache = false, this.cause})
    : super(switch (kind) {
        KonataManagedImageFailureKind.emptyAddress => '图片地址为空',
        KonataManagedImageFailureKind.emptyBytes => '图片字节为空',
        KonataManagedImageFailureKind.decode => '图片解码失败',
      });

  final KonataManagedImageFailureKind kind;
  final bool fromMemoryCache;
  final Object? cause;
}

/// 将物理目标像素宽度向上规整至离散档位，避免窗口拖拽微调或不同尺寸卡片导致重复解码纹理。
int quantizeKonataImageWidth(int rawPhysicalWidth, {int maxWidth = 3840}) {
  const buckets = <int>[192, 256, 320, 384, 480, 640, 960, 1280, 1920, 2560, 3840];
  final clampedMax = maxWidth.clamp(1, 3840);
  final desired = rawPhysicalWidth.clamp(1, clampedMax);
  for (final bucket in buckets) {
    if (bucket >= desired) {
      return math.min(bucket, clampedMax);
    }
  }
  return clampedMax;
}

/// 进程内热点缩略图内存字节 LRU（避免海报墙快速复用网格项时异步磁盘读取造成首帧闪烁）。
final class KonataThumbnailByteLru {
  /// 创建有界内存字节缓存。
  KonataThumbnailByteLru({
    this.maxEntries = 180,
    this.maxBytesPerEntry = 2 * 1024 * 1024,
    this.maxTotalBytes = 32 * 1024 * 1024,
  }) : assert(maxEntries >= 0),
       assert(maxBytesPerEntry >= 0),
       assert(maxTotalBytes >= 0);

  /// 最大缓存条目数。
  final int maxEntries;

  /// 单张缓存字节大小上限（避免原画大背景挤占热点缩略图配额）。
  final int maxBytesPerEntry;

  /// 编码图片缓存总字节预算，独立于 Flutter 解码位图缓存。
  final int maxTotalBytes;

  final LinkedHashMap<Object, Uint8List> _entries = LinkedHashMap<Object, Uint8List>();
  int _totalBytes = 0;
  int _generation = 0;

  /// 当前保留的条目数。
  int get entryCount => _entries.length;

  /// 当前保守计费的字节数；视图按底层缓冲区大小计费。
  int get totalBytes => _totalBytes;

  int _weight(Uint8List bytes) => bytes.buffer.lengthInBytes;

  /// 命中时刷新 LRU 顺序并返回只读字节。
  Uint8List? get(Object key) {
    final hit = _entries.remove(key);
    if (hit == null) return null;
    _entries[key] = hit;
    return hit;
  }

  void _remove(Object key) {
    final previous = _entries.remove(key);
    if (previous != null) _totalBytes -= _weight(previous);
  }

  /// 同时按条目数与总字节预算淘汰最旧条目，替换时先扣除旧字节。
  void put(Object key, Uint8List bytes) {
    final weight = _weight(bytes);
    if (maxEntries <= 0 || bytes.isEmpty || weight > maxBytesPerEntry || weight > maxTotalBytes) {
      return;
    }
    _remove(key);
    _entries[key] = bytes;
    _totalBytes += weight;
    while (_entries.length > maxEntries || _totalBytes > maxTotalBytes) {
      _remove(_entries.keys.first);
    }
  }

  /// 仅驱逐当前仍为失败对象的条目，避免迟到的解码异常清除新图片。
  void evictIfSame(Object key, Uint8List bytes) {
    if (identical(_entries[key], bytes)) _remove(key);
  }

  /// 清空全部内存字节缓存（供后台收缩或测试复位调用）。
  void clear() {
    _generation++;
    _entries.clear();
    _totalBytes = 0;
  }
}

/// 供海报墙等高速列表共享的默认热点缩略图字节缓存。
final KonataThumbnailByteLru konataSharedThumbnailByteLru = KonataThumbnailByteLru();

/// 通用受管图片缓存键（以值语义判等，避免外层重建轻量闭包导致 `ImageCache` 失效）。
final class KonataManagedImageKey {
  /// 创建图片缓存键。
  const KonataManagedImageKey({
    required this.url,
    required this.targetWidth,
    required this.applyDecodeWidthCap,
    this.variantKey,
    this.loaderToken,
  });

  /// 图片地址或缓存路径。
  final String url;

  /// 目标物理解码宽度。
  final int targetWidth;

  /// 是否在解码器内部施加宽度上限。
  final bool applyDecodeWidthCap;

  /// 业务侧透传的分桶标识（如作品主键、艺术图槽位与分辨率档位组合）。
  final Object? variantKey;

  /// 可选加载器实例令牌（仅在单测覆盖加载器或需显式隔离缓存时传入）。
  final Object? loaderToken;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is KonataManagedImageKey &&
        other.url == url &&
        other.targetWidth == targetWidth &&
        other.applyDecodeWidthCap == applyDecodeWidthCap &&
        other.variantKey == variantKey &&
        other.loaderToken == loaderToken;
  }

  @override
  int get hashCode => Object.hash(url, targetWidth, applyDecodeWidthCap, variantKey, loaderToken);
}

/// 支持离散物理解码宽度与可选字节 LRU 的通用受管图片提供器。
class KonataManagedImageProvider extends ImageProvider<KonataManagedImageKey> {
  /// 创建受管图片提供器。
  const KonataManagedImageProvider(
    this.url, {
    required this.loader,
    required this.targetWidth,
    this.variantKey,
    this.loaderToken,
    this.applyDecodeWidthCap = false,
    this.byteLru,
  });

  /// 图片地址或相对路径。
  final String url;

  /// 异步字节加载回调。
  final KonataManagedImageLoader loader;

  /// 目标物理解码宽度。
  final int targetWidth;

  /// 业务侧分桶标识。
  final Object? variantKey;

  /// 可选加载器隔离令牌。
  final Object? loaderToken;

  /// 是否在原生解码阶段限制目标宽度。
  final bool applyDecodeWidthCap;

  /// 可选热点字节 LRU（用于高速滚动列表免闪烁复用）。
  final KonataThumbnailByteLru? byteLru;

  KonataManagedImageKey get _cacheKey => KonataManagedImageKey(
    url: url,
    targetWidth: targetWidth,
    applyDecodeWidthCap: applyDecodeWidthCap,
    variantKey: variantKey,
    loaderToken: loaderToken,
  );

  @override
  Future<KonataManagedImageKey> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<KonataManagedImageKey>(_cacheKey);

  @override
  ImageStreamCompleter loadImage(KonataManagedImageKey key, ImageDecoderCallback decode) {
    return MultiFrameImageStreamCompleter(codec: _decode(key, decode), scale: 1, debugLabel: key.url);
  }

  Future<ui.Codec> _decode(KonataManagedImageKey key, ImageDecoderCallback decode) async {
    Uint8List? bytes;
    final lru = byteLru;
    final generation = lru?._generation;
    try {
      bytes = lru?.get(key);
      final fromMemoryCache = bytes != null && bytes.isNotEmpty;
      if (bytes == null || bytes.isEmpty) {
        bytes = await loader(key.url, targetWidth: key.targetWidth, variantKey: key.variantKey);
        // 清理前启动的异步加载仍可解码展示，但不回填已清理的缓存。
        if (bytes != null && bytes.isNotEmpty && lru?._generation == generation) {
          lru?.put(key, bytes);
        }
      }
      if (bytes == null || bytes.isEmpty) {
        throw KonataManagedImageFailure(KonataManagedImageFailureKind.emptyBytes);
      }
      // 只在真实解码边界转换异常，加载器抛出的网络、文件等错误不改变类型。
      try {
        final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        if (!key.applyDecodeWidthCap || key.targetWidth <= 0) {
          return await decode(buffer);
        }
        return await decode(
          buffer,
          getTargetSize: (int intrinsicWidth, int intrinsicHeight) {
            if (intrinsicWidth > key.targetWidth) {
              return ui.TargetImageSize(width: key.targetWidth);
            }
            return ui.TargetImageSize(width: intrinsicWidth, height: intrinsicHeight);
          },
        );
      } catch (error, stack) {
        Error.throwWithStackTrace(
          KonataManagedImageFailure(
            KonataManagedImageFailureKind.decode,
            fromMemoryCache: fromMemoryCache,
            cause: error,
          ),
          stack,
        );
      }
    } catch (_) {
      // 解码失败时移除对应编码字节，避免重试反复命中损坏数据。
      if (bytes != null) byteLru?.evictIfSame(key, bytes);
      PaintingBinding.instance.imageCache.evict(key);
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is KonataManagedImageProvider &&
        other.url == url &&
        other.targetWidth == targetWidth &&
        other.variantKey == variantKey &&
        other.loaderToken == loaderToken &&
        other.applyDecodeWidthCap == applyDecodeWidthCap &&
        other.byteLru == byteLru;
  }

  @override
  int get hashCode => Object.hash(url, targetWidth, variantKey, loaderToken, applyDecodeWidthCap, byteLru);
}

/// 同一受管图片构建背景和前景时，使用该次 Image 的实际背景子节点。
///
/// 帧凭借仅在同步构建回调内有效；包括加载、错误或无法验证来源时都保留
/// 原背景或其占位，并传递空帧。
typedef KonataManagedImageSceneFrameBuilder =
    Widget Function(BuildContext context, Widget artworkChild, KonataManagedImageSceneFrame? frame);

/// 构建当前图片场景时提供的同步帧凭借，不持有额外的图像资源。
final class KonataManagedImageSceneFrame {
  KonataManagedImageSceneFrame._(
    this._image, {
    required this.sourceGeneration,
    required this.frameIndex,
    required this.scale,
  });

  ui.Image? _image;
  bool _cloned = false;

  /// 标识同一受管图片已验证的来源代次。
  final Object sourceGeneration;

  /// Flutter 当前图片流的帧序号。
  final int frameIndex;

  /// 实际 RawImage 的图片比例。
  final double scale;

  /// 回调内至多克隆一次；返回的图像必须由调用者释放。
  ///
  /// 回调结束后或再次调用时返回空。不能保留借用的原句柄。
  ui.Image? cloneImage() {
    final image = _image;
    if (image == null || _cloned) return null;
    _cloned = true;
    return image.clone();
  }
}

/// Konata 三端统一通用受管图片组件（严格 0 Riverpod、0 业务依赖）。
///
/// 统一替代海报墙与详情页重复图片加载器，支持：
/// - 物理分辨率离散分档与 `ResizeImage` 显存上限保护；
/// - 可选原画高精模式（背景原画 / 透明徽标）；
/// - 可选热点字节 LRU 与首帧解码完成回调。
class KonataManagedImage extends StatefulWidget {
  /// 创建通用受管图片组件。
  const KonataManagedImage({
    super.key,
    required this.url,
    required this.loader,
    this.variantKey,
    this.loaderToken,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.decodeWidth = 1024,
    this.explicitTargetWidth,
    this.keepFullResolution = false,
    this.fullResolutionMaxWidth = 2560,
    this.devicePixelRatio,
    this.filterQuality,
    this.placeholder,
    this.errorBuilder,
    this.onImageResolved,
    this.paintedFrameFeed,
    this.sceneFrameBuilder,
    this.useThumbnailByteLru = false,
    this.byteLru,
  });

  /// 图片地址或缓存路径（为空时直接展示兜底视图）。
  final String? url;

  /// 异步字节加载回调。
  final KonataManagedImageLoader loader;

  /// 业务侧分桶标识（透传给加载器并参与缓存判等）。
  final Object? variantKey;

  /// 可选加载器隔离令牌。
  final Object? loaderToken;

  /// 可选逻辑宽度。
  final double? width;

  /// 可选逻辑高度。
  final double? height;

  /// 图像适配填充模式。
  final BoxFit fit;

  /// 图像对齐锚点。
  final AlignmentGeometry alignment;

  /// 常规缩略图最大物理解码宽度上限。
  final int decodeWidth;

  /// 显式锁定目标解码宽度（传入且 `> 0` 时跳过自适应布局测算）。
  final int? explicitTargetWidth;

  /// 是否开启高精原画解码通道（适用于全屏背景或透明徽标）。
  final bool keepFullResolution;

  /// 高精原画模式下的最大物理解码宽度上限。
  final int fullResolutionMaxWidth;

  /// 可选设备像素比覆写。
  final double? devicePixelRatio;

  /// 可选 GPU 采样滤镜质量覆写。
  final FilterQuality? filterQuality;

  /// 首帧加载期间占位组件。
  final Widget? placeholder;

  /// 空地址或加载失败兜底构建器。
  final ImageErrorWidgetBuilder? errorBuilder;

  /// 首帧位图解码通知；图像由观察器持有，回调若需异步读取须返回对应 Future。
  /// 回调结束后观察器释放图像；若需继续持有，应自行克隆并负责释放。
  final FutureOr<void> Function(ui.Image image, ImageProvider provider)? onImageResolved;

  /// 只由实际画帧填充的可选出口；每个显示实例使用自己的出口。
  final KonataManagedImageFrameFeed? paintedFrameFeed;

  /// 从原图子节点同步构建场景。与另一帧出口或解码观察器并用时不启用。
  final KonataManagedImageSceneFrameBuilder? sceneFrameBuilder;

  /// 是否启用默认热点缩略图内存字节 LRU。
  final bool useThumbnailByteLru;

  /// 自定义热点缩略图内存字节 LRU 实例。
  final KonataThumbnailByteLru? byteLru;

  @override
  State<KonataManagedImage> createState() => _KonataManagedImageState();
}

class _KonataManagedImageState extends State<KonataManagedImage> {
  ImageProvider? _frameProvider;
  Object? _sourceGeneration;

  ImageProvider? _sceneProvider;
  KonataManagedImageKey? _sceneKey;
  Object? _sceneGeneration;

  void _trackSceneSource(ImageProvider? provider, KonataManagedImageKey? key) {
    if (provider == null || key == null) {
      _sceneProvider = null;
      _sceneKey = null;
      _sceneGeneration = null;
      return;
    }
    if (_sceneKey != key) {
      _sceneGeneration = Object();
    } else if (_sceneProvider != provider) {
      // 不同 provider 可能命中相同缓存流，Image 不会重置其旧帧序号。
      _sceneGeneration = null;
    }
    _sceneProvider = provider;
    _sceneKey = key;
  }

  Widget _buildScene(
    BuildContext context,
    KonataManagedImageSceneFrameBuilder builder,
    Widget child, {
    int? frame,
    Object? generation,
  }) {
    final raw = child is Semantics ? child.child : child;
    final image = raw is RawImage ? raw.image : null;
    final borrowed =
        raw is RawImage &&
            image != null &&
            raw.scale.isFinite &&
            raw.scale > 0 &&
            frame != null &&
            generation != null &&
            identical(generation, _sceneGeneration)
        ? KonataManagedImageSceneFrame._(image, sourceGeneration: generation, frameIndex: frame, scale: raw.scale)
        : null;
    try {
      return builder(context, child, borrowed);
    } finally {
      borrowed?._image = null;
    }
  }

  Widget _paintMarker(Widget child, KonataManagedImageFrameFeed feed, {int? frame, Object? generation}) {
    // 锁版原生 Image 在 frameBuilder 交出同一 RawImage（外有语义包装）。
    // 不解析其它子树；未收到新帧时即使旧画面仍可见也不借出。
    final raw = child is Semantics ? child.child : child;
    final image = raw is RawImage ? raw.image : null;
    return _KonataManagedImagePaintMarker(
      feed: feed,
      source: raw is RawImage && image != null && frame != null && generation != null
          ? (image: image, scale: raw.scale, generation: generation, index: frame)
          : null,
      child: child,
    );
  }

  Widget _buildForLogicalWidth(BuildContext context, double logicalWidth) {
    final cleanUrl = widget.url?.trim() ?? '';
    final feed = widget.paintedFrameFeed;
    final scene = feed == null && widget.onImageResolved == null ? widget.sceneFrameBuilder : null;
    if (cleanUrl.isEmpty) {
      _trackSceneSource(null, null);
      _frameProvider = null;
      _sourceGeneration = null;
      final fallback = _buildError(
        context,
        KonataManagedImageFailure(KonataManagedImageFailureKind.emptyAddress),
        null,
      );
      if (scene != null) return _buildScene(context, scene, fallback);
      return feed == null ? fallback : _paintMarker(fallback, feed);
    }

    final int target;
    final explicit = widget.explicitTargetWidth;
    if (explicit != null && explicit > 0) {
      target = explicit;
    } else {
      final dpr = widget.devicePixelRatio ?? MediaQuery.devicePixelRatioOf(context);
      final rawPhysicalWidth = (logicalWidth * dpr).ceil().clamp(1, 3840);
      if (widget.keepFullResolution) {
        final displayMax = math
            .max(rawPhysicalWidth, math.min(1920, widget.fullResolutionMaxWidth))
            .clamp(1, widget.fullResolutionMaxWidth);
        target = quantizeKonataImageWidth(math.min(rawPhysicalWidth, displayMax), maxWidth: displayMax);
      } else {
        target = quantizeKonataImageWidth(rawPhysicalWidth.clamp(1, widget.decodeWidth), maxWidth: widget.decodeWidth);
      }
    }

    final effectiveLru = widget.byteLru ?? (widget.useThumbnailByteLru ? konataSharedThumbnailByteLru : null);

    final baseProvider = KonataManagedImageProvider(
      cleanUrl,
      loader: widget.loader,
      targetWidth: target,
      variantKey: widget.variantKey,
      loaderToken: widget.loaderToken,
      applyDecodeWidthCap: widget.keepFullResolution,
      byteLru: effectiveLru,
    );
    final effectiveProvider = widget.keepFullResolution
        ? baseProvider
        : ResizeImage.resizeIfNeeded(target, null, baseProvider);
    final filterQuality =
        widget.filterQuality ?? (widget.keepFullResolution ? FilterQuality.high : FilterQuality.medium);

    if (feed == null) {
      _frameProvider = null;
      _sourceGeneration = null;
    } else if (_frameProvider != effectiveProvider) {
      _frameProvider = effectiveProvider;
      _sourceGeneration = Object();
    }
    final generation = _sourceGeneration;
    _trackSceneSource(
      scene == null ? null : effectiveProvider,
      // 只接受原图直连路径；不猜 ResizeImage 的实际流键。
      scene != null && widget.keepFullResolution ? baseProvider._cacheKey : null,
    );
    final sceneGeneration = _sceneGeneration;
    final imageWidget = Image(
      image: effectiveProvider,
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      alignment: widget.alignment,
      filterQuality: filterQuality,
      gaplessPlayback: true,
      frameBuilder: widget.placeholder == null && feed == null && scene == null
          ? null
          : (context, child, frame, wasSynchronouslyLoaded) {
              final effective = wasSynchronouslyLoaded || frame != null ? child : (widget.placeholder ?? child);
              if (scene != null) {
                return _buildScene(context, scene, effective, frame: frame, generation: sceneGeneration);
              }
              return feed == null ? effective : _paintMarker(effective, feed, frame: frame, generation: generation);
            },
      errorBuilder: scene != null
          ? (context, error, stack) => _buildScene(context, scene, _buildError(context, error, stack))
          : feed == null
          ? _buildError
          : (context, error, stack) => _paintMarker(_buildError(context, error, stack), feed),
    );

    final observer = widget.onImageResolved;
    if (observer == null) return imageWidget;
    return _KonataImageDecodeObserver(provider: effectiveProvider, onImageResolved: observer, child: imageWidget);
  }

  Widget _buildError(BuildContext context, Object error, StackTrace? stackTrace) {
    final custom = widget.errorBuilder;
    if (custom != null) {
      return custom(context, error, stackTrace);
    }
    final p = context.palette;
    return Container(
      width: widget.width,
      height: widget.height,
      color: p.softFill,
      alignment: Alignment.center,
      child: Icon(Icons.broken_image_outlined, size: 18, color: p.textMuted.withValues(alpha: 0.45)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final explicitTarget = widget.explicitTargetWidth;
    if (explicitTarget != null && explicitTarget > 0) {
      return _buildForLogicalWidth(context, explicitTarget.toDouble());
    }
    final explicitWidth = widget.width;
    if (explicitWidth != null && explicitWidth.isFinite && explicitWidth > 0) {
      return _buildForLogicalWidth(context, explicitWidth);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final logicalWidth = constraints.hasBoundedWidth ? constraints.maxWidth : 1280.0;
        return _buildForLogicalWidth(context, logicalWidth);
      },
    );
  }
}

typedef _KonataManagedImageSource = ({ui.Image image, double scale, Object generation, int index});

class _KonataManagedImagePaintMarker extends SingleChildRenderObjectWidget {
  const _KonataManagedImagePaintMarker({required this.feed, required this.source, required super.child});

  final KonataManagedImageFrameFeed feed;
  final _KonataManagedImageSource? source;

  @override
  _KonataManagedImagePaintRenderBox createRenderObject(BuildContext context) =>
      _KonataManagedImagePaintRenderBox(feed, source);

  @override
  void updateRenderObject(BuildContext context, _KonataManagedImagePaintRenderBox renderObject) =>
      renderObject.updateSource(feed, source);
}

class _KonataManagedImagePaintRenderBox extends RenderProxyBox {
  _KonataManagedImagePaintRenderBox(this._feed, this._source);

  KonataManagedImageFrameFeed _feed;
  _KonataManagedImageSource? _source;

  void updateSource(KonataManagedImageFrameFeed feed, _KonataManagedImageSource? source) {
    if (identical(feed, _feed)) {
      if (source == _source) return;
      _feed._clear(this);
    } else {
      if (attached) _feed._unregister(this);
      _feed = feed;
      if (attached) _feed._register(this);
    }
    _source = source;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    final source = _source;
    if (source == null || child == null || size.isEmpty) {
      _feed._clear(this);
      return;
    }
    _feed._publish(this, (
      image: source.image,
      scale: source.scale,
      sourceGeneration: source.generation,
      frameIndex: source.index,
      paintFrame: WidgetsBinding.instance.currentFrameTimeStamp,
    ));
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _feed._register(this);
  }

  @override
  void detach() {
    _feed._unregister(this);
    super.detach();
  }

  @override
  void dispose() {
    _feed._unregister(this);
    super.dispose();
  }
}

class _KonataImageDecodeObserver extends StatefulWidget {
  const _KonataImageDecodeObserver({required this.provider, required this.onImageResolved, required this.child});

  final ImageProvider provider;
  final FutureOr<void> Function(ui.Image image, ImageProvider provider) onImageResolved;
  final Widget child;

  @override
  State<_KonataImageDecodeObserver> createState() => _KonataImageDecodeObserverState();
}

class _KonataImageDecodeObserverState extends State<_KonataImageDecodeObserver> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageProvider? _listeningProvider;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncStream();
  }

  @override
  void didUpdateWidget(covariant _KonataImageDecodeObserver oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider != widget.provider) {
      _syncStream();
    }
  }

  void _syncStream() {
    if (_listeningProvider == widget.provider) return;
    _detachStream();
    _listeningProvider = widget.provider;
    final stream = widget.provider.resolve(createLocalImageConfiguration(context));
    final listener = ImageStreamListener(_handleFrame, onError: (_, _) => _detachStream());
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _handleFrame(ImageInfo info, bool synchronousCall) {
    if (!mounted || _listeningProvider != widget.provider) {
      info.dispose();
      return;
    }
    // 只观察首帧，展示图片拥有独立的解码引用，不需要常驻额外监听。
    final callback = widget.onImageResolved;
    final provider = widget.provider;
    _detachStream(resetProvider: false);
    unawaited(_notifyFrame(info, callback, provider));
  }

  Future<void> _notifyFrame(
    ImageInfo info,
    FutureOr<void> Function(ui.Image image, ImageProvider provider) callback,
    ImageProvider provider,
  ) async {
    try {
      await callback(info.image, provider);
    } catch (error, stack) {
      FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack, library: '受管图片首帧观察器'));
    } finally {
      // ImageStream 为每个监听器克隆 ImageInfo，必须独立释放。
      info.dispose();
    }
  }

  void _detachStream({bool resetProvider = true}) {
    if (_stream != null && _listener != null) {
      _stream!.removeListener(_listener!);
    }
    _stream = null;
    _listener = null;
    if (resetProvider) _listeningProvider = null;
  }

  @override
  void dispose() {
    _detachStream();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 默认暗色画布背景兜底构建器（供全屏背景原画失败回退使用）。
Widget konataBackdropErrorPlaceholder(BuildContext context, Object error, StackTrace? stackTrace) =>
    const ColoredBox(color: KonataTheme.cinemaObsidian);
