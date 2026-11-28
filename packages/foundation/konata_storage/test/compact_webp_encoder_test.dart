import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  // 使用旧编码器生成的固定摘要，覆盖单色、复杂前缀码、量化重试及透明度。
  const cases = [
    (
      1,
      1,
      0,
      32768,
      '6f0d47c390d41c88a142c9a03ff000f0cd74bf5fd70978275e17c52e119ea4af',
    ),
    (
      4,
      4,
      0,
      32768,
      '3b94288f9a9e65de6d2da30cba7c5831ac6c5468ed556acb4d26771c58033f88',
    ),
    (
      31,
      17,
      1,
      32768,
      '04420288ec29ec46f1a8ea303ef740b5258fe7b590098d41df2ab2bf4144fb58',
    ),
    (
      31,
      17,
      1,
      100,
      '85234156b545d92303e99b811dc45835143d52ede3ca206ad0e75884d88eaf86',
    ),
    (
      360,
      240,
      2,
      32768,
      '7fac7ce5bb6367946c8c347fd68b4c117b4f1f8d0f0a94be3d7d07c7577149ab',
    ),
    (
      360,
      240,
      3,
      32768,
      'd01930d8f4a47e4e52078726f79ebe08311b49fb97bfda6614d2a18640733926',
    ),
  ];
  for (final (w, h, mode, budget, digest) in cases) {
    test('WebP 兼容字节流 $w×$h/$mode/$budget', () {
      final rgba = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final i = (y * w + x) * 4;
          rgba[i] = (mode == 0 ? 32 : x * 17 + y * 11) & 255;
          rgba[i + 1] = (mode == 0 ? 128 : x * 7 + y * 23) & 255;
          rgba[i + 2] = (mode == 0 ? 224 : x * 31 + y * 3) & 255;
          rgba[i + 3] = mode == 3 ? (x * 3 + y * 5) & 255 : 255;
        }
      }
      final encoded = CompactWebpEncoder.encodeRgba(
        rgba: rgba,
        width: w,
        height: h,
        maxBytesTarget: budget,
      );
      expect(sha256.convert(encoded).toString(), digest);
    });
  }
}
