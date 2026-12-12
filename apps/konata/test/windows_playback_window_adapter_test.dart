import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:nativeapi/nativeapi.dart' as native;
import 'package:window_manager/window_manager.dart' as wm;

final class _TestWindow extends Fake implements wm.Window {
  bool fullscreen = false;
  bool alwaysOnTop = false;
  bool reject = false;
  Object? readError;
  Object? writeError;
  bool rejectNormalBounds = false;

  static const normalBounds = native.Rectangle(
    x: 50,
    y: 60,
    width: 1300,
    height: 800,
  );
  static const normalMinimum = native.Size(width: 720, height: 440);
  native.Rectangle _bounds = normalBounds;
  native.Size _minimum = normalMinimum;

  @override
  bool get isMaximized => false;

  @override
  native.Rectangle get bounds => _bounds;

  @override
  set bounds(native.Rectangle value) {
    if (rejectNormalBounds && value == normalBounds) {
      throw StateError('恢复主窗口边界失败');
    }
    _bounds = value;
  }

  @override
  native.Size get minimumSize => _minimum;

  @override
  set minimumSize(native.Size value) => _minimum = value;

  @override
  void setSize(native.Size size, bool animate) {
    _bounds = native.Rectangle(
      x: _bounds.x,
      y: _bounds.y,
      width: size.width,
      height: size.height,
    );
  }

  @override
  set position(native.Point value) {
    _bounds = native.Rectangle(
      x: value.x,
      y: value.y,
      width: _bounds.width,
      height: _bounds.height,
    );
  }

  @override
  bool get isFullScreen {
    if (readError case final error?) throw error;
    return fullscreen;
  }

  @override
  set isFullScreen(bool value) {
    if (writeError case final error?) throw error;
    if (!reject) fullscreen = value;
  }

  @override
  bool get isAlwaysOnTop => alwaysOnTop;

  @override
  set isAlwaysOnTop(bool value) {
    if (writeError case final error?) throw error;
    if (!reject) alwaysOnTop = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const dock = MethodChannel('konata/desktop_mini');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(dock, null));

  test('视频纹理重复释放可忽略已移除状态，其他平台异常必须上报', () async {
    const channel = MethodChannel(WindowsD3d11VideoBridge.channelName);
    final bridge = WindowsD3d11VideoBridge(channel: channel);
    addTearDown(bridge.dispose);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    var failures = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'disposeSession');
      expect(call.arguments, {'sessionId': 7});
      throw PlatformException(
        code: ++failures == 1 ? 'SESSION_NOT_FOUND' : 'RELEASE_FAILED',
      );
    });
    await bridge.disposeSession(7);
    await expectLater(
      bridge.disposeSession(7),
      throwsA(
        isA<PlatformException>().having((e) => e.code, '错误码', 'RELEASE_FAILED'),
      ),
    );
  });

  test('暂停监听纹理变更不会拖住宿主销毁', () async {
    final bridge = WindowsD3d11VideoBridge();
    final subscription = bridge.textureChanges.listen((_) {})..pause();
    try {
      await bridge.dispose().timeout(const Duration(seconds: 2));
    } finally {
      await subscription.cancel();
    }
  });

  test('小窗进入失败时独立恢复主窗口，未完成的表面清理仍可重试', () async {
    final window = _TestWindow();
    final adapter = WindowsPlaybackWindowAdapter(windowLookup: () => window);
    var clearCalls = 0;
    messenger.setMockMethodCallHandler(dock, (call) async {
      if (call.method == 'setVideoSurface') {
        throw PlatformException(code: 'enter_failed');
      }
      if (call.method == 'clearVideoSurface' && ++clearCalls == 1) {
        throw PlatformException(code: 'clear_failed');
      }
      return null;
    });
    await expectLater(
      adapter.enterDesktopMiniWindow(width: 360, height: 203),
      throwsA(
        isA<PlatformException>().having((e) => e.code, '错误码', 'enter_failed'),
      ),
    );
    expect(window.bounds, _TestWindow.normalBounds);
    expect(window.minimumSize, _TestWindow.normalMinimum);
    expect(window.isAlwaysOnTop, isFalse);
    await adapter.exitDesktopMiniWindow();
    expect(clearCalls, 2);
  });

  test('进入与回滚均失败后再次进入不能覆盖原主窗口快照', () async {
    final window = _TestWindow()..rejectNormalBounds = true;
    final adapter = WindowsPlaybackWindowAdapter(windowLookup: () => window);
    var failEnter = true;
    messenger.setMockMethodCallHandler(dock, (call) async {
      if (call.method == 'setVideoSurface' && failEnter) {
        throw PlatformException(code: 'enter_failed');
      }
      return null;
    });
    await expectLater(
      adapter.enterDesktopMiniWindow(width: 360, height: 203),
      throwsA(isA<PlatformException>()),
    );
    expect(window.bounds, isNot(_TestWindow.normalBounds));
    window.rejectNormalBounds = false;
    failEnter = false;
    await adapter.enterDesktopMiniWindow(width: 400, height: 225);
    await adapter.exitDesktopMiniWindow();
    expect(window.bounds, _TestWindow.normalBounds);
    expect(window.minimumSize, _TestWindow.normalMinimum);
    expect(window.isAlwaysOnTop, isFalse);
  });

  test('窗口不可用不是非全屏或置顶成功', () async {
    final adapter = WindowsPlaybackWindowAdapter(windowLookup: () => null);
    await expectLater(adapter.isFullScreen(), throwsStateError);
    await expectLater(adapter.setFullScreen(false), throwsStateError);
    await expectLater(adapter.setAlwaysOnTop(false), throwsStateError);
  });

  test('窗口解析异常与原生读写异常保持原始错误', () async {
    final failure = StateError('窗口原生调用失败');
    final unavailable = WindowsPlaybackWindowAdapter(
      windowLookup: () => throw failure,
    );
    await expectLater(unavailable.isFullScreen(), throwsA(same(failure)));
    final window = _TestWindow()..readError = failure;
    final adapter = WindowsPlaybackWindowAdapter(windowLookup: () => window);
    await expectLater(adapter.isFullScreen(), throwsA(same(failure)));
    window
      ..readError = null
      ..writeError = failure;
    await expectLater(adapter.setFullScreen(true), throwsA(same(failure)));
    await expectLater(adapter.setAlwaysOnTop(true), throwsA(same(failure)));
  });

  test('原生静默拒绝不算成功，重试后确认真实状态', () async {
    final window = _TestWindow()..reject = true;
    final adapter = WindowsPlaybackWindowAdapter(windowLookup: () => window);
    await expectLater(adapter.setFullScreen(true), throwsStateError);
    expect(await adapter.isFullScreen(), isFalse);
    await expectLater(adapter.setAlwaysOnTop(true), throwsStateError);
    window.reject = false;
    await adapter.setFullScreen(true);
    expect(await adapter.isFullScreen(), isTrue);
    await adapter.setAlwaysOnTop(true);
    expect(window.isAlwaysOnTop, isTrue);
  });
}
