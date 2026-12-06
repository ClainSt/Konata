import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/foundation.dart';

final Object _watchClockKey = Object();

/// 内置视频仅在明确的测试作用域使用可控单调时间，生产继续用原生秒表。
WatchedTracker newVideoWatchedTracker() {
  final clock = Zone.current[_watchClockKey] as int Function()?;
  return WatchedTracker(monotonicClockMs: clock);
}

/// 为一个内置视频测试作用域注入单调毫秒钟，不改动环境时间或全局状态。
@visibleForTesting
T withVideoWatchClock<T>(int Function() clock, T Function() body) =>
    runZoned(body, zoneValues: {_watchClockKey: clock});
