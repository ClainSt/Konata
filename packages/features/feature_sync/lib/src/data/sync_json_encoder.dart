import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

final _plainEncoder = JsonUtf8Encoder(null, null, 1024);
final _gzipEncoder = JsonUtf8Encoder(null, null, 8192);

/// 分块编码备份、同步分片与清单。只保留最终正文，便于认证重试时逐字节重放。
Uint8List encodeSyncJson(
  Map<String, Object?> value, {
  required int maxBytes,
  required Exception tooLarge,
  required bool compress,
  required int maxDecodedBytes,
  required Exception decodedTooLarge,
}) {
  final output = _PayloadBuffer(maxBytes);
  final input = _JsonBytes(output, maxDecodedBytes, compress);
  final encoder = compress ? _gzipEncoder : _plainEncoder;
  try {
    encoder.startChunkedConversion(input)
      ..add(value)
      ..close();
  } finally {
    // 自定义字段编码失败时，编码器不一定已关闭下游压缩器。
    input.close();
    output.close();
  }
  // 两项同时超限时，沿用先检查解压后大小的顺序。
  if (input.total > maxDecodedBytes) throw decodedTooLarge;
  if (output.exceeded) throw tooLarge;
  return output.bytes.takeBytes();
}

/// 以实际编码字节数计量原文。超限后只计数，不再压缩或累积正文。
final class _JsonBytes extends ByteConversionSink {
  _JsonBytes(this.output, this.limit, bool compress)
    : _gzip = compress ? gzip.encoder.startChunkedConversion(output) : null;

  final _PayloadBuffer output;
  final int limit;
  ByteConversionSink? _gzip;
  int total = 0;

  @override
  void add(List<int> chunk) => addSlice(chunk, 0, chunk.length, false);

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    total += end - start;
    if (total <= limit && !output.exceeded) {
      final compressor = _gzip;
      if (compressor == null) {
        // 上游允许在返回后复用切片，明文只保存有效区间的独立副本。
        output.add(chunk.sublist(start, end));
      } else {
        compressor.addSlice(chunk, start, end, false);
      }
    }
    if (isLast) close();
  }

  @override
  void close() {
    final compressor = _gzip;
    _gzip = null;
    compressor?.close();
  }
}

/// 超过文件上限时立即丢弃已收集的内容，不对外返回部分字节。
final class _PayloadBuffer implements Sink<List<int>> {
  _PayloadBuffer(this.limit);

  final int limit;
  final bytes = BytesBuilder(copy: false);
  bool exceeded = false;

  @override
  void add(List<int> chunk) {
    if (exceeded) return;
    if (chunk.length > limit - bytes.length) {
      exceeded = true;
      bytes.clear();
      return;
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}
