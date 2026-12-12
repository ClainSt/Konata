import 'dart:async';
import 'dart:developer' as developer;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:nativeapi/nativeapi.dart' as native;
import 'package:window_manager/window_manager.dart' as wm;

import 'windows_window_host.dart';

/// Windows 桌面端高色深 D3D11 / DirectComposition 视频渲染桥接器。
///
/// 仅由 `bootstrap/windows_app.dart` 装配注入，物理隔离于 Android 裁剪入口之外。
final class WindowsD3d11VideoBridge implements KonataVideoTextureBridge {
  /// 构造桌面视频渲染通道桥接器。
  WindowsD3d11VideoBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName) {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  /// 与 Windows 原生宿主约定的通道名称。
  static const String channelName = 'konata/d3d11_video';

  final MethodChannel _channel;
  final StreamController<NativeTextureChangedEvent> _changesController =
      StreamController<NativeTextureChangedEvent>.broadcast();

  @override
  Stream<NativeTextureChangedEvent> get textureChanges =>
      _changesController.stream;

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onTextureChanged' && call.arguments is Map) {
      final raw = call.arguments as Map<Object?, Object?>;
      if (!_changesController.isClosed) {
        _changesController.add(
          NativeTextureChangedEvent(
            sessionId: (raw['sessionId'] as num?)?.toInt() ?? 0,
            textureId: (raw['textureId'] as num?)?.toInt() ?? -1,
            backend: raw['backend']?.toString() ?? 'sw',
            surfaceFormat: raw['surfaceFormat']?.toString() ?? '',
            colorBitDepth: (raw['colorBitDepth'] as num?)?.toInt() ?? 8,
            adapterName: raw['adapterName']?.toString() ?? '',
            reason: raw['reason']?.toString() ?? '',
          ),
        );
      }
    }
    return null;
  }

  @override
  Future<NativeVideoSessionHandle> createSession({
    required int mpvHandleAddress,
    int width = 1280,
    int height = 720,
    bool preferSoftware = false,
    String renderBackend = 'gpu_next',
  }) async {
    final nativeBackend = switch (renderBackend) {
      'comp_10bit' => 'dcomp_10bit',
      'comp_fp16' => 'dcomp_fp16',
      'texture_fallback' => 'd3d11_10bit',
      _ => renderBackend,
    };
    final result = await _channel
        .invokeMapMethod<String, Object?>('createSession', <String, Object?>{
          'mpvHandle': mpvHandleAddress,
          'width': width,
          'height': height,
          'preferSoftware': preferSoftware,
          'renderBackend': nativeBackend,
        });
    if (result == null) {
      throw StateError('桌面视频纹理通道 createSession 返回空结果');
    }
    return NativeVideoSessionHandle(
      sessionId: (result['sessionId'] as num?)?.toInt() ?? 0,
      textureId: (result['textureId'] as num?)?.toInt() ?? -1,
      backend: result['backend']?.toString() ?? 'gpu_next',
      surfaceFormat:
          result['surfaceFormat']?.toString() ??
          'DXGI_FORMAT_R10G10B10A2_UNORM',
      colorBitDepth: (result['colorBitDepth'] as num?)?.toInt() ?? 10,
      underlaySwapChainActive: result['dcompActive'] == true,
      nativeWindowHandle: (result['nativeWindowHandle'] as num?)?.toInt() ?? 0,
      adapterName: result['adapterName']?.toString() ?? '',
    );
  }

  @override
  Future<void> resize({
    required int sessionId,
    required int width,
    required int height,
  }) async {
    if (sessionId <= 0 || width <= 0 || height <= 0) return;
    await _channel.invokeMethod<void>('resize', <String, Object?>{
      'sessionId': sessionId,
      'width': width,
      'height': height,
    });
  }

  @override
  Future<void> setViewportRect({
    required int sessionId,
    required int leftPx,
    required int topPx,
    required int rightPx,
    required int bottomPx,
    double cornerRadiusPx = 0.0,
    bool visible = true,
  }) async {
    if (sessionId <= 0) return;
    try {
      await _channel.invokeMethod<void>('setViewportRect', <String, Object?>{
        'sessionId': sessionId,
        'leftPx': leftPx,
        'topPx': topPx,
        'rightPx': rightPx,
        'bottomPx': bottomPx,
        'cornerRadiusPx': cornerRadiusPx,
        'visible': visible,
      });
    } on MissingPluginException catch (error) {
      developer.log(
        '跳过桌面视口同步',
        name: 'konata.windows_video_bridge',
        error: error,
      );
    } on PlatformException catch (error) {
      developer.log(
        '跳过瞬态桌面视口异常',
        name: 'konata.windows_video_bridge',
        error: error,
      );
    }
  }

  @override
  Future<NativeSessionMetrics?> getSessionMetrics(int sessionId) async {
    if (sessionId <= 0) return null;
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'getSessionMetrics',
        <String, Object?>{'sessionId': sessionId},
      );
      if (result == null) return null;
      return NativeSessionMetrics(
        renderedFrames: (result['renderedFrames'] as num?)?.toInt() ?? 0,
        renderP50Us: (result['renderP50Us'] as num?)?.toInt() ?? 0,
        renderP99Us: (result['renderP99Us'] as num?)?.toInt() ?? 0,
        renderAvgUs: (result['renderAvgUs'] as num?)?.toInt() ?? 0,
        backend: result['backend']?.toString() ?? '',
        surfaceFormat: result['surfaceFormat']?.toString() ?? '',
        colorBitDepth: (result['colorBitDepth'] as num?)?.toInt() ?? 8,
        underlaySwapChainActive: result['dcompActive'] == true,
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<bool> setHdrFboEnabled({
    required int sessionId,
    required bool enabled,
  }) async {
    if (sessionId <= 0) return false;
    try {
      final applied = await _channel.invokeMethod<bool>(
        'setHdrFboEnabled',
        <String, Object?>{'sessionId': sessionId, 'enabled': enabled},
      );
      return applied == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> disposeSession(int sessionId) async {
    if (sessionId <= 0) return;
    try {
      await _channel.invokeMethod<void>('disposeSession', <String, Object?>{
        'sessionId': sessionId,
      });
    } on MissingPluginException {
      // 无原生桌面上下文时忽略会话释放。
    } on PlatformException catch (error) {
      // 仅已移除的会话可视为释放完成，其他异常必须交由播放内核阻止过早销毁。
      if (error.code != 'SESSION_NOT_FOUND') rethrow;
    }
  }

  @override
  Future<({bool available, String adapterName})> getAdapterInfo() async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'getAdapterInfo',
      );
      if (result == null) {
        return (available: false, adapterName: '');
      }
      return (
        available: result['available'] == true,
        adapterName: result['adapterName']?.toString() ?? '',
      );
    } on MissingPluginException {
      return (available: false, adapterName: '');
    } on PlatformException {
      return (available: false, adapterName: '');
    }
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    // 暂停中的视图监听者不应阻塞宿主退出。
    unawaited(_changesController.close());
  }
}

