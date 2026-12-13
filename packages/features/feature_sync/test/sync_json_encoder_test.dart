import 'dart:convert';
import 'dart:io';

import 'package:feature_sync/src/data/sync_json_encoder.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const decodedError = FormatException('原文超限');
  const outputError = FormatException('输出超限');
  for (final compress in [false, true]) {
    test('按实际字节计算两层上限，恰好等于上限可用，超限优先报告原文大小，压缩 $compress', () {
      final payload = <String, Object?>{
        '作品': '字幕🎧\u0000\ud800\n"\\' * 1800,
        '标签': ['中', true, null, -0.0],
      };
      final raw = utf8.encode(jsonEncode(payload));
      final expected = compress ? gzip.encode(raw) : raw;
      List<int> encode(int input, int output) => encodeSyncJson(
        payload,
        maxBytes: output,
        tooLarge: outputError,
        compress: compress,
        maxDecodedBytes: input,
        decodedTooLarge: decodedError,
      );

      expect(encode(raw.length, expected.length), orderedEquals(expected));
      expect(
        () => encode(raw.length - 1, expected.length),
        throwsA(same(decodedError)),
      );
      expect(
        () => encode(raw.length, expected.length - 1),
        throwsA(same(outputError)),
      );
      expect(() => encode(raw.length - 1, 1), throwsA(same(decodedError)));
      expect(encode(raw.length, expected.length), orderedEquals(expected));
    });

    test('跨块编码中途失败仍拒绝非法值，下一次输出独立，压缩 $compress', () {
      List<int> encode(Object? value) => encodeSyncJson(
        {'字段': value},
        maxBytes: 1 << 20,
        tooLarge: outputError,
        compress: compress,
        maxDecodedBytes: 1 << 20,
        decodedTooLarge: decodedError,
      );
      expect(
        () => encode(['字' * 10000, double.nan]),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      final bytes = encode(null);
      final original = bytes.toList();
      bytes[0] ^= 1;
      expect(encode(null), orderedEquals(original));
    });
  }
}
