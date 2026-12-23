part of 'embedded_mpv_session.dart';

extension _EmbeddedMpvSessionAndroid on EmbeddedMpvSession {
  Future<void> _awaitAndroidSurface(AndroidVideoSurfacePort ctrl, Duration timeout) async {
    bool active() => !_disposed && !_closingSilenced && !ctrl.isDisposed && identical(ctrl, _androidSurface);
    bool valid(AndroidSurfaceDescriptor? e) => e != null && e.wid > 0 && e.width > 0 && e.height > 0;
    if (!active()) return;
    var desc = await ctrl.queryCurrent();
    if (!active()) return;
    if (!valid(desc)) {
      // 超时直接结束订阅，避免无画面期间每次重绑都留下等待首帧的监听器。
      await for (final next in ctrl.surfaceChanges.where(valid).timeout(timeout, onTimeout: (sink) => sink.close())) {
        desc = next;
        break;
      }
      if (!valid(desc)) desc = ctrl.current;
    }
    if (active() && valid(desc)) await _enqueueAndroidSurfaceUpdate(desc, sourceCtrl: ctrl);
  }

  void _bindAndroidSurfaceController(AndroidVideoSurfacePort ctrl) {
    _androidSurface = ctrl;
    unawaited(_androidSurfaceSub?.cancel());
    _androidSurfaceSub = ctrl.surfaceChanges.listen((AndroidSurfaceDescriptor? next) {
      if (_disposed || _client == null || _client!.isDisposed) return;
      unawaited(_enqueueAndroidSurfaceUpdate(next, sourceCtrl: ctrl, coalesceResize: true));
    });
  }

  Future<void> _enqueueAndroidSurfaceUpdate(
    AndroidSurfaceDescriptor? desc, {
    AndroidVideoSurfacePort? sourceCtrl,
    bool Function()? shouldForceRebind,
    bool coalesceResize = false,
  }) {
    final canCoalesce =
        coalesceResize &&
        shouldForceRebind == null &&
        desc != null &&
        desc.wid > 0 &&
        desc.width > 0 &&
        desc.height > 0;
    final pending = _pendingAndroidResize;
    if (canCoalesce && pending != null && pending.matches(desc, sourceCtrl)) {
      pending.desc = desc;
      return pending.operation;
    }
    final queued = canCoalesce ? _QueuedAndroidResize(desc, sourceCtrl) : null;
    _pendingAndroidResize = queued;
    final op = _androidSurfaceSerial.then((_) async {
      if (identical(_pendingAndroidResize, queued)) {
        _pendingAndroidResize = null;
      }
      if (shouldForceRebind != null && !shouldForceRebind()) return;
      await _applyAndroidSurfaceUpdate(
        queued?.desc ?? desc,
        sourceCtrl: sourceCtrl,
        forceRebind: shouldForceRebind != null,
      );
    });
    if (queued != null) queued.operation = op;
    _androidSurfaceSerial = op.catchError((Object e, StackTrace _) {
      PlaybackLogHelper.record(logStore, 'mpv-surface', 'Android 表面更新任务异常：$e', isError: true);
    });
    return op;
  }

  /// 专项 Profile 包才记录高频调用，正式包不采集时序数据。
  T _profileAndroidSurfaceCall<T>(String name, T Function() action) {
    if (!const bool.fromEnvironment('KONATA_PROFILE_SURFACE')) return action();
    final start = developer.Timeline.now;
    try {
      return action();
    } finally {
      final duration = developer.Timeline.now - start;
      final samples = EmbeddedMpvSession._surfaceProfileSamples;
      if (samples.length < 4096) {
        samples.add({'name': name, 'start_us': start, 'duration_us': duration});
      }
    }
  }

  bool _isCurrentAndroidSurfaceClient(LibMpvClient client, AndroidVideoSurfacePort? sourceCtrl) =>
      !_disposed &&
      !_closingSilenced &&
      identical(client, _client) &&
      (sourceCtrl == null || (!sourceCtrl.isDisposed && identical(sourceCtrl, _androidSurface))) &&
      !client.isDisposed &&
      client.isInitialized;

