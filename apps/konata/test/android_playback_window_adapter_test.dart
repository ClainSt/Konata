import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('konata/test_playback_window');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('支持原生窗口的设备以宿主沉浸策略为准', () async {
    var nativeFullscreen = false;
    final adapter = AndroidPlaybackWindowAdapter(
      channel: channel,
      isSupported: () => true,
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'isFullscreen') return nativeFullscreen;
      if (call.method == 'fullscreen') return null;
      throw MissingPluginException();
    });
    await adapter.setFullScreen(true);
    expect(await adapter.isFullScreen(), isFalse);
    nativeFullscreen = true;
    expect(await adapter.isFullScreen(), isTrue);
  });

  test('原生窗口异常不通过第二套系统栏或方向控制掩盖', () async {
    final adapter = AndroidPlaybackWindowAdapter(
      channel: channel,
      isSupported: () => true,
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'isFullscreen') return false;
      throw PlatformException(code: 'window_failed');
    });
    await expectLater(
      adapter.setFullScreen(true),
      throwsA(isA<PlatformException>()),
    );
    expect(await adapter.isFullScreen(), isFalse);
    await expectLater(
      adapter.setPreferredLandscape(true),
      throwsA(isA<PlatformException>()),
    );
  });

  test('原生通道缺失及查询返回空值均不是成功确认', () async {
    final adapter = AndroidPlaybackWindowAdapter(
      channel: channel,
      isSupported: () => true,
    );
    await expectLater(
      adapter.setFullScreen(true),
      throwsA(isA<MissingPluginException>()),
    );
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    await expectLater(adapter.isFullScreen(), throwsStateError);
  });
}
