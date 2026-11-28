import 'dart:async';
import 'dart:developer' as developer;

import 'package:konata_contracts/konata_contracts.dart';

/// 串行协调播放意图与系统音频焦点；只有原生确认后才持有焦点。
final class PlaybackAudioFocusCoordinator {
  PlaybackAudioFocusCoordinator({
    required this.port,
    required this.onLoss,
    required this.onDuck,
    required this.onGain,
    required this.onDenied,
  });

  final AndroidAudioFocusPort port;
  final void Function() onLoss;
  final void Function() onDuck;
  final void Function() onGain;
  final void Function() onDenied;
  bool _desired = false;
  bool _attempted = false;
  bool _held = false;
  bool _running = false;
  bool _disposed = false;

  bool get held => _held;

  void update(bool playing) {
    if (_disposed || _desired == playing) return;
    _desired = playing;
    _schedule();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _desired = false;
    _schedule();
  }

  void _schedule() {
    if (_running) return;
    _running = true;
    unawaited(_reconcile());
  }

  Future<void> _reconcile() async {
    try {
      while (_attempted != _desired) {
        final request = _desired;
        _attempted = request;
        if (request) {
          try {
            _held = await port.requestAudioFocus(
              onLoss: () {
                if (!_disposed && _desired) onLoss();
              },
              onDuck: () {
                if (!_disposed && _desired) onDuck();
              },
              onGain: () {
                if (!_disposed && _desired) onGain();
              },
            );
          } catch (error, stack) {
            _held = false;
            developer.log('申请音频焦点失败', error: error, stackTrace: stack);
          }
          if (!_held && !_disposed && _desired) onDenied();
        } else {
          _held = false;
          if (!_disposed) onGain();
          try {
            await port.abandonAudioFocus();
          } catch (error, stack) {
            developer.log('释放音频焦点失败', error: error, stackTrace: stack);
          }
        }
      }
    } finally {
      _running = false;
      if (_attempted != _desired) _schedule();
    }
  }
}