typedef _DesktopNormalWindowSnapshot = ({
  ui.Rect bounds,
  native.Size minimumSize,
  bool maximized,
  bool fullscreen,
  bool alwaysOnTop,
});

/// Windows 桌面端窗口全屏、置顶与迷你窗口几何切换适配器（支持主窗口完整边界保存与恢复）。
final class WindowsPlaybackWindowAdapter
    implements
        PlaybackHostWindowPort,
        DesktopMiniDockPort,
        DesktopAudioMiniWindowPort {
  /// 创建桌面窗口播控适配器。
  WindowsPlaybackWindowAdapter({
    WindowMaterialController? materialController,
    wm.Window? Function()? windowLookup,
  }) : _materialController = materialController ?? WindowMaterialController(),
       _windowLookup = windowLookup ?? _lookupNativeWindow;

  final WindowMaterialController _materialController;
  final wm.Window? Function() _windowLookup;

  static const _dockChannel = MethodChannel('konata/desktop_mini');
  DesktopMiniDockSide? _dockSide;
  late final StreamController<String> _miniEvents =
      StreamController<String>.broadcast(
        onListen: () => _dockChannel.setMethodCallHandler((call) async {
          if (_inMiniWindow &&
              (call.method == 'moveEnded' || call.method == 'audioBlur')) {
            _miniEvents.add(call.method);
          }
          return null;
        }),
        onCancel: () => _dockChannel.setMethodCallHandler(null),
      );

  @override
  Stream<void> get desktopMiniMoveEnded => _miniEvents.stream
      .where((event) => event == 'moveEnded')
      .map<void>((_) {});

  @override
  Stream<void> get desktopAudioMiniBlur => _miniEvents.stream
      .where((event) => event == 'audioBlur')
      .map<void>((_) {});

  @override
  Future<DesktopMiniDockSide?> snapDesktopMiniWindow() async {
    if (!_inMiniWindow) return null;
    final side = await _dockChannel.invokeMethod<String>('fit', 'snap');
    _dockSide = switch (side) {
      'left' => DesktopMiniDockSide.left,
      'right' => DesktopMiniDockSide.right,
      _ => null,
    };
    return _dockSide;
  }

  Future<void> _fitMiniWindow() =>
      _dockChannel.invokeMethod<void>('fit', _dockSide?.name ?? 'clamp');
  _DesktopNormalWindowSnapshot? _normalWindow;
  ui.Offset? _lastMiniWindowOrigin;
  bool _inMiniWindow = false;
  ui.Size? _audioMiniContentSize;

  bool? _savedAudioShadow;
  bool? _savedAudioResizable;
  bool? _savedAudioMaximizable;

  /// 通过窗口管理库登记异形轮廓，防止隐藏标题栏逻辑将其当作主题区域清除。
  void _applyAudioShape(wm.Window win, ui.Size size) {
    final client = win.contentSize.toSize();
    final scale = math.min(
      1.0,
      math.min(client.width / size.width, client.height / size.height),
    );
    if (!scale.isFinite || scale <= 0) throw StateError('音频小窗客户区尺寸无效');
    final w = size.width * scale;
    final h = size.height * scale;
    final x = (client.width - w) / 2;
    final y = (client.height - h) / 2;
    final tucked = size.width < size.height;
    final r = math.min(w, h) / 2;
    final leftRadius = tucked && _dockSide == DesktopMiniDockSide.left
        ? 0.0
        : r;
    final rightRadius = tucked && _dockSide != DesktopMiniDockSide.left
        ? 0.0
        : r;
    final shape = native.WindowShape.create();
    if (shape == null) throw StateError('无法创建音频小窗轮廓');
    try {
      void arc(double cx, double cy, double radius, double begin) {
        for (var i = 0; i <= 16; i++) {
          final angle = begin + i * math.pi / 32;
          if (!shape.addPoint(
            native.Point(
              x: cx + radius * math.cos(angle),
              y: cy + radius * math.sin(angle),
            ),
          )) {
            throw StateError('无法登记音频小窗轮廓点');
          }
        }
      }

      arc(x + w - rightRadius, y + rightRadius, rightRadius, -math.pi / 2);
      arc(x + w - rightRadius, y + h - rightRadius, rightRadius, 0);
      arc(x + leftRadius, y + h - leftRadius, leftRadius, math.pi / 2);
      arc(x + leftRadius, y + leftRadius, leftRadius, math.pi);
      if (!win.setShape(shape) || !win.isShaped) {
        throw StateError('无法应用音频异形窗口');
      }
    } finally {
      shape.dispose();
    }
  }

  Future<void> _setAudioMiniRegion(ui.Size? size) async {
    if (size == null && _audioMiniContentSize == null) return;
    final win = _currentWindow();
    if (size == null) {
      if (!win.setShape(null)) throw StateError('无法清除音频小窗轮廓');
      win.hasShadow = _savedAudioShadow ?? true;
      win.isResizable = _savedAudioResizable ?? true;
      win.isMaximizable = _savedAudioMaximizable ?? true;
      await _dockChannel.invokeMethod<void>('clearAudioSurface');
      await _materialController.setAudioMini(false);
      _savedAudioShadow = null;
      _savedAudioResizable = null;
      _savedAudioMaximizable = null;
    } else {
      final entering = _audioMiniContentSize == null;
      if (entering) {
        _savedAudioShadow = win.hasShadow;
        _savedAudioResizable = win.isResizable;
        _savedAudioMaximizable = win.isMaximizable;
        await _materialController.setAudioMini(true);
      }
      try {
        if (entering) {
          win.hasShadow = false;
          win.isResizable = false;
          win.isMaximizable = false;
        }
        _applyAudioShape(win, size);
        await _dockChannel.invokeMethod<void>('setAudioSurface');
      } catch (_) {
        if (entering) {
          if (win.isShaped) win.setShape(null);
          win.hasShadow = _savedAudioShadow ?? true;
          win.isResizable = _savedAudioResizable ?? true;
          win.isMaximizable = _savedAudioMaximizable ?? true;
          _savedAudioShadow = null;
          _savedAudioResizable = null;
          _savedAudioMaximizable = null;
          await _dockChannel.invokeMethod<void>('clearAudioSurface');
          await _materialController.setAudioMini(false);
        }
        rethrow;
      }
    }
    _audioMiniContentSize = size;
  }

  static wm.Window? _lookupNativeWindow() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) {
      return null;
    }
    return wm.WindowManager.instance.getCurrent();
  }

  wm.Window _currentWindow() =>
      _windowLookup() ?? (throw StateError('桌面窗口不可用'));

  Future<void> _ensureNativeControlsHidden() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      await Window.hideWindowControls();
    } catch (error, stack) {
      developer.log(
        '隐藏原生标题栏控制键失败',
        name: 'konata.windows_playback_window',
        error: error,
        stackTrace: stack,
      );
    }
  }

  void _setConfirmedFullscreen(wm.Window win, bool enable) {
    if (win.isFullScreen == enable) return;
    win.isFullScreen = enable;
    if (win.isFullScreen != enable) {
      throw StateError('原生窗口未确认全屏切换');
    }
  }

  void _setConfirmedAlwaysOnTop(wm.Window win, bool enable) {
    if (win.isAlwaysOnTop == enable) return;
    win.isAlwaysOnTop = enable;
    if (win.isAlwaysOnTop != enable) {
      throw StateError('原生窗口未确认置顶切换');
    }
  }

  @override
  Future<bool> isFullScreen() async => _currentWindow().isFullScreen;

  @override
  Future<void> setFullScreen(bool enable) async {
    _setConfirmedFullscreen(_currentWindow(), enable);
    await _ensureNativeControlsHidden();
  }

  @override
  Future<void> setAlwaysOnTop(bool enable) async =>
      _setConfirmedAlwaysOnTop(_currentWindow(), enable);

  @override
  Future<void> enterDesktopMiniWindow({
    required double width,
    required double height,
  }) => _enterDesktopMiniWindow(width: width, height: height);

  @override
  Future<void> enterDesktopAudioMiniWindow({
    required double width,
    required double height,
  }) => _enterDesktopMiniWindow(
    width: width,
    height: height,
    // 音频组件为每边保留 8dp 窗口余量，只裁剪实际圆盘或胶囊。
    audioContentSize: ui.Size(width - 16, height - 16),
  );

  Future<void> _enterDesktopMiniWindow({
    required double width,
    required double height,
    ui.Size? audioContentSize,
  }) async {
    final win = _currentWindow();
    if (!_inMiniWindow && _normalWindow != null) {
      // 上次回滚未完成，必须先恢复原主窗口，不能用异常小窗覆盖快照。
      await _recoverNormalWindow(win);
    }
    if (_inMiniWindow) {
      final previous = win.bounds.toRect();
      final previousMinSize = win.minimumSize;
      final previousAudioSize = _audioMiniContentSize;
      final targetSize = ui.Size(width, height);
      try {
        win.minimumSize = wm.SizeToNative(targetSize).toNative();
        win.setSize(wm.SizeToNative(targetSize).toNative(), false);
        // 保持小窗右边缘稳定，展开时避免向原有右侧继续增长。
        win.position = wm.OffsetToNative(
          ui.Offset(
            _dockSide == DesktopMiniDockSide.left
                ? previous.left
                : previous.right - width,
            previous.top,
          ),
        ).toNative();
        await _setAudioMiniRegion(audioContentSize);
        await _setVideoMiniAspect(audioContentSize == null);
        // 区域更新后才吸附，确保原生计算使用新轮廓而非旧尺寸。
        await _fitMiniWindow();
      } catch (error, stack) {
        try {
          await _runWindowRecovery([
            () async {
              win.minimumSize = previousMinSize;
              win.bounds = wm.RectToNative(previous).toNative();
            },
            () => _setAudioMiniRegion(previousAudioSize),
            () => _setVideoMiniAspect(previousAudioSize == null),
          ]);
        } catch (_) {
          _inMiniWindow = false;
        }
        Error.throwWithStackTrace(error, stack);
      }
      return;
    }
    final snapshot = (
      bounds: win.bounds.toRect(),
      minimumSize: win.minimumSize,
      maximized: win.isMaximized,
      fullscreen: win.isFullScreen,
      alwaysOnTop: win.isAlwaysOnTop,
    );
    _normalWindow = snapshot;
    try {
      _setConfirmedFullscreen(win, false);
      if (snapshot.maximized) win.unmaximize();
      final normalBounds = win.bounds.toRect();
      _normalWindow = (
        bounds:
            normalBounds.width >= KonataAdaptiveTokens.desktopRestoreWidth &&
                normalBounds.height >= KonataAdaptiveTokens.desktopRestoreHeight
            ? normalBounds
            : KonataPlaybackTokens.desktopNormalWindowFallbackBounds,
        minimumSize: snapshot.minimumSize,
        maximized: snapshot.maximized,
        fullscreen: snapshot.fullscreen,
        alwaysOnTop: snapshot.alwaysOnTop,
      );
      final targetSize = ui.Size(width, height);
      final minSize =
          height < KonataPlaybackTokens.desktopAlwaysOnTopVideoMinSize.height
          ? targetSize
          : (width - height).abs() <= 24.0
          ? KonataPlaybackTokens.desktopAlwaysOnTopAudioMinSize
          : KonataPlaybackTokens.desktopAlwaysOnTopVideoMinSize;
      win.minimumSize = wm.SizeToNative(minSize).toNative();
      win.setSize(wm.SizeToNative(targetSize).toNative(), false);
      final saved = _normalWindow!.bounds;
      final desiredOrigin =
          _lastMiniWindowOrigin ??
          ui.Offset(
            (saved.right -
                targetSize.width -
                KonataPlaybackTokens.desktopAlwaysOnTopMiniEdgeOffset),
            (saved.bottom -
                targetSize.height -
                KonataPlaybackTokens.desktopAlwaysOnTopMiniEdgeOffset),
          );
      win.position = wm.OffsetToNative(desiredOrigin).toNative();
      _setConfirmedAlwaysOnTop(win, true);
      await _ensureNativeControlsHidden();
      await _setAudioMiniRegion(audioContentSize);
      await _setVideoMiniAspect(audioContentSize == null);
      await _fitMiniWindow();
      _inMiniWindow = true;
    } catch (error, stack) {
      // 切换失败时恢复此前窗口属性；保留原始异常供调用方回滚界面状态。
      try {
        await _recoverNormalWindow(win);
      } catch (_) {
        // 原主窗口快照仍有效，后续退出或重新进入时继续恢复。
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _setVideoMiniAspect(bool enabled) => _dockChannel
      .invokeMethod<void>(enabled ? 'setVideoSurface' : 'clearVideoSurface');

  /// 窗口属性和原生表面分别恢复，某一项失败不阻断其余清理。
  Future<void> _runWindowRecovery(
    List<Future<void> Function()> operations,
  ) async {
    Object? firstError;
    StackTrace? firstStack;
    for (final operation in operations) {
      try {
        await operation();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
        developer.log(
          '桌面窗口恢复操作失败',
          name: 'konata.windows_playback_window',
          error: error,
          stackTrace: stack,
        );
      }
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }

  Future<void> _recoverNormalWindow(wm.Window win) async {
    final snapshot = _normalWindow;
    if (snapshot == null) return;
    await _runWindowRecovery([
      () => _setAudioMiniRegion(null),
      () => _setVideoMiniAspect(false),
      () async {
        _setConfirmedAlwaysOnTop(win, snapshot.alwaysOnTop);
      },
      () async {
        win.minimumSize = snapshot.minimumSize;
        win.bounds = wm.RectToNative(snapshot.bounds).toNative();
        if (snapshot.maximized && !win.isMaximized) win.maximize();
        _setConfirmedFullscreen(win, snapshot.fullscreen);
      },
      _ensureNativeControlsHidden,
    ]);
    _inMiniWindow = false;
    _dockSide = null;
    _normalWindow = null;
  }

  @override
  Future<void> exitDesktopMiniWindow() async {
    if (_normalWindow == null) return;
    final win = _currentWindow();
    if (!_inMiniWindow) {
      await _recoverNormalWindow(win);
      return;
    }
    final miniBounds = win.bounds.toRect();
    final miniMinSize = win.minimumSize;
    final miniAudioSize = _audioMiniContentSize;
    try {
      await _recoverNormalWindow(win);
      _lastMiniWindowOrigin = miniBounds.topLeft;
    } catch (error, stack) {
      // 只有小窗回滚完整成功，才仍将它视为已确认的小窗状态。
      try {
        await _runWindowRecovery([
          () async {
            _setConfirmedFullscreen(win, false);
            if (win.isMaximized) win.unmaximize();
            win.minimumSize = miniMinSize;
            win.bounds = wm.RectToNative(miniBounds).toNative();
          },
          () async {
            _setConfirmedAlwaysOnTop(win, true);
          },
          () => _setAudioMiniRegion(miniAudioSize),
          () => _setVideoMiniAspect(miniAudioSize == null),
        ]);
      } catch (_) {
        _inMiniWindow = false;
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  Future<void> setKeepScreenOn(bool enable) async {
    // 桌面端由原生播放引擎自行维护防休眠请求。
  }

  @override
  Future<void> setPreferredLandscape(bool landscape) async {
    // 桌面端无需屏幕旋转锁定。
  }
}

/// 构造 Windows 桌面专属外部播放器 SQLite 持久化配置仓储（隔离于 Android 裁剪入口之外）。
DesktopExternalPlayerStore createWindowsExternalPlayerStore(
  KonataDatabaseBundle databases,
) {
  return SqliteDesktopExternalPlayerStore(databases.userState.engine);
}

/// 构造 Windows 桌面专属外部播放器接力网关（支持 MPV IPC / PotPlayer Win32 / Foobar Beefweb）。
DesktopRelayGateway createWindowsDesktopRelayGateway({
  required DesktopExternalPlayerStore store,
  required LocalStreamBridgePort streamBridge,
  required MediaSourceGatewayFactoryPort gatewayFactory,
  required StorageRootPort storageRoot,
}) {
  return WindowsDesktopRelayGateway(
    store: store,
    launcher: RealExternalPlayerLauncher(
      streamBridge: streamBridge,
      gatewayFactory: gatewayFactory,
      storageRoot: storageRoot,
    ),
  );
}

/// 构造 Windows 桌面专属 `libmpv` 渲染与 WASAPI 独占音频参数策略委托。
MpvPlatformProfileDelegate createWindowsMpvProfileDelegate() {
  return const WindowsMpvProfileDelegate();
}

/// Windows 桌面专属传统代码页字幕字节解码回调（支持 Shift-JIS / GB18030 / Big5）。
LegacyCodePageDecoder get windowsLegacyCodePageDecoder =>
    WindowsCodePageDecoder.decode;
