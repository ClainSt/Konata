import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(AndroidVideoSurfaceAdapter.underlayChannelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AndroidVideoSurfaceAdapter adapter;
  setUp(() => adapter = AndroidVideoSurfaceAdapter(channel: channel));
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await adapter.dispose();
  });

  Map<String, int> surface(int wid) => {'wid': wid, 'width': 800, 'height': 600};
  Future<void> show() => adapter.syncViewportRect(leftPx: 0, topPx: 0, rightPx: 800, bottomPx: 600);

  test('在途查询不得覆盖新窗口或恢复已释放的句柄', () async {
    for (final replace in [true, false]) {
      final reply = Completer<Object?>();
      messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'current' ? reply.future : null);
      final pending = adapter.queryCurrent();
      if (replace) {
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall('changed', surface(2))),
          null,
        );
      } else {
        await adapter.releaseSurface();
      }
      reply.complete(surface(1));
      expect((await pending)?.wid, replace ? 2 : null);
      expect(adapter.current?.wid, replace ? 2 : null);
    }
  });

  test('显示失败后重试同一视口，成功后继续去重', () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (calls.length == 1) throw PlatformException(code: 'busy');
      return null;
    });
    await show();
    await show();
    await show();
    expect(calls, ['show', 'show']);
  });
}
