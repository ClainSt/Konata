import 'dart:async';

/// 仅传递分类和计时，不采集请求地址、凭据或响应正文。
abstract interface class RequestObserver {
  static RequestObserver? get current =>
      Zone.current[RequestObserver] as RequestObserver?;

  void started(String provider, String stage);

  void recordAttempt(
    String provider,
    String stage,
    int micros, {
    required bool retry,
    required bool timeout,
  });
}

/// 保持同一调度任务在限流、备用线路及传输重试之间的计数。
final class RequestAttempts {
  RequestAttempts(this.observer, this.provider, this.stage);
  final RequestObserver observer;
  final String provider;
  final String stage;
  int _attempts = 0;
  static RequestAttempts? get current =>
      Zone.current[RequestAttempts] as RequestAttempts?;

  Future<T> measure<T>(Future<T> Function() send) async {
    observer.started(provider, stage);
    final retry = _attempts++ > 0;
    final timer = Stopwatch()..start();
    var timeout = false;
    try {
      return await send();
    } on TimeoutException {
      timeout = true;
      rethrow;
    } finally {
      observer.recordAttempt(
        provider,
        stage,
        timer.elapsedMicroseconds,
        retry: retry,
        timeout: timeout,
      );
    }
  }
}
