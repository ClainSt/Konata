import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart' show ImageHeaderParser;

/// 在手动重选时判断两张缩略图的构图是否一致，不推断来源或版权归属。
abstract final class ArtworkVisualMatch {
  /// 允许局部标题遮挡，低于此值时保留参考图。
  static const double minimumScore = 0.82;
  static const _side = 64;
  static const _block = 8;

  /// 并行读取少量候选，单张损坏不影响其他图片，分数相同时保留原排序。
  static Future<String?> findVariant(
    String primary,
    List<String> candidates,
    Future<Uint8List> Function(String path) load,
  ) async {
    if (candidates.isEmpty) return null;
    Future<Uint8List?> read(String path) async {
      try {
        return await load(path).timeout(const Duration(seconds: 3));
      } catch (_) {
        return null;
      }
    }

    final bytes = await Future.wait([read(primary), ...candidates.map(read)]);
    final reference = bytes.first;
    if (reference == null) return null;
    String? best;
    var highest = minimumScore;
    for (var i = 0; i < candidates.length; i++) {
      final data = bytes[i + 1];
      if (data == null) continue;
      final score = await compare(reference, data);
      if (score != null && score >= minimumScore && (best == null || score > highest)) {
        highest = score;
        best = candidates[i];
      }
    }
    return best;
  }

  /// 分数越接近 1 越相似。损坏、透明或纹理不足的图无法判断，返回空值。
  static Future<double?> compare(Uint8List reference, Uint8List candidate) async {
    final a = ImageHeaderParser.parseDimensions(reference);
    final b = ImageHeaderParser.parseDimensions(candidate);
    if (a == null || b == null || a.width < 32 || a.height < 32 || b.width < 32 || b.height < 32) return null;
    final x = a.width * b.height;
    final y = a.height * b.width;
    if ((x - y).abs() > math.max(x, y) * 0.06) return 0;
    final first = await _pixels(reference);
    if (first == null) return null;
    final second = await _pixels(candidate);
    return second == null ? null : _score(first, second);
  }

  static Future<Uint8List?> _pixels(Uint8List bytes) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(bytes, targetWidth: _side, targetHeight: _side);
      image = (await codec.getNextFrame()).image;
      if (image.width != _side || image.height != _side) return null;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      return data == null ? null : Uint8List.sublistView(data);
    } catch (_) {
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  static double? _score(Uint8List a, Uint8List b) {
    const area = _block * _block;
    final quadrants = List<double>.filled(4, 0);
    var texturedA = 0, texturedB = 0, transparent = 0;
    for (var y = 0; y < _side; y += _block) {
      for (var x = 0; x < _side; x += _block) {
        var sumA = 0, sumB = 0, aa = 0, bb = 0, ab = 0, colorError = 0;
        for (var row = y; row < y + _block; row++) {
          for (var col = x; col < x + _block; col++) {
            final i = (row * _side + col) * 4;
            if (a[i + 3] < 224 || b[i + 3] < 224) transparent++;
            // 忽略缩小和压缩造成的微小色差，限制少量高对比标题对整个分区的影响。
            final delta = (a[i] - b[i]).abs() + (a[i + 1] - b[i + 1]).abs() + (a[i + 2] - b[i + 2]).abs();
            colorError += (delta - 9).clamp(0, 150);
            final u = (77 * a[i] + 150 * a[i + 1] + 29 * a[i + 2]) >> 8;
            final v = (77 * b[i] + 150 * b[i + 1] + 29 * b[i + 2]) >> 8;
            sumA += u;
            sumB += v;
            aa += u * u;
            bb += v * v;
            ab += u * v;
          }
        }
        // 用局部方差识别有效纹理，用归一化协方差排除同色调但轮廓不同的图片。
        final varianceA = (aa - sumA * sumA / area) / area;
        final varianceB = (bb - sumB * sumB / area) / area;
        final covariance = (ab - sumA * sumB / area) / area;
        if (varianceA >= 144) texturedA++;
        if (varianceB >= 144) texturedB++;
        final structure = ((2 * covariance + 100) / (varianceA + varianceB + 100)).clamp(0.0, 1.0);
        final color = 1 - colorError / (area * 150);
        quadrants[(y < _side ~/ 2 ? 0 : 2) + (x < _side ~/ 2 ? 0 : 1)] += 0.6 * color + 0.4 * structure;
      }
    }
    if (texturedA < 8 || texturedB < 8 || transparent > _side * _side ~/ 20) return null;
    // 一个象限被换成另一幅画时，其余三块的相同背景不能盖过局部差异。
    const blocks = _side * _side ~/ area;
    final mean = quadrants.reduce((a, b) => a + b) / blocks;
    final weakest = quadrants.reduce(math.min) / (blocks ~/ 4);
    return (0.75 * mean + 0.25 * weakest).clamp(0.0, 1.0);
  }
}