  Future<void> _applyAndroidSurfaceUpdate(
    AndroidSurfaceDescriptor? desc, {
    AndroidVideoSurfacePort? sourceCtrl,
    bool forceRebind = false,
  }) async {
    final client = _client;
    // 已关闭的会话与已换出的宿主不得借在途尺寸事件重新挂载原生表面。
    if (client == null || !_isCurrentAndroidSurfaceClient(client, sourceCtrl)) {
      return;
    }

    final nextWid = desc?.wid ?? 0;
    final width = desc?.width ?? 0;
    final height = desc?.height ?? 0;
    final hdrPeak = (desc?.hdrPeak ?? 0).round();

    if (nextWid != 0 && (width <= 0 || height <= 0)) {
      return;
    }

    // 同一 Surface 仅像素尺寸变化时原地更新 android-surface-size，避免重开 VO 打断硬解
    if (!forceRebind && nextWid != 0 && nextWid == _boundAndroidWid && hdrPeak == _boundAndroidHdrPeak) {
      if (width != _boundAndroidWidth || height != _boundAndroidHeight) {
        final size = '${width}x$height';
        final rc = client is LibMpvAsyncProperties
            ? await _profileAndroidSurfaceCall(
                'Konata.Surface.resize',
                () => (client as LibMpvAsyncProperties).setPropertyStringAsync('android-surface-size', size),
              )
            : _profileAndroidSurfaceCall(
                'Konata.Surface.resize',
                () => client.setPropertyString('android-surface-size', size),
              );
        if (!_isCurrentAndroidSurfaceClient(client, sourceCtrl)) return;
        if (rc >= 0) {
          _boundAndroidWidth = width;
          _boundAndroidHeight = height;
        } else {
          PlaybackLogHelper.record(
            logStore,
            'mpv-surface',
            'Android 表面尺寸更新失败：${client.errorString(rc)}',
            isError: true,
          );
        }
      }
      if (_videoTrackEnabled) {
        final vo = client is LibMpvAsyncProperties
            ? await _profileAndroidSurfaceCall(
                'Konata.Surface.queryVo',
                () => (client as LibMpvAsyncProperties).getPropertyStringAsync('vo'),
              )
            : _profileAndroidSurfaceCall('Konata.Surface.queryVo', () => client.getPropertyString('vo'));
        if (!_isCurrentAndroidSurfaceClient(client, sourceCtrl) || !_videoTrackEnabled) {
          return;
        }
        if (_activeAndroidVo.isEmpty || vo != _activeAndroidVo) _applyAndroidVo(client);
      }
      return;
    }

    // 更换或卸载 Surface 前必须先置空 vo=null 与 wid=0 安全释放旧 EGLSurface
    final previousWid = _boundAndroidWid;
    if (!_clearAndroidOutput(client)) return;

    if (previousWid != 0 && previousWid != nextWid) {
      await (sourceCtrl ?? _androidSurface)?.releaseReference(previousWid);
      if (!_isCurrentAndroidSurfaceClient(client, sourceCtrl)) return;
    }

    if (nextWid <= 0) {
      return;
    }

    client.setPropertyString('android-hdr-peak', '$hdrPeak');
    final size = client.setPropertyString('android-surface-size', '${width}x$height');
    final wid = client.setPropertyString('wid', '$nextWid');
    if (wid < 0) {
      PlaybackLogHelper.record(logStore, 'mpv-surface', '绑定窗口失败：${client.errorString(wid)}', isError: true);
      return;
    }
    _boundAndroidWid = nextWid;
    if (size >= 0) {
      _boundAndroidWidth = width;
      _boundAndroidHeight = height;
    }
    _boundAndroidHdrPeak = hdrPeak;

    if (_videoTrackEnabled) {
      _applyAndroidVo(client);
      final vid = client.getPropertyString('vid');
      if (vid == 'no') {
        client.setPropertyString('vid', _savedVidBeforeDisable ?? 'auto');
      }
      if (client.getPropertyFlag('pause') ?? false) {
        client.command(['seek', '0', 'relative', 'exact']);
      }
    }
  }

  /// 优先挂载 `vo=gpu-next`（libplacebo 杜比视界/动态 HDR 管线），若底层驱动受限则平滑回落至 `vo=gpu`。
  void _applyAndroidVo(LibMpvClient client) {
    final rc = client.setPropertyString('vo', MpvQualityProfile.androidVideoDriver);
    if (rc >= 0) {
      _activeAndroidVo = MpvQualityProfile.androidVideoDriver;
    } else {
      final fallback = client.setPropertyString('vo', MpvQualityProfile.androidLegacyVideoDriver);
      _activeAndroidVo = fallback >= 0 ? MpvQualityProfile.androidLegacyVideoDriver : '';
      if (fallback < 0) {
        PlaybackLogHelper.record(logStore, 'mpv-surface', '视频输出启动失败：${client.errorString(fallback)}', isError: true);
      }
    }
    _setRenderBackend(_activeAndroidVo);
  }

  void _scheduleFirstFrameWatchdog({Duration delay = const Duration(milliseconds: 2500)}) {
    _firstFrameWatchdogTimer?.cancel();
    final gen = _loadGeneration;
    _firstFrameWatchdogTimer = Timer(delay, () => unawaited(_verifyFirstFrameRenderedOrRecover(gen)));
  }

  Future<void> _verifyFirstFrameRenderedOrRecover(int generation) async {
    final client = _client;
    if (client == null) return;
    final surf = _androidSurface;
    final timer = _firstFrameWatchdogTimer;
    // 查询窗口或排队重绑期间可能已切集、换窗或出帧，旧检查不得重载当前分集。
    bool waiting() =>
        generation == _loadGeneration &&
        identical(timer, _firstFrameWatchdogTimer) &&
        identical(surf, _androidSurface) &&
        _isCurrentAndroidSurfaceClient(client, surf) &&
        _videoTrackEnabled &&
        !_hasRestartedFirstFrame;
    if (!waiting()) return;
    // 像素表面句柄有效但解码器持续未产出首帧像素格式，说明硬件解码器卡死，直接切软解。
    if (_boundAndroidWid > 0 && !_hasDecodedVideoFrame() && !_hwdecFallbackAttempted && _hwdecWasEnabled) {
      _triggerSoftwareDecodeFallback();
      return;
    }
    if (!_firstFrameWatchdogReboundOnce) {
      _firstFrameWatchdogReboundOnce = true;
      if (surf != null && !surf.isDisposed) {
        final desc = await surf.queryCurrent();
        if (!waiting()) return;
        if (desc != null && desc.wid > 0 && desc.width > 0 && desc.height > 0) {
          await _enqueueAndroidSurfaceUpdate(
            desc,
            sourceCtrl: surf,
            shouldForceRebind: () => waiting() && identical(surf.current, desc),
          );
          if (waiting()) _scheduleFirstFrameWatchdog();
          return;
        }
      }
    }
    if (!_hwdecFallbackAttempted && _hwdecWasEnabled) {
      _triggerSoftwareDecodeFallback();
    }
  }
}
