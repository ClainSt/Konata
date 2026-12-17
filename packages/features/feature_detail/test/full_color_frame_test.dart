import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/src/data/detail_frame_commit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/detail_test_fixtures.dart';

Future<Uint8List> _decode(Uint8List bytes, int width, int height) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  try {
    expect((image.width, image.height), (width, height));
    return Uint8List.sublistView((await image.toByteData())!);
  } finally {
    image.dispose();
    codec.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final (w, h) in [(1, 1), (1, 31), (39, 1), (321, 179), (640, 360)]) {
    test('无损全彩帧经原生解码逐像素一致，包含渐变、细线、纯色和噪声 $w×$h', () async {
      final raw = Uint8List(w * h * 4);
      final random = Random(42);
      for (var i = 0; i < w * h; i++) {
        final x = i % w;
        final y = i ~/ w;
        raw[i * 4] = y < 100 ? x : random.nextInt(256);
        raw[i * 4 + 1] = y;
        raw[i * 4 + 2] = x == y ? 255 : (x + y) ~/ 3;
        raw[i * 4 + 3] = 255;
      }
      final bytes = CompactWebpEncoder.encodeLossless(rgba: raw, width: w, height: h);
      expect(await _decode(bytes, w, h), raw);
    });
  }

  test('新旧格式采用相同的文件身份校验，截断的全彩帧不被当成完整缓存', () async {
    final h = await DetailTestHarness.create();
    final webp = CompactWebpEncoder.encodeLossless(
      rgba: Uint8List(80 * 60 * 4)..fillRange(0, 80 * 60 * 4, 255),
      width: 80,
      height: 60,
    );
    for (final bytes in [webp, kMinimalValidPngBytes]) {
      final file = await h.photosStorage.saveVideoFrame(
        workId: 'item',
        cacheKey: 'video',
        bytes: bytes,
        backdrop: false,
      );
      expect(file.path.endsWith(bytes == webp ? '.webp' : '.png'), isTrue);
      expect(VideoFrameSamplePlan.isAutoExtractedStillPath(file.path), isTrue);
      expect(isReadableVideoFrame(file), isTrue);
      final handle = file.openSync(mode: FileMode.append);
      handle.truncateSync(bytes.length - 1);
      handle.closeSync();
      expect(isReadableVideoFrame(file), isFalse);
    }
  });
}
