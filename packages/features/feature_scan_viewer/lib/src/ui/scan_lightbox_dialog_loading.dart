part of 'scan_lightbox_dialog.dart';

extension _ScanLightboxDialogStateLoading on _ScanLightboxDialogState {
  Future<void> _cancelActiveLoad() async {
    final handle = _activeLoadHandle;
    _activeLoadHandle = null;
    if (handle != null) {
      try {
        await handle.cancel();
      } catch (error, stackTrace) {
        _logError('取消扫图加载任务失败', error: error, stackTrace: stackTrace);
      }
    }
  }

  Future<void> _cancelPrefetch() async {
    final handle = _prefetchHandle;
    _prefetchHandle = null;
    _prefetchVariantId = null;
    if (handle != null) {
      try {
        await handle.cancel();
      } catch (error, stackTrace) {
        _logError('取消扫图预读任务失败', error: error, stackTrace: stackTrace);
      }
    }
  }

  void _evictPlaceholderSync() {
    final prev = _placeholderProvider;
    _placeholderProvider = null;
    if (prev != null) {
      unawaited(prev.evict().catchError((_) => false));
    }
  }

  void _abortAllAndEvictAllSync() {
    final active = _activeLoadHandle;
    _activeLoadHandle = null;
    if (active != null) {
      unawaited(active.cancel().catchError((_) {}));
    }
    final prefetch = _prefetchHandle;
    _prefetchHandle = null;
    _prefetchVariantId = null;
    if (prefetch != null) {
      unawaited(prefetch.cancel().catchError((_) {}));
    }
    _evictPlaceholderSync();
    _activeImageProvider = null;
    _activeByteLength = null;

    if (_ownsMemoryWindow) {
      _memoryWindow.clear();
    } else {
      for (final key in _providersByVariantId.keys.toList(growable: false)) {
        _memoryWindow.remove(key);
      }
    }
    for (final provider in _providersByVariantId.values) {
      unawaited(provider.evict().catchError((_) => false));
    }
    _providersByVariantId.clear();
    for (final provider in _filmstripCache.values) {
      unawaited(provider.evict().catchError((_) => false));
    }
    _filmstripCache.clear();
    _filmstripCacheReads.clear();
    _filmstripCacheMisses.clear();
    _filmstripPreviewFailures.clear();
    _pendingFilmstripPreviews.clear();
  }

  MemoryImage _resolveOrCreateProvider(ScanMemoryWindowEntry entry) {
    final existing = _providersByVariantId[entry.variantId];
    if (existing != null) return existing;
    final created = MemoryImage(entry.bytes);
    _providersByVariantId[entry.variantId] = created;
    return created;
  }

  void _putIntoMemoryWindow({
    required MediaVariant variant,
    required int pageIndex,
    required Uint8List bytes,
    required ({int width, int height})? dims,
    required String pinnedVariantId,
  }) {
    final provider = MemoryImage(bytes);
    final stored = _memoryWindow.put(
      ScanMemoryWindowEntry(
        variantId: variant.id,
        pageIndex: pageIndex,
        bytes: bytes,
        pixelWidth: dims?.width,
        pixelHeight: dims?.height,
        onEvict: () {
          if (identical(_providersByVariantId[variant.id], provider)) {
            _providersByVariantId.remove(variant.id);
          }
          unawaited(provider.evict().catchError((_) => false));
        },
      ),
      currentIndex: _index,
      pinnedVariantId: pinnedVariantId,
    );
    if (stored) {
      _providersByVariantId[variant.id] = provider;
      _filmstripPreviewFailures.remove(variant.id);
      _queueFilmstripPreview(variant.id);
    }
  }

