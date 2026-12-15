import 'dart:async';

import 'package:engine_sources/engine_sources.dart';

typedef ScrapeTiming = ({int count, int micros});
typedef SlowWork = ({String title, int micros, String stage});

/// 一次任务的不可变快照。网络用时按请求累加，允许与其他作品的处理重叠。
final class ScrapePerformance {
  const ScrapePerformance({
    required this.elapsed,
    required this.processing,
    required this.requests,
    this.pending = const {},
    this.phases = const {},
    this.scanPasses = 0,
    this.reusedDirectories = 0,
    this.scanRateLimits = 0,
    this.timeoutCounts = const {},
    this.retryCounts = const {},
    required this.slowest,
    required this.persistMicros,
    required this.timeouts,
    required this.retries,
    required this.hits,
    required this.lookups,
    required this.skipped,
    required this.failures,
    required this.workMicros,
  });
  final Duration elapsed, processing;
  final int scanPasses, reusedDirectories, scanRateLimits;
  final Map<String, ScrapeTiming> requests;
  final Map<String, int> pending, phases, timeoutCounts, retryCounts;
  final List<SlowWork> slowest;
  final int persistMicros,
      timeouts,
      retries,
      hits,
      lookups,
      skipped,
      failures,
      workMicros;

  double rate(int done) => processing.inMicroseconds == 0
      ? 0
      : done * 60000000 / processing.inMicroseconds;
  String speedLabel(int done, int total) {
    final rpm = rate(done);
    if (rpm <= 0) return '正在估算速度';
    final seconds = ((total - done) * 60 / rpm).ceil();
    final eta = seconds >= 60
        ? '${seconds ~/ 60}分${seconds % 60}秒'
        : '$seconds秒';
    return '${rpm.toStringAsFixed(1)} 部/分${seconds > 0 ? ' · 预计剩余 $eta' : ''}';
  }
}

final class _WorkTiming {
  final stages = <String, int>{};
}

/// 同一次刷新中的解析、选图、拆分与系列检查共用网络结果，不继承上一次操作的缓存。
abstract final class ScrapeRequestScope {
  /// 扫描沿用本轮计时器，前台操作单独划分范围，不触发批量扫描的短超时。
  static Object? get current =>
      ScrapeMeter.current ?? Zone.current[ScrapeRequestScope];

  /// 进入一次独立的手动操作，嵌套的匹配流程沿用外层结果。
  static Future<T> refresh<T>(Future<T> Function() task) => current == null
      ? runZoned(task, zoneValues: {ScrapeRequestScope: Object()})
      : task();
}

/// 利用异步上下文隔离并发扫描及作品，不在全局保存任何上一次扫描数据。
final class ScrapeMeter implements RequestObserver {
  static ScrapeMeter? get current => Zone.current[ScrapeMeter] as ScrapeMeter?;
  final _clock = Stopwatch()..start();
  final processing = Stopwatch();
  int _scanPasses = 0, _reusedDirectories = 0, _scanRateLimits = 0;

  void startScan() {
    _scanPasses++;
  }

  void recordScan(DirectoryScanResult result) {
    _reusedDirectories += result.reusedDirectories;
    _scanRateLimits += result.rateLimitHits;
  }

  final _phases = <String, int>{};
  final _timeoutCounts = <String, int>{};
  final _retryCounts = <String, int>{};
  String _phase = '准备与读取快照';
  int _start = 0;

  void enter(String phase) {
    final now = _clock.elapsedMicroseconds;
    _phases[_phase] = (_phases[_phase] ?? 0) + now - _start;
    _start = now;
    _phase = phase;
  }

  final _requests = <String, ScrapeTiming>{};
  final _slowest = <SlowWork>[];
  int _persist = 0,
      _timeouts = 0,
      _retries = 0,
      _hits = 0,
      _lookups = 0,
      skipped = 0,
      failures = 0,
      _workMicros = 0;

  Future<T> run<T>(Future<T> Function() task) =>
      runZoned(task, zoneValues: {ScrapeMeter: this, RequestObserver: this});

  void cache(bool hit) {
    _lookups++;
    if (hit) _hits++;
  }

  void retry() {
    _retries++;
  }

  void _stage(String name, int micros) {
    final work = Zone.current[_WorkTiming] as _WorkTiming?;
    if (work != null) work.stages[name] = (work.stages[name] ?? 0) + micros;
  }

  final _pending = <String, int>{};
  @override
  void started(String provider, String stage) {
    final key = '$provider · $stage';
    _pending[key] = (_pending[key] ?? 0) + 1;
  }

  @override
  void recordAttempt(
    String provider,
    String stage,
    int micros, {
    required bool retry,
    required bool timeout,
  }) {
    final key = '$provider · $stage';
    final left = (_pending[key] ?? 1) - 1;
    if (left == 0) {
      _pending.remove(key);
    } else {
      _pending[key] = left;
    }
    final old = _requests[key];
    _requests[key] = (
      count: (old?.count ?? 0) + 1,
      micros: (old?.micros ?? 0) + micros,
    );
    if (timeout) {
      _timeouts++;
      _timeoutCounts[key] = (_timeoutCounts[key] ?? 0) + 1;
    }
    if (retry) {
      _retries++;
      _retryCounts[key] = (_retryCounts[key] ?? 0) + 1;
    }
    _stage(key, micros);
  }

  Future<T> work<T>(
    String title,
    Future<T> Function() action, {
    bool Function()? isCancelled,
  }) async {
    final timing = _WorkTiming();
    final clock = Stopwatch()..start();
    final result = await runZoned(action, zoneValues: {_WorkTiming: timing});
    if (!(isCancelled?.call() ?? false)) {
      final us = clock.elapsedMicroseconds;
      _workMicros += us;
      if (_slowest.length < 10 || us > _slowest.last.micros) {
        final stages = timing.stages.entries;
        final stage = stages.isEmpty
            ? '本地处理'
            : stages.reduce((a, b) => a.value >= b.value ? a : b).key;
        _slowest.add((title: title, micros: us, stage: stage));
        _slowest.sort((a, b) => b.micros.compareTo(a.micros));
        if (_slowest.length > 10) _slowest.removeLast();
      }
    }
    return result;
  }

  Future<T> persist<T>(Future<T> Function() action) async {
    final timer = Stopwatch()..start();
    try {
      return await action();
    } finally {
      final us = timer.elapsedMicroseconds;
      _persist += us;
      _stage('入库', us);
    }
  }

  ScrapePerformance snapshot() {
    final elapsed = _clock.elapsed;
    return ScrapePerformance(
      elapsed: elapsed,
      scanPasses: _scanPasses,
      reusedDirectories: _reusedDirectories,
      scanRateLimits: _scanRateLimits,
      phases: Map.unmodifiable({
        ..._phases,
        _phase: (_phases[_phase] ?? 0) + elapsed.inMicroseconds - _start,
      }),
      timeoutCounts: Map.unmodifiable(_timeoutCounts),
      retryCounts: Map.unmodifiable(_retryCounts),
      processing: processing.elapsed,
      requests: Map.unmodifiable(_requests),
      pending: Map.unmodifiable(_pending),
      slowest: List.unmodifiable(_slowest),
      persistMicros: _persist,
      timeouts: _timeouts,
      retries: _retries,
      hits: _hits,
      lookups: _lookups,
      skipped: skipped,
      failures: failures,
      workMicros: _workMicros,
    );
  }
}
