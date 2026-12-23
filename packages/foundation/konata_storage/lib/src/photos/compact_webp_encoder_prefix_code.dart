part of 'compact_webp_encoder.dart';

class _LsbBitWriter {
  final BytesBuilder _bytes = BytesBuilder();
  int _acc = 0;
  int _bitPos = 0;

  void writeBits(int value, int bitCount) {
    _acc |= (value & ((1 << bitCount) - 1)) << _bitPos;
    _bitPos += bitCount;
    while (_bitPos >= 8) {
      _bytes.addByte(_acc & 0xFF);
      _acc >>= 8;
      _bitPos -= 8;
    }
  }

  void writeByte(int b) => writeBits(b & 0xFF, 8);

  Uint8List finish() {
    if (_bitPos > 0) {
      _bytes.addByte(_acc);
      _acc = 0;
      _bitPos = 0;
    }
    return _bytes.takeBytes();
  }
}

class _HuffNode {
  _HuffNode(this.freq, this.symbol, [this.left, this.right]);

  final int freq;
  final int symbol;
  final _HuffNode? left;
  final _HuffNode? right;
}

class _PrefixCode {
  _PrefixCode._({
    required this.alphabetSize,
    required this.isSimple,
    required this.simpleSymbols,
    required this.lengths,
    required this.codes,
  });

  final int alphabetSize;
  final bool isSimple;
  final List<int> simpleSymbols;
  final Int32List lengths;
  final Int32List codes;

  factory _PrefixCode.singleSymbol(int symbol, {required int alphabetSize}) {
    final lengths = Int32List(alphabetSize);
    final codes = Int32List(alphabetSize);
    return _PrefixCode._(
      alphabetSize: alphabetSize,
      isSimple: true,
      simpleSymbols: <int>[symbol],
      lengths: lengths,
      codes: codes,
    );
  }

  factory _PrefixCode.fromChannelBytes(Uint8List data, {required int alphabetSize}) {
    final freq = Int32List(alphabetSize);
    for (var i = 0; i < data.length; i++) {
      freq[data[i]]++;
    }
    return _PrefixCode.fromFrequencies(freq, alphabetSize: alphabetSize);
  }

  factory _PrefixCode.fromFrequencies(Int32List freq, {required int alphabetSize, int maxCodeBits = 15}) {
    final active = <int>[];
    for (var i = 0; i < alphabetSize; i++) {
      if (freq[i] > 0) active.add(i);
    }
    if (active.isEmpty) {
      return _PrefixCode.singleSymbol(0, alphabetSize: alphabetSize);
    }
    if (active.length == 1 && active.first < 256) {
      return _PrefixCode.singleSymbol(active.first, alphabetSize: alphabetSize);
    }
    if (active.length == 2 && active[0] < 256 && active[1] < 256) {
      final lengths = Int32List(alphabetSize);
      final codes = Int32List(alphabetSize);
      lengths[active[0]] = 1;
      codes[active[0]] = 0;
      lengths[active[1]] = 1;
      codes[active[1]] = 1;
      return _PrefixCode._(
        alphabetSize: alphabetSize,
        isSimple: true,
        simpleSymbols: <int>[active[0], active[1]],
        lengths: lengths,
        codes: codes,
      );
    }

    final lengths = _buildLengthLimitedHuffman(freq, alphabetSize: alphabetSize, maxBits: maxCodeBits);
    final codes = _assignLsbCanonicalCodes(lengths);
    return _PrefixCode._(
      alphabetSize: alphabetSize,
      isSimple: false,
      simpleSymbols: const <int>[],
      lengths: lengths,
      codes: codes,
    );
  }

  void writeSymbol(_LsbBitWriter writer, int symbol) {
    final len = lengths[symbol];
    if (len <= 0) return;
    writer.writeBits(codes[symbol], len);
  }

