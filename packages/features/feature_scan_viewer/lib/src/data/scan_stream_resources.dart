import 'dart:async';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';

/// 扫图原始字节流与当前连接的释放操作。离线用例可以注入可控流。
typedef ScanSourceStreamOpener =
    Future<({Stream<List<int>> stream, Future<void> Function() close})>
    Function(MediaSourceView source, MediaVariant variant, int maxBytes);

/// 缩略图和灯箱共用的单张图片读取。创建连接、等待首包、读取中均可取消。
final class ScanImageStream {
  ScanImageStream({
    required MediaSourceGatewayFactoryPort gatewayFactory,
    required MediaSourceView source,
    required MediaVariant variant,
    required this.maxBytes,
    required this.onCleanupError,
    ScanSourceStreamOpener? opener,
  }) {
    _watchProgress();
    unawaited(_open(gatewayFactory, source, variant, opener));
  }

  final int maxBytes;
  final void Function(Object, StackTrace) onCleanupError;
  final _result = Completer<Uint8List?>();
  final _bytes = BytesBuilder(copy: false);
  Future<void> Function()? _cancelStream;
  Future<void> Function()? _close;
  bool _stopped = false;
  Future<void>? _closing;
  Timer? _idle;
  static const _idleLimit = Duration(seconds: 30);
  static const _cleanupLimit = Duration(seconds: 2);

  // 打开网关、收到响应和实际读取字节都算进展，空块不续期。慢速连续下载没有总时长限制。
  void _watchProgress() {
    _idle?.cancel();
    _idle = Timer(_idleLimit, () {
      unawaited(
        _finish(
          TimeoutException('读取图片长时间没有进展', _idleLimit),
          StackTrace.current,
        ),
      );
    });
  }

  /// 取消会立即完成读取，尚未返回的网关和字节流由本次请求自行回收。
  Future<Uint8List?> get future => _result.future;

  Future<void> _open(
    MediaSourceGatewayFactoryPort factory,
    MediaSourceView source,
    MediaVariant variant,
    ScanSourceStreamOpener? opener,
  ) async {
    try {
      if (variant.sourceId != source.id.value) {
        throw StateError('图片来源已变化，请重新打开画册');
      }
      if (variant.fileSize > maxBytes) throw _limitError();
      final Stream<List<int>> stream;
      if (opener != null) {
        final opened = await opener(source, variant, maxBytes);
        _close = opened.close;
        stream = opened.stream;
      } else {
        final gateway = await factory.create(source);
        _close = gateway.close;
        if (_stopped) {
          await _release();
          return;
        }
        _watchProgress();
        if (gateway is! ByteRangeReadableGateway) {
          throw StateError('当前媒体源不支持按字节读取扫图');
        }
        // 共享目录已知长度时给出精确右边界，避免再次探测文件大小。
        stream = await (gateway as ByteRangeReadableGateway).openByteRange(
          variant.relativePath,
          start: 0,
          endInclusive:
              source.kind == MediaSourceKind.smb && variant.fileSize > 0
              ? variant.fileSize - 1
              : null,
        );
      }
      if (!_stopped) _watchProgress();
      _cancelStream = stream
          .listen(
            _onChunk,
            onError: (Object error, StackTrace trace) =>
                unawaited(_finish(error, trace)),
            onDone: () => unawaited(_finish()),
          )
          .cancel;
      if (_stopped) await _release();
    } catch (error, trace) {
      if (_stopped) return _release();
      await _finish(error, trace);
    }
  }

  StateError _limitError() =>
      StateError('单张扫图超过读取上限 ${(maxBytes / (1024 * 1024)).round()} MiB，已中止加载');

  void _onChunk(List<int> chunk) {
    if (_stopped || chunk.isEmpty) return;
    if (chunk.length > maxBytes - _bytes.length) {
      unawaited(_finish(_limitError(), StackTrace.current));
      return;
    }
    _watchProgress();
    _bytes.add(chunk);
  }

  Future<void> _finish([Object? error, StackTrace? trace]) async {
    if (_stopped) return;
    _idle?.cancel();
    _stopped = true;
    if (error != null) _bytes.clear();
    await _release();
    if (_result.isCompleted) return;
    if (error != null) {
      _result.completeError(error, trace);
    } else {
      _result.complete(_bytes.takeBytes());
    }
  }

  /// 不等待未返回的网络请求。释放过程中连续取消共用一次关闭操作。
  Future<void> cancel() {
    _idle?.cancel();
    _stopped = true;
    _bytes.clear();
    if (!_result.isCompleted) _result.complete(null);
    return _release();
  }

  Future<void> _release() {
    final cancelStream = _cancelStream;
    final close = _close;
    _cancelStream = null;
    _close = null;
    if (cancelStream == null && close == null) {
      return _closing ?? Future.value();
    }
    // 先移交本轮已取得的资源。迟到的流还会再走一次此处，不能再次关闭网关。
    return _closing = Future.wait<void>([
      ?_closing,
      if (cancelStream != null) _safe(cancelStream),
      if (close != null) _safe(close),
    ]).then((_) {});
  }

  Future<void> _safe(Future<void> Function() release) async {
    try {
      // 部分网关的取消回调也可能等不到服务端响应，不能继续阻塞翻页或后续卡片。
      await release().timeout(_cleanupLimit);
    } catch (error, trace) {
      onCleanupError(error, trace);
    }
  }
}
