import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata_contracts/konata_contracts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('konata/test_pip_delivery');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const enabled = AndroidPipState(
    eligible: true,
    isPlaying: true,
    canPrevious: false,
    canNext: true,
  );
  const disabled = AndroidPipState(
    eligible: false,
    isPlaying: false,
    canPrevious: false,
    canNext: false,
  );

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('旧资格发布失败时立即交付在途期间的新资格', () async {
    final adapter = AndroidPipAdapter(
      channel: channel,
      isSupported: () => true,
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final calls = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.arguments);
      if (calls.length == 1) {
        entered.complete();
        await release.future;
        throw PlatformException(code: 'sync_failed');
      }
      return null;
    });
    final first = adapter.syncState(enabled);
    await entered.future;
    final second = adapter.syncState(disabled);
    release.complete();
    await Future.wait([first, second]);
    expect(calls, [enabled.toChannelMap(), disabled.toChannelMap()]);
  });

  test('原生可能已写入再报错，回到上次确认值时仍须重发', () async {
    final adapter = AndroidPipAdapter(
      channel: channel,
      isSupported: () => true,
    );
    final calls = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.arguments);
      if (calls.length == 2) throw PlatformException(code: 'sync_failed');
      return null;
    });
    await adapter.syncState(disabled);
    await adapter.syncState(enabled);
    await adapter.syncState(disabled);
    await adapter.syncState(disabled);
    expect(calls, [
      disabled.toChannelMap(),
      enabled.toChannelMap(),
      disabled.toChannelMap(),
    ]);
  });

  test('已确认状态的空操作不能吞掉紧随其后的资格变更', () async {
    final adapter = AndroidPipAdapter(
      channel: channel,
      isSupported: () => true,
    );
    final calls = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.arguments);
      return null;
    });
    await adapter.syncState(enabled);
    final same = adapter.syncState(enabled);
    final changed = adapter.syncState(disabled);
    await Future.wait([same, changed]);
    expect(calls, [enabled.toChannelMap(), disabled.toChannelMap()]);
  });

  test('持续拒绝时不自旋，同值后续通知可重试', () async {
    final adapter = AndroidPipAdapter(
      channel: channel,
      isSupported: () => true,
    );
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      throw PlatformException(code: 'sync_failed');
    });
    await adapter.syncState(enabled);
    expect(calls, 1);
    await adapter.syncState(enabled);
    expect(calls, 2);
  });
}
