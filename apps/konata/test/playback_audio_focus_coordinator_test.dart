import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/playback_audio_focus_coordinator.dart';
import 'package:konata_contracts/konata_contracts.dart';

final class _FocusPort implements AndroidAudioFocusPort {
  final requests = <Completer<bool>>[];
  int releases = 0;

  @override
  Future<bool> requestAudioFocus({
    void Function()? onLoss,
    void Function()? onDuck,
    void Function()? onGain,
  }) {
    final result = Completer<bool>();
    requests.add(result);
    return result.future;
  }

  @override
  Future<void> abandonAudioFocus() async {
    releases++;
  }

  @override
  void dispose() {}
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  test('焦点拒绝不标记持有且不重复申请，下一次播放可重试', () async {
    final port = _FocusPort();
    var denied = 0;
    final coordinator = PlaybackAudioFocusCoordinator(
      port: port,
      onLoss: () {},
      onDuck: () {},
      onGain: () {},
      onDenied: () => denied++,
    );
    addTearDown(coordinator.dispose);
    coordinator.update(true);
    expect(coordinator.held, isFalse);
    port.requests.single.complete(false);
    await _flush();
    expect(denied, 1);
    expect(coordinator.held, isFalse);
    coordinator.update(true);
    expect(port.requests, hasLength(1));
    coordinator.update(false);
    await _flush();
    coordinator.update(true);
    port.requests.last.complete(true);
    await _flush();
    expect(coordinator.held, isTrue);
  });

  test('在途申请期间停止或销毁，完成后串行释放', () async {
    final port = _FocusPort();
    final coordinator = PlaybackAudioFocusCoordinator(
      port: port,
      onLoss: () {},
      onDuck: () {},
      onGain: () {},
      onDenied: () {},
    );
    coordinator.update(true);
    coordinator.dispose();
    port.requests.single.complete(true);
    await _flush();
    expect(port.releases, 1);
    expect(coordinator.held, isFalse);
  });
}
