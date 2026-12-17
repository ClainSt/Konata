part of 'compact_webp_encoder.dart';

/// 对全彩缩略图做可逆预测。只存通道残差与连续重复段，不做调色板量化。
Uint8List _encodeFullColor(Uint8List rgba, int width, int height, {int tolerance = 0}) {
  final count = width * height;
  final words = Uint32List(count);
  var alpha = false;
  final row = width * 4;
  final pixels = tolerance == 0 ? rgba : Uint8List.fromList(rgba);
  for (var i = 0; i < count; i++) {
    final base = i * 4;
    final firstColumn = base % row == 0;
    if (rgba[base + 3] != 255) alpha = true;
    var word = 0;
    var green = 0;
    for (var channel = 0; channel < 4; channel++) {
      final offset = base + channel;
      // 首像素预测为不透明黑色，首行和首列分别使用左侧和上侧。近色预览使用左侧预测，全彩无损使用模式十二。
      final predicted = base < row
          ? (base == 0 ? (channel == 3 ? 255 : 0) : pixels[offset - 4])
          : firstColumn
          ? pixels[offset - row]
          : tolerance > 0
          ? pixels[offset - 4]
          : (pixels[offset - 4] + pixels[offset - row] - pixels[offset - row - 4]).clamp(0, 255);
      if (tolerance > 0 && channel != 3 && (rgba[offset] - predicted).abs() <= tolerance) {
        pixels[offset] = predicted;
      }
      final delta = (pixels[offset] - predicted) & 255;
      if (channel == 1) green = delta;
      word |= delta << (channel * 8);
    }
    // 对残差再做减绿变换，灰阶和彩色边缘可以共用更多零值。
    words[i] = (word & 0xff00ff00) | ((word - green) & 255) | ((((word >>> 16) - green) & 255) << 16);
  }

  final writer = _LsbBitWriter()
    ..writeByte(0x2f)
    ..writeBits((width - 1) | ((height - 1) << 14) | (alpha ? 1 << 28 : 0), 32)
    ..writeBits(1, 1)
    ..writeBits(0, 2)
    ..writeBits(7, 3)
    ..writeBits(0, 1);
  // 预测子图的所有块都使用同一模式，单符号树不需要像素数据。
  _PrefixCode.singleSymbol(tolerance == 0 ? 12 : 1, alphabetSize: 280).writeToBitStream(writer);
  for (final size in const [256, 256, 256, 40]) {
    _PrefixCode.singleSymbol(0, alphabetSize: size).writeToBitStream(writer);
  }
  writer
    ..writeBits(1, 1)
    ..writeBits(2, 2)
    ..writeBits(0, 1)
    ..writeBits(0, 1)
    ..writeBits(0, 1);

  final freq = [Int32List(280), Int32List(256), Int32List(256), Int32List(256), Int32List(40)];
  final runs = Uint16List(count);
  for (var i = 0; i < count;) {
    final limit = math.min(4096, count - i);
    var length = 0;
    var distance = 0;
    for (var d = 0; d < 2; d++) {
      final start = i - (d == 0 ? width : 1);
      if (start < 0 || limit < 4 || words[start] != words[i]) continue;
      var n = 1;
      while (n < limit && words[start + n] == words[i + n]) {
        n++;
      }
      if (n > length) {
        length = n;
        distance = d;
      }
    }
    if (length >= 4) {
      runs[i] = (length << 1) | distance;
      freq[0][256 + CompactWebpEncoder._lengthToPrefixSymbol(length).symbol]++;
      freq[4][distance]++;
      i += length;
    } else {
      final word = words[i++];
      freq[0][(word >>> 8) & 255]++;
      freq[1][word & 255]++;
      freq[2][(word >>> 16) & 255]++;
      freq[3][word >>> 24]++;
    }
  }
  final codes = [for (final f in freq) _PrefixCode.fromFrequencies(f, alphabetSize: f.length)];
  for (final code in codes) {
    code.writeToBitStream(writer);
  }
  for (var i = 0; i < count;) {
    final run = runs[i];
    if (run != 0) {
      final length = run >>> 1;
      final info = CompactWebpEncoder._lengthToPrefixSymbol(length);
      codes[0].writeSymbol(writer, 256 + info.symbol);
      writer.writeBits(info.extraVal, info.extraBits);
      codes[4].writeSymbol(writer, run & 1);
      i += length;
    } else {
      final word = words[i++];
      codes[0].writeSymbol(writer, (word >>> 8) & 255);
      codes[1].writeSymbol(writer, word & 255);
      codes[2].writeSymbol(writer, (word >>> 16) & 255);
      codes[3].writeSymbol(writer, word >>> 24);
    }
  }
  return CompactWebpEncoder._wrapRiffVp8l(writer.finish());
}