  // 解码可能在翻页后才失败。只移除出错帧，避免在构建期间改状态或误清新图。
  void _reportImageDecodeFailure(MemoryImage image, MediaVariant variant, int epoch, Object error, StackTrace? trace) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || epoch != _loadEpoch) return;
      if (identical(image, _placeholderProvider)) {
        _scanScheduler.rejectThumbnail(
          variant: variant,
          source: widget.sourcesById[variant.sourceId],
          bytes: image.bytes,
        );
        _updateIfMounted(_evictPlaceholderSync);
        return;
      }
      if (!identical(image, _activeImageProvider)) return;
      final id = variant.id;
      if (identical(_memoryWindow.peek(id)?.bytes, image.bytes)) {
        _memoryWindow.remove(id);
      }
      if (identical(_providersByVariantId[id], image)) {
        _providersByVariantId.remove(id);
      }
      unawaited(image.evict().catchError((_) => false));
      _logError('高清画集解码失败', error: error, stackTrace: trace);
      _showLoadFailure('图像解码失败或格式不受支持');
    });
  }

  void _showLoadFailure(String message) {
    // 无图时无法点按画布恢复工具栏。保留可用的缩略图，并恢复翻页、关闭与重试入口。
    _updateIfMounted(() {
      _chromeVisible = true;
      _loadingFull = false;
      _activeImageProvider = null;
      _activePixelWidth = null;
      _activePixelHeight = null;
      _activeByteLength = null;
      _errorText = message;
    });
  }

  Future<void> _loadCurrentScan() async {
    if (_scopedScans.isEmpty) return;

    final epoch = ++_loadEpoch;
    final safeIdx = _index.clamp(0, _scopedScans.length - 1);
    final current = _scopedScans[safeIdx];
    final source = widget.sourcesById[current.sourceId];

    // 先同步交接句柄，再等待旧页退出。旧任务结束后不能误取消新页刚启动的预读。
    final retiring = _cancelActiveLoad();
    final promoted = _prefetchVariantId == current.id && source != null && !_memoryWindow.contains(current.id)
        ? _prefetchHandle
        : null;
    if (promoted != null) {
      _prefetchHandle = null;
      _prefetchVariantId = null;
      _activeLoadHandle = promoted;
    } else {
      await _cancelPrefetch();
    }
    await retiring;
    if (!mounted || epoch != _loadEpoch) return;

    // 1. 优先 0ms 命中内存滑窗缓存。
    final windowHit = _memoryWindow.get(current.id);
    if (windowHit != null) {
      _evictPlaceholderSync();
      if (!mounted || epoch != _loadEpoch) return;
      final provider = _resolveOrCreateProvider(windowHit);
      _updateIfMounted(() {
        _activeImageProvider = provider;
        _activePixelWidth = windowHit.pixelWidth;
        _activePixelHeight = windowHit.pixelHeight;
        _activeByteLength = windowHit.byteLength;
        _loadingFull = false;
        _errorText = null;
      });
      _scheduleIdlePrefetchAdjacent(safeIdx, epoch);
      return;
    }

    if (source == null) {
      _evictPlaceholderSync();
      if (!mounted || epoch != _loadEpoch) return;
      _showLoadFailure('找不到当前画集所属媒体源配置');
      return;
    }

    // 2. 两阶段渐进占位：先 0ms 读取本地 `.webp` 微缩图铺满画布（绝不发网络请求）。
    Uint8List? thumbPlaceholder;
    try {
      thumbPlaceholder = await _scanScheduler.readCachedThumbnailOnly(
        workId: widget.workId.value,
        workTitle: widget.workTitle,
        variant: current,
        source: source,
      );
    } catch (error, stackTrace) {
      _logError('读取灯箱本地微缩图占位失败', error: error, stackTrace: stackTrace);
    }
    if (!mounted || epoch != _loadEpoch) return;

    _evictPlaceholderSync();

    MemoryImage? nextPlaceholder;
    if (thumbPlaceholder != null && thumbPlaceholder.isNotEmpty) {
      nextPlaceholder = MemoryImage(thumbPlaceholder);
      _rememberFilmstripThumbnail(current.id, thumbPlaceholder);
    } else {
      _filmstripCacheMisses.add(current.id);
    }

    _updateIfMounted(() {
      _placeholderProvider = nextPlaceholder;
      _activeImageProvider = null;
      _activePixelWidth = null;
      _activePixelHeight = null;
      _activeByteLength = null;
      _loadingFull = true;
      _errorText = null;
    });

    // 3. 单次流式拉取完整原图并无缝锐化替换（严格保留当前缩放与平移变换矩阵，零落盘）。
    try {
      final handle = promoted ?? _loader.startLoad(variant: current, source: source);
      _activeLoadHandle = handle;
      final bytes = await handle.future.whenComplete(() {
        if (identical(_activeLoadHandle, handle)) {
          _activeLoadHandle = null;
        }
      });

      if (!mounted || epoch != _loadEpoch) return;

      if (bytes == null || bytes.isEmpty) {
        _showLoadFailure('无法读取当前画集图像内容');
        return;
      }

      final dims = ImageHeaderParser.parseDimensions(bytes);
      if (dims != null) {
        _scanScheduler.recordAspectRatio(
          current.id,
          dims.width / dims.height,
          image: scanImageIdentity(current, source),
        );
      }

      _putIntoMemoryWindow(variant: current, pageIndex: safeIdx, bytes: bytes, dims: dims, pinnedVariantId: current.id);
      final provider = _providersByVariantId[current.id] ?? MemoryImage(bytes);

      if (!mounted || epoch != _loadEpoch) return;
      _updateIfMounted(() {
        _activeImageProvider = provider;
        _activePixelWidth = dims?.width;
        _activePixelHeight = dims?.height;
        _activeByteLength = bytes.length;
        _loadingFull = false;
        _errorText = null;
      });

      // 4. 当前张原图就绪且远端通道空闲后，顺序静默预读邻近页。
      _scheduleIdlePrefetchAdjacent(safeIdx, epoch);
    } catch (err, stackTrace) {
      _logError('加载高清画集失败', error: err, stackTrace: stackTrace);
      if (!mounted || epoch != _loadEpoch) return;
      final cleanMsg = err is StateError ? err.message : '加载高清画集失败: $err';
      _showLoadFailure(cleanMsg);
    }
  }

  void _scheduleIdlePrefetchAdjacent(int currentIndex, int epoch) {
    final candidateIndices = <int>[
      if (currentIndex + 1 < _scopedScans.length) currentIndex + 1,
      if (currentIndex - 1 >= 0) currentIndex - 1,
    ];
    if (candidateIndices.isEmpty) return;

    unawaited(() async {
      for (final targetIdx in candidateIndices) {
        if (!mounted || epoch != _loadEpoch) return;
        final targetVariant = _scopedScans[targetIdx];
        final pinned = _scopedScans[currentIndex].id;
        if (!_memoryWindow.canStore(targetVariant.id, targetVariant.fileSize, pinnedVariantId: pinned)) {
          continue;
        }
        if (_memoryWindow.contains(targetVariant.id) || _prefetchVariantId == targetVariant.id) {
          continue;
        }
        final source = widget.sourcesById[targetVariant.sourceId];
        if (source == null) continue;

        final handle = _loader.startLoad(variant: targetVariant, source: source);
        _prefetchHandle = handle;
        _prefetchVariantId = targetVariant.id;

        try {
          final bytes = await handle.future;
          if (identical(_prefetchHandle, handle)) {
            _prefetchHandle = null;
            _prefetchVariantId = null;
          }
          if (!mounted || epoch != _loadEpoch || bytes == null || bytes.isEmpty) {
            return;
          }
          final dims = ImageHeaderParser.parseDimensions(bytes);
          if (dims != null) {
            _scanScheduler.recordAspectRatio(
              targetVariant.id,
              dims.width / dims.height,
              image: scanImageIdentity(targetVariant, source),
            );
          }
          _putIntoMemoryWindow(
            variant: targetVariant,
            pageIndex: targetIdx,
            bytes: bytes,
            dims: dims,
            pinnedVariantId: pinned,
          );
        } catch (_) {
          if (identical(_prefetchHandle, handle)) {
            _prefetchHandle = null;
            _prefetchVariantId = null;
          }
        }
      }
    }());
  }
}