  void writeToBitStream(_LsbBitWriter writer) {
    if (isSimple) {
      writer.writeBits(1, 1); // is_simple = 1
      if (simpleSymbols.length == 1) {
        final s0 = simpleSymbols[0];
        writer.writeBits(0, 1); // num_symbols - 1 = 0
        if (s0 <= 1) {
          writer.writeBits(0, 1);
          writer.writeBits(s0, 1);
        } else {
          writer.writeBits(1, 1);
          writer.writeBits(s0, 8);
        }
      } else {
        final s0 = simpleSymbols[0];
        final s1 = simpleSymbols[1];
        writer.writeBits(1, 1); // num_symbols - 1 = 1
        if (s0 <= 1) {
          writer.writeBits(0, 1);
          writer.writeBits(s0, 1);
        } else {
          writer.writeBits(1, 1);
          writer.writeBits(s0, 8);
        }
        writer.writeBits(s1, 8);
      }
      return;
    }

    writer.writeBits(0, 1); // is_simple = 0 (Normal Prefix Code)

    // RLE 压缩码长序列（17 表示连续 0 x3..10, 18 表示连续 0 x11..138, 16 表示重复前值 x3..6）
    final rleTokens = _encodeCodeLengthRle(lengths);
    final clcFreq = Int32List(19);
    for (final t in rleTokens) {
      clcFreq[t.sym]++;
    }

    // 规范要求 CLC 树必须严格完备：若仅有 1 个 CLC 符号（所有码长严格相等），
    // 补入一个占位符号组成完备双节点前缀树（Kraft sum == 1），确保兼容全部 libwebp / Skia 解码器。
    final activeClc = <int>[];
    for (var s = 0; s < 19; s++) {
      if (clcFreq[s] > 0) activeClc.add(s);
    }
    if (activeClc.length == 1) {
      final dummy = activeClc.first == 0 ? 1 : 0;
      clcFreq[dummy] = 1;
      activeClc.add(dummy);
    }
    final clcLengths = _buildLengthLimitedHuffman(clcFreq, alphabetSize: 19, maxBits: 7);
    final clcCodes = _assignLsbCanonicalCodes(clcLengths);

    var numClc = 19;
    while (numClc > 4 && clcLengths[CompactWebpEncoder._codeLengthCodeOrder[numClc - 1]] == 0) {
      numClc--;
    }
    writer.writeBits(numClc - 4, 4);
    for (var i = 0; i < numClc; i++) {
      writer.writeBits(clcLengths[CompactWebpEncoder._codeLengthCodeOrder[i]], 3);
    }

    // use_max_symbol = 0 -> 覆盖全字母表长度
    writer.writeBits(0, 1);

    for (final t in rleTokens) {
      final len = clcLengths[t.sym];
      if (len > 0) {
        writer.writeBits(clcCodes[t.sym], len);
      }
      if (t.extraBits > 0) {
        writer.writeBits(t.extraVal, t.extraBits);
      }
    }
  }

  static List<({int sym, int extraBits, int extraVal})> _encodeCodeLengthRle(Int32List lengths) {
    final out = <({int sym, int extraBits, int extraVal})>[];
    var i = 0;
    final n = lengths.length;
    var prevNonZero = 8;
    while (i < n) {
      final v = lengths[i];
      if (v == 0) {
        var run = 1;
        while (i + run < n && lengths[i + run] == 0 && run < 138) {
          run++;
        }
        if (run >= 11) {
          out.add((sym: 18, extraBits: 7, extraVal: run - 11));
          i += run;
        } else if (run >= 3) {
          out.add((sym: 17, extraBits: 3, extraVal: run - 3));
          i += run;
        } else {
          out.add((sym: 0, extraBits: 0, extraVal: 0));
          i++;
        }
      } else {
        if (i > 0 && lengths[i - 1] == v) {
          var run = 1;
          while (i + run < n && lengths[i + run] == v && run < 6) {
            run++;
          }
          if (run >= 3) {
            out.add((sym: 16, extraBits: 2, extraVal: run - 3));
            i += run;
            continue;
          }
        }
        out.add((sym: v, extraBits: 0, extraVal: 0));
        prevNonZero = v;
        i++;
      }
    }
    // 消除 unused 提示（RFC 中 prevNonZero 初始为 8 用于解析阶段校验）
    if (prevNonZero < 0) return out;
    return out;
  }

