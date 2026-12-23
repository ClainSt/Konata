part of 'directory_scanner.dart';

Future<List<RemoteEntry>> _listWithAdaptiveRetry(
  MediaSourceGateway gateway,
  String relativePath, {
  required AdaptiveScanController controller,
  bool Function()? isCancelled,
}) async {
  var transientAttempts = 0;
  var rateLimitAttempts = 0;
  while (true) {
    if (isCancelled?.call() ?? false) return const <RemoteEntry>[];
    await controller.acquireSlot(isCancelled: isCancelled);
    if (isCancelled?.call() ?? false) return const <RemoteEntry>[];
    final sw = Stopwatch()..start();
    try {
      final entries = await gateway.listDirectory(relativePath);
      sw.stop();
      controller.recordSuccess(sw.elapsed);
      return entries;
    } catch (error) {
      sw.stop();
      if (isCancelled?.call() ?? false) {
        return const <RemoteEntry>[];
      }
      if (SourceAccessErrorClassifier.isRateLimitError(error)) {
        if (rateLimitAttempts >= controller.profile.maxRateLimitRetries) {
          rethrow;
        }
        rateLimitAttempts++;
        controller.recordRateLimit(retryAfter: SourceAccessErrorClassifier.extractRetryAfter(error));
        continue;
      }
      if (transientAttempts >= controller.profile.maxTransientRetries ||
          SourceAccessErrorClassifier.isNonTransientError(error)) {
        rethrow;
      }
      controller.recordTransientError();
      final delayIdx = transientAttempts < DirectoryScanner._transientRetryDelays.length
          ? transientAttempts
          : DirectoryScanner._transientRetryDelays.length - 1;
      transientAttempts++;
      await Future<void>.delayed(DirectoryScanner._transientRetryDelays[delayIdx]);
    }
  }
}

Future<String?> _readNfoWithAdaptiveRetry(
  MediaSourceGateway gateway,
  String relativePath, {
  required AdaptiveScanController controller,
  bool Function()? isCancelled,
}) async {
  var rateLimitAttempts = 0;
  while (true) {
    if (isCancelled?.call() ?? false) return null;
    await controller.acquireSlot(isCancelled: isCancelled);
    if (isCancelled?.call() ?? false) return null;
    final sw = Stopwatch()..start();
    try {
      final text = await gateway.readTextFile(relativePath);
      sw.stop();
      controller.recordSuccess(sw.elapsed);
      return text;
    } catch (error) {
      sw.stop();
      if (isCancelled?.call() ?? false) return null;
      if (SourceAccessErrorClassifier.isRateLimitError(error)) {
        if (rateLimitAttempts >= 2 || rateLimitAttempts >= controller.profile.maxRateLimitRetries) {
          return null;
        }
        rateLimitAttempts++;
        controller.recordRateLimit(retryAfter: SourceAccessErrorClassifier.extractRetryAfter(error));
        continue;
      }
      return null;
    }
  }
}
