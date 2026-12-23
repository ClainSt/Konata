part of 'scan_lightbox_dialog.dart';

extension _ScanLightboxDialogStateFilmstrip on _ScanLightboxDialogState {
  // 胶片只使用本地缓存或已经在内存中的原图。坏缩略图不会另开远程请求。
  void _rejectFilmstripImage(MediaVariant variant, MemoryImage image) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final id = variant.id;
      if (!mounted || !identical(_filmstripCache[id], image)) return;
      _scanScheduler.rejectThumbnail(
        variant: variant,
        source: widget.sourcesById[variant.sourceId],
        bytes: image.bytes,
      );
      unawaited(image.evict().catchError((_) => false));
      _updateIfMounted(() {
        _filmstripCache.remove(id);
        if (!_filmstripCacheMisses.add(id)) {
          _filmstripPreviewFailures.add(id);
        }
      });
      _queueFilmstripPreview(id);
    });
  }

  void _rememberFilmstripThumbnail(String id, Uint8List bytes) {
    if (_filmstripCache.containsKey(id) || bytes.isEmpty) return;
    _filmstripCache[id] = MemoryImage(bytes);
    while (_filmstripCache.length > _ScanLightboxDialogState._maxFilmstripEntries) {
      final victim = _filmstripCache.keys.first;
      final removed = _filmstripCache.remove(victim)!;
      unawaited(removed.evict().catchError((_) => false));
    }
  }

  void _ensureFilmstripThumbnail(MediaVariant variant) {
    final id = variant.id;
    if (_filmstripCache.containsKey(id)) return;
    if (_filmstripCacheMisses.contains(id)) {
      _queueFilmstripPreview(id);
      return;
    }
    if (!_filmstripCacheReads.add(id)) return;
    unawaited(() async {
      try {
        final cached = await _scanScheduler.readCachedThumbnailOnly(
          source: widget.sourcesById[variant.sourceId],
          workId: widget.workId.value,
          workTitle: widget.workTitle,
          variant: variant,
        );
        if (!mounted) return;
        if (cached != null && cached.isNotEmpty) {
          _updateIfMounted(() => _rememberFilmstripThumbnail(id, cached));
        } else {
          _filmstripCacheMisses.add(id);
          _queueFilmstripPreview(id);
        }
      } finally {
        _filmstripCacheReads.remove(id);
      }
    }());
  }

  void _queueFilmstripPreview(String id) {
    if (!_filmstripCacheMisses.contains(id) ||
        _filmstripCache.containsKey(id) ||
        _filmstripPreviewFailures.contains(id) ||
        _activeFilmstripPreview == id ||
        !_memoryWindow.contains(id)) {
      return;
    }
    _pendingFilmstripPreviews.removeWhere((candidate) => !_memoryWindow.contains(candidate));
    _pendingFilmstripPreviews.add(id);
    if (_drainingFilmstripPreviews) return;
    _drainingFilmstripPreviews = true;
    unawaited(_drainFilmstripPreviews());
  }

  Future<void> _drainFilmstripPreviews() async {
    try {
      while (mounted && _pendingFilmstripPreviews.isNotEmpty) {
        final id = _pendingFilmstripPreviews.last;
        _pendingFilmstripPreviews.remove(id);
        final entry = _memoryWindow.peek(id);
        if (entry == null || _filmstripCache.containsKey(id)) continue;
        _activeFilmstripPreview = id;
        final preview = await ScanThumbnailScheduler.createFilmstripPreview(entry.bytes);
        if (!mounted) return;
        if (!identical(_memoryWindow.peek(id), entry)) {
          // 旧解码任务迟到时，允许同编号的新帧重新生成胶片。
          _activeFilmstripPreview = null;
          _queueFilmstripPreview(id);
          continue;
        }
        if (preview != null) {
          _updateIfMounted(() => _rememberFilmstripThumbnail(id, preview));
        } else {
          _filmstripPreviewFailures.add(id);
        }
        _activeFilmstripPreview = null;
      }
    } finally {
      _activeFilmstripPreview = null;
      _drainingFilmstripPreviews = false;
    }
  }
}