  static Int32List _buildLengthLimitedHuffman(Int32List freq, {required int alphabetSize, required int maxBits}) {
    final nodes = <_HuffNode>[];
    for (var s = 0; s < alphabetSize; s++) {
      if (freq[s] > 0) {
        nodes.add(_HuffNode(freq[s], s));
      }
    }
    final lengths = Int32List(alphabetSize);
    if (nodes.isEmpty) {
      lengths[0] = 1;
      return lengths;
    }
    if (nodes.length == 1) {
      lengths[nodes.first.symbol] = 1;
      return lengths;
    }

    // 使用简单双排序合并建树（节点 <= 280，极快且无额外堆结构依赖）
    final queue = List<_HuffNode>.of(nodes);
    while (queue.length > 1) {
      queue.sort((a, b) => a.freq.compareTo(b.freq));
      final left = queue.removeAt(0);
      final right = queue.removeAt(0);
      queue.add(_HuffNode(left.freq + right.freq, -1, left, right));
    }

    void walk(_HuffNode node, int depth) {
      if (node.symbol >= 0) {
        lengths[node.symbol] = depth.clamp(1, maxBits);
        return;
      }
      walk(node.left!, depth + 1);
      walk(node.right!, depth + 1);
    }

    walk(queue.first, 0);

    // 严格保证 Kraft sum == 2^maxBits，防止超限长截断破坏完备性
    final target = 1 << maxBits;
    var kraft = 0;
    final activeSyms = <int>[for (final n in nodes) n.symbol];
    for (final s in activeSyms) {
      kraft += 1 << (maxBits - lengths[s]);
    }

    // 超支（kraft > target）：把较短码拉长（成本减少权重）
    while (kraft > target) {
      activeSyms.sort((a, b) => lengths[a].compareTo(lengths[b]));
      var changed = false;
      for (final s in activeSyms) {
        if (lengths[s] < maxBits) {
          final l = lengths[s];
          kraft -= (1 << (maxBits - l - 1));
          lengths[s] = l + 1;
          changed = true;
          break;
        }
      }
      if (!changed) break;
    }

    // 有富裕（kraft < target）：由大到小精准缩减码长直至严格凑满 2^maxBits
    while (kraft < target) {
      final deficit = target - kraft;
      var bestSym = -1;
      for (final s in activeSyms) {
        final l = lengths[s];
        if (l > 1) {
          final gain = 1 << (maxBits - l);
          if (gain <= deficit) {
            if (bestSym < 0 || lengths[s] > lengths[bestSym]) {
              bestSym = s;
            }
          }
        }
      }
      if (bestSym < 0) break;
      final l = lengths[bestSym];
      kraft += 1 << (maxBits - l);
      lengths[bestSym] = l - 1;
    }

    return lengths;
  }

  static Int32List _assignLsbCanonicalCodes(Int32List lengths) {
    var maxLen = 0;
    for (var i = 0; i < lengths.length; i++) {
      if (lengths[i] > maxLen) maxLen = lengths[i];
    }
    final blCount = Int32List(maxLen + 1);
    for (var i = 0; i < lengths.length; i++) {
      final l = lengths[i];
      if (l > 0) blCount[l]++;
    }
    final nextCode = Int32List(maxLen + 1);
    var code = 0;
    for (var bits = 1; bits <= maxLen; bits++) {
      code = (code + blCount[bits - 1]) << 1;
      nextCode[bits] = code;
    }
    final codes = Int32List(lengths.length);
    for (var i = 0; i < lengths.length; i++) {
      final l = lengths[i];
      if (l > 0) {
        // 将规范码的最高位优先顺序预反转，避免每个像素重复逐位写入。
        var canonical = nextCode[l]++;
        var reversed = 0;
        for (var bit = 0; bit < l; bit++) {
          reversed = (reversed << 1) | (canonical & 1);
          canonical >>= 1;
        }
        codes[i] = reversed;
      }
    }
    return codes;
  }
}
