part of 'konata_managed_image.dart';

/// 封面智能框选对齐锚点有界内存缓存与单飞去重协调器。
final class KonataSmartCoverAlignmentCache {
  static const int _maxCacheEntries = 96;
  final Map<Object, Alignment> _entries = <Object, Alignment>{};
  final Map<Object, Future<Alignment>> _inFlight = <Object, Future<Alignment>>{};

  /// 同步读取缓存中的取景对齐锚点。
  Alignment? peek(Object key) => _entries[key];

  /// 写入对齐锚点并在超限时淘汰最早条目。
  void put(Object key, Alignment alignment) {
    _entries.remove(key);
    _entries[key] = alignment;
    while (_entries.length > _maxCacheEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  /// 对同键并发计算执行单飞去重。
  Future<Alignment> deduplicate(Object key, Future<Alignment> Function() compute) {
    final cached = _entries[key];
    if (cached != null) return Future<Alignment>.value(cached);
    final running = _inFlight[key];
    if (running != null) return running;
    final future = compute().whenComplete(() {
      _inFlight.remove(key);
    });
    _inFlight[key] = future;
    return future;
  }

  /// 清空缓存。
  void clear() => _entries.clear();
}

/// 竖版海报裁入 `1:1` 或 `16:9` 容器时的智能防切头对齐计算器。
abstract final class KonataSmartCoverFraming {
  /// 竖版海报默认上偏黄金保护锚点（防止居中裁剪切掉角色头部）。
  static const Alignment defaultPosterAlignment = Alignment(0.0, -0.72);

  /// 以结构化身份区分作品、图片版本、取景策略及目标画幅。
  static Object managedCacheKey({
    required String url,
    String? owner,
    Object? variantKey,
    bool isPosterFallback = false,
    double targetAspectRatio = 1.0,
  }) => (
    url: url.trim(),
    owner: owner,
    variantKey: variantKey,
    isPosterFallback: isPosterFallback,
    aspectBucket: (targetAspectRatio.clamp(0.25, 4.0) * 100).round(),
  );

  /// 对低分辨率图像字节执行边缘梯度与暖肤色显著度滑窗寻优。
  static Future<Alignment> computeAndCache(
    Object key,
    Uint8List bytes, {
    required bool isPosterFallback,
    double targetAspectRatio = 1.0,
    KonataSmartCoverAlignmentCache? cache,
  }) async {
    final existing = cache?.peek(key);
    if (existing != null) return existing;
    final fallback = isPosterFallback ? defaultPosterAlignment : Alignment.center;
    if (bytes.length < 32) return fallback;

    ui.Codec? codec;
    ui.FrameInfo? frame;
    try {
      codec = await ui.instantiateImageCodec(bytes, targetWidth: 96);
      frame = await codec.getNextFrame();
      final img = frame.image;
      final byteData = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (byteData == null) return fallback;
      final rgba = Uint8List.view(byteData.buffer, byteData.offsetInBytes, byteData.lengthInBytes);
      final solved = solveRgbaAlignment(rgba, img.width, img.height, targetAspectRatio: targetAspectRatio);
      cache?.put(key, solved);
      return solved;
    } catch (_) {
      return fallback;
    } finally {
      frame?.image.dispose();
      codec?.dispose();
    }
  }

  /// 纯内存计算对应目标宽高比的最佳取景对齐锚点。
  static Alignment solveRgbaAlignment(Uint8List rgba, int w, int h, {double targetAspectRatio = 1.0}) {
    if (w <= 4 || h <= 4 || rgba.length < w * h * 4) {
      return Alignment.center;
    }
    final safeTarget = targetAspectRatio.clamp(0.25, 4.0);
    final aspect = w / h;
    if ((aspect - safeTarget).abs() / safeTarget <= 0.09) {
      return Alignment.center;
    }
    if (aspect < safeTarget) {
      final winH = (w / safeTarget).round().clamp(1, h);
      return _solveVerticalWindow(rgba, w, h, winH: winH);
    }
    final winW = (h * safeTarget).round().clamp(1, w);
    return _solveHorizontalWindow(rgba, w, h, winW: winW);
  }

  static Alignment _solveVerticalWindow(Uint8List rgba, int w, int h, {required int winH}) {
    final maxStart = h - winH;
    if (maxStart <= 0) return Alignment.center;

    final rowScores = Float64List(h);
    for (var y = 0; y < h; y++) {
      var grad = 0.0;
      var skin = 0.0;
      final rowOff = y * w * 4;
      for (var x = 1; x < w - 1; x++) {
        final idx = rowOff + x * 4;
        final prev = idx - 4;
        final r = rgba[idx].toDouble();
        final g = rgba[idx + 1].toDouble();
        final b = rgba[idx + 2].toDouble();
        final lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        final pLum = 0.2126 * rgba[prev] + 0.7152 * rgba[prev + 1] + 0.0722 * rgba[prev + 2];
        grad += (lum - pLum).abs() / 255.0;
        if (r > g && g > b && (r - b) > 18 && r > 90) {
          skin += 0.35;
        }
      }
      final yNorm = y / math.max(1, h - 1);
      final upperBias = 1.0 + math.max(0.0, 0.42 - yNorm) * 0.9;
      rowScores[y] = (grad + skin) * upperBias;
    }

    var bestStart = 0;
    var bestScore = -1.0;
    for (var start = 0; start <= maxStart; start++) {
      var sum = 0.0;
      for (var dy = 0; dy < winH; dy++) {
        sum += rowScores[start + dy];
      }
      if (sum > bestScore) {
        bestScore = sum;
        bestStart = start;
      }
    }
    final yAlign = -1.0 + 2.0 * (bestStart / maxStart);
    return Alignment(0.0, yAlign.clamp(-1.0, 1.0));
  }

  static Alignment _solveHorizontalWindow(Uint8List rgba, int w, int h, {required int winW}) {
    final maxStart = w - winW;
    if (maxStart <= 0) return Alignment.center;

    final colScores = Float64List(w);
    for (var x = 0; x < w; x++) {
      var score = 0.0;
      for (var y = 1; y < h - 1; y++) {
        final idx = (y * w + x) * 4;
        final up = ((y - 1) * w + x) * 4;
        final lum = 0.2126 * rgba[idx] + 0.7152 * rgba[idx + 1] + 0.0722 * rgba[idx + 2];
        final uLum = 0.2126 * rgba[up] + 0.7152 * rgba[up + 1] + 0.0722 * rgba[up + 2];
        score += (lum - uLum).abs() / 255.0;
      }
      colScores[x] = score;
    }

    var bestStart = 0;
    var bestScore = -1.0;
    for (var start = 0; start <= maxStart; start++) {
      var sum = 0.0;
      for (var dx = 0; dx < winW; dx++) {
        sum += colScores[start + dx];
      }
      if (sum > bestScore) {
        bestScore = sum;
        bestStart = start;
      }
    }
    final xAlign = -1.0 + 2.0 * (bestStart / maxStart);
    return Alignment(xAlign.clamp(-1.0, 1.0), 0.0);
  }
}

/// 通用智能框选对齐构建器（根据目标画幅异步计算最优裁剪对齐锚点）。
class KonataCoverAlignmentBuilder extends StatefulWidget {
  /// 创建智能框选对齐构建器。
  const KonataCoverAlignmentBuilder({
    super.key,
    required this.url,
    required this.loader,
    required this.builder,
    this.owner,
    this.variantKey,
    this.isPosterFallback = false,
    this.targetAspectRatio = 1.0,
    this.cache,
  });

  /// 图片地址。
  final String url;

  /// 受管字节加载器。
  final KonataManagedImageLoader loader;

  /// 所属作品主键（用于缓存分桶）。
  final String? owner;

  /// 透传给加载器的分桶标识。
  final Object? variantKey;

  /// 是否来自竖版作品海报回落。
  final bool isPosterFallback;

  /// 目标容器宽高比。
  final double targetAspectRatio;

  /// 可选外部共享对齐缓存。
  final KonataSmartCoverAlignmentCache? cache;

  /// 携带解析出的最佳对齐锚点构建内容。
  final Widget Function(BuildContext context, Alignment alignment) builder;

  @override
  State<KonataCoverAlignmentBuilder> createState() => _KonataCoverAlignmentBuilderState();
}

class _KonataCoverAlignmentBuilderState extends State<KonataCoverAlignmentBuilder> {
  static final KonataSmartCoverAlignmentCache _fallbackCache = KonataSmartCoverAlignmentCache();

  late Object _activeKey;
  late Alignment _alignment;
  int _epoch = 0;

  KonataSmartCoverAlignmentCache get _effectiveCache => widget.cache ?? _fallbackCache;

  @override
  void initState() {
    super.initState();
    _syncTarget();
  }

  @override
  void didUpdateWidget(covariant KonataCoverAlignmentBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_targetKey != _activeKey || oldWidget.cache != widget.cache) {
      _syncTarget();
    }
  }

  Object get _targetKey => KonataSmartCoverFraming.managedCacheKey(
    url: widget.url,
    owner: widget.owner,
    variantKey: widget.variantKey,
    isPosterFallback: widget.isPosterFallback,
    targetAspectRatio: widget.targetAspectRatio,
  );

  void _syncTarget() {
    final key = _targetKey;
    final epoch = ++_epoch;
    _activeKey = key;
    final cached = _effectiveCache.peek(key);
    _alignment =
        cached ?? (widget.isPosterFallback ? KonataSmartCoverFraming.defaultPosterAlignment : Alignment.center);
    if (cached == null && widget.url.trim().isNotEmpty) {
      unawaited(_resolveAsync(key, epoch));
    }
  }

  Future<void> _resolveAsync(Object key, int epoch) async {
    // 请求启动时捕获全部参数及缓存所有者，异步完成后不得读取新组件的配置。
    final cache = _effectiveCache;
    final loader = widget.loader;
    final url = widget.url.trim();
    final variant = widget.variantKey;
    final posterFallback = widget.isPosterFallback;
    final aspect = widget.targetAspectRatio;
    final fallback = posterFallback ? KonataSmartCoverFraming.defaultPosterAlignment : Alignment.center;
    Future<Alignment> compute() async {
      final Uint8List? bytes;
      try {
        bytes = await loader(url, targetWidth: 320, variantKey: variant);
      } catch (_) {
        return fallback;
      }
      if (bytes == null || bytes.isEmpty) return fallback;
      return KonataSmartCoverFraming.computeAndCache(
        key,
        bytes,
        isPosterFallback: posterFallback,
        targetAspectRatio: aspect,
        cache: cache,
      );
    }

    final computed = await cache.deduplicate(key, compute);
    if (!mounted || epoch != _epoch || key != _activeKey) return;
    if ((computed.x - _alignment.x).abs() > 0.01 || (computed.y - _alignment.y).abs() > 0.01) {
      setState(() => _alignment = computed);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _alignment);
}
