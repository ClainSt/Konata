part of 'libmpv_ffi.dart';

mixin _MpvSoftwareRenderer implements LibMpvSoftwareFrameSource {
  DynamicLibrary get _library;
  Pointer<Void> get _handle;
  bool get _initialized;
  bool get _disposed;

  final StreamController<void> _renderUpdatesController = StreamController<void>.broadcast();
  Pointer<Void> _renderCtx = nullptr;
  NativeCallable<_MpvWakeupNative>? _renderWakeupCallable;
  Pointer<Uint8>? _swPixelRawBuffer;
  int _swPixelBufferCapacity = 0;
  _MpvRenderContextUpdateDart? _mpvRenderUpdate;
  _MpvRenderContextRenderDart? _mpvRenderRender;
  _MpvRenderContextFreeDart? _mpvRenderFree;
  _MpvRenderContextSetUpdateCallbackDart? _mpvRenderSetUpdateCb;

  static const int _renderParamInvalid = 0;
  static const int _renderParamApiType = 1;
  static const int _renderParamBlockForTargetTime = 12;
  static const int _renderParamSwSize = 17;
  static const int _renderParamSwFormat = 18;
  static const int _renderParamSwStride = 19;
  static const int _renderParamSwPointer = 20;
  static const int _renderUpdateFrame = 1;

  @override
  Stream<void> get softwareRenderUpdates => _renderUpdatesController.stream;

  @override
  bool initSoftwareRenderer({int width = 192, int height = 108}) {
    if (_disposed || !_initialized || _handle == nullptr) return false;
    if (_renderCtx != nullptr) return true;
    final safeW = LibMpvSoftwareFrameSource.alignDimension(width);
    final safeH = LibMpvSoftwareFrameSource.alignDimension(height);

    try {
      final renderCreate = _library.lookupFunction<_MpvRenderContextCreateNative, _MpvRenderContextCreateDart>(
        'mpv_render_context_create',
      );
      _mpvRenderSetUpdateCb ??= _library
          .lookupFunction<_MpvRenderContextSetUpdateCallbackNative, _MpvRenderContextSetUpdateCallbackDart>(
            'mpv_render_context_set_update_callback',
          );
      _mpvRenderUpdate ??= _library.lookupFunction<_MpvRenderContextUpdateNative, _MpvRenderContextUpdateDart>(
        'mpv_render_context_update',
      );
      _mpvRenderRender ??= _library.lookupFunction<_MpvRenderContextRenderNative, _MpvRenderContextRenderDart>(
        'mpv_render_context_render',
      );
      _mpvRenderFree ??= _library.lookupFunction<_MpvRenderContextFreeNative, _MpvRenderContextFreeDart>(
        'mpv_render_context_free',
      );

      final ctxOut = using((arena) {
        final outPtr = arena<Pointer<Void>>();
        final apiStr = 'sw'.toNativeUtf8(allocator: arena);
        final params = arena<_MpvRenderParamNative>(2);
        params[0].type = _renderParamApiType;
        params[0].data = apiStr.cast<Void>();
        params[1].type = _renderParamInvalid;
        params[1].data = nullptr;
        final rc = renderCreate(outPtr, _handle, params);
        return rc >= 0 ? outPtr.value : nullptr;
      });
      if (ctxOut == nullptr) return false;

      _renderCtx = ctxOut;
      _ensureSwPixelBuffer(safeW, safeH);
      _renderWakeupCallable?.close();
      _renderWakeupCallable = NativeCallable<_MpvWakeupNative>.listener(_onRenderFrameUpdate);
      _mpvRenderSetUpdateCb!(_renderCtx, _renderWakeupCallable!.nativeFunction, nullptr);
      return true;
    } catch (_) {
      releaseSoftwareRenderer();
      return false;
    }
  }

  void _onRenderFrameUpdate(Pointer<Void> _) {
    if (_disposed || _renderCtx == nullptr || _renderUpdatesController.isClosed) {
      return;
    }
    _renderUpdatesController.add(null);
  }

  Pointer<Uint8> _ensureSwPixelBuffer(int width, int height) {
    final safeW = LibMpvSoftwareFrameSource.alignDimension(width);
    final safeH = LibMpvSoftwareFrameSource.alignDimension(height);
    final needed = safeW * safeH * 4 + 64;
    final current = _swPixelRawBuffer;
    if (current != null && current != nullptr && _swPixelBufferCapacity >= needed) {
      final alignedAddr = (current.address + 63) & ~63;
      return Pointer<Uint8>.fromAddress(alignedAddr);
    }
    if (current != null && current != nullptr) {
      calloc.free(current);
      _swPixelRawBuffer = null;
    }
    final allocated = calloc<Uint8>(needed);
    _swPixelRawBuffer = allocated;
    _swPixelBufferCapacity = needed;
    final alignedAddr = (allocated.address + 63) & ~63;
    return Pointer<Uint8>.fromAddress(alignedAddr);
  }

  @override
  bool pollSoftwareFrameReady() {
    if (_disposed || _renderCtx == nullptr || _mpvRenderUpdate == null) {
      return false;
    }
    final flags = _mpvRenderUpdate!(_renderCtx);
    return (flags & _renderUpdateFrame) != 0;
  }

  @override
  Uint8List? renderSoftwareFrameBmp({int width = 192, int height = 108}) {
    if (_disposed || _renderCtx == nullptr || _mpvRenderRender == null) {
      return null;
    }
    if (width <= 0 || height <= 0) return null;
    final safeW = LibMpvSoftwareFrameSource.alignDimension(width);
    final safeH = LibMpvSoftwareFrameSource.alignDimension(height);

    final alignedBuf = _ensureSwPixelBuffer(safeW, safeH);
    final strideBytes = safeW * 4;
    final rc = using((arena) {
      final sizeArr = arena<Int32>(2);
      sizeArr[0] = safeW;
      sizeArr[1] = safeH;
      final fmtStr = 'rgb0'.toNativeUtf8(allocator: arena);
      final stridePtr = arena<Size>();
      stridePtr.value = strideBytes;
      final blockPtr = arena<Int32>();
      blockPtr.value = 0;

      final params = arena<_MpvRenderParamNative>(6);
      params[0].type = _renderParamSwSize;
      params[0].data = sizeArr.cast<Void>();
      params[1].type = _renderParamSwFormat;
      params[1].data = fmtStr.cast<Void>();
      params[2].type = _renderParamSwStride;
      params[2].data = stridePtr.cast<Void>();
      params[3].type = _renderParamSwPointer;
      params[3].data = alignedBuf.cast<Void>();
      params[4].type = _renderParamBlockForTargetTime;
      params[4].data = blockPtr.cast<Void>();
      params[5].type = _renderParamInvalid;
      params[5].data = nullptr;
      return _mpvRenderRender!(_renderCtx, params);
    });
    if (rc < 0) return null;

    // 直接基于原生对齐像素视图编码目标 24-bit BMP，省去冗余整帧中间拷贝。
    return encodeRgb0ToBmp(alignedBuf.asTypedList(safeW * safeH * 4), safeW, safeH);
  }

  @override
  void releaseSoftwareRenderer() {
    final ctx = _renderCtx;
    _renderCtx = nullptr;
    if (ctx != nullptr) {
      try {
        _mpvRenderSetUpdateCb?.call(ctx, nullptr, nullptr);
      } catch (error) {
        developer.log('可恢复异常已记录', name: 'konata.libmpv_ffi', error: error);
      }
      try {
        _mpvRenderFree?.call(ctx);
      } catch (error) {
        developer.log('可恢复异常已记录', name: 'konata.libmpv_ffi', error: error);
      }
    }
    _renderWakeupCallable?.close();
    _renderWakeupCallable = null;
    final rawBuf = _swPixelRawBuffer;
    _swPixelRawBuffer = null;
    _swPixelBufferCapacity = 0;
    if (rawBuf != null && rawBuf != nullptr) {
      calloc.free(rawBuf);
    }
  }
}
