import 'dart:io';
import 'dart:typed_data';

import 'package:konata_contracts/konata_contracts.dart';

/// 纯领域中文拼音首字母与全拼分桶自然排序器（零外部依赖，覆盖全部 20902 个标准简繁汉字）。
///
/// 采用按需解压的 20.9 KB 扁平 `Uint8List` 查找表（编码规则：`首字母序号 * 11 + 桶内拼音序`），
/// 实现 `O(1)` 单字拼音首字母与全拼相对序定位，并融合自然数字排序（如 `2 < 10`），
/// 遵循简体中文文件浏览器的标准分组顺序：符号 -> 自然数字 -> 英文字母 -> 中文拼音 -> 其他文字。
abstract final class ChinesePinyinCollator {
  static const int _cjkStart = 0x4E00;
  static const int _cjkEnd = 0x9FA5;
  static const int _subBuckets = 11;
  static const String _initials = 'abcdefghjklmnopqrstwxyz';

  static const _assetPath = 'assets/data/pinyin.bin.gz';
  static AssetDataLoaderPort? _loader;
  static Uint8List? _loadedRanks;
  static Future<Uint8List?>? _pending;

  /// 配置媒体库按需读入的宿主资产。
  static void configure(AssetDataLoaderPort? loader) {
    if (identical(_loader, loader)) return;
    release();
    _loader = loader;
  }

  /// 汉字排序表是否已解码。
  static bool get isLoaded => _loadedRanks != null;

  /// 判断标题或发行组是否包含需要拼音表排序的汉字。
  static bool needsTable(String value) =>
      value.codeUnits.any((unit) => unit >= _cjkStart && unit <= _cjkEnd);

  /// 在有汉字排序需求时异步读取排序表。
  static Future<void> prepare() async {
    if (isLoaded || _loader == null) return;
    final pending = _pending ??= _readBundled();
    try {
      final ranks = await pending;
      if (identical(_pending, pending)) _loadedRanks = ranks;
    } finally {
      if (identical(_pending, pending)) _pending = null;
    }
  }

  /// 释放排序表。
  static void release() {
    _pending = null;
    _loadedRanks = null;
  }

  static Future<Uint8List?> _readBundled() async {
    final compressed = await _loader?.loadBytes(_assetPath);
    return compressed == null ? null : _decode(compressed);
  }

  static Uint8List _decode(Uint8List compressed) {
    final ranks = gzip.decode(compressed);
    if (ranks.length != _cjkEnd - _cjkStart + 1) {
      throw const FormatException('拼音词表长度不一致');
    }
    return Uint8List.fromList(ranks).asUnmodifiableView();
  }

  /// 查询单个汉字（`U+4E00..U+9FA5`）对应的汉语拼音首字母（`a..z`），非汉字返回 `null`。
  static String? pinyinInitialOfRune(int rune) {
    final rank = pinyinRankOfRune(rune);
    if (rank < 0) return null;
    final initialIdx = rank ~/ _subBuckets;
    if (initialIdx < 0 || initialIdx >= _initials.length) return null;
    return _initials[initialIdx];
  }

  /// 查询单个汉字对应的拼音压缩排序键（`0..252`，同首字母内亦按全拼有序），非汉字返回 `-1`。
  static int pinyinRankOfRune(int rune) {
    if (rune < _cjkStart || rune > _cjkEnd) return -1;
    return _loadedRanks?[rune - _cjkStart] ?? -1;
  }

  /// 按「符号 -> 自然数字 -> 忽略大小写英文字母 -> 中文拼音首字母及全拼序 -> 其他字符」比较两个名称。
  static int compareNames(String a, String b) {
    if (a == b) return 0;
    final left = a.trim();
    final right = b.trim();
    var i = 0;
    while (i < left.length && i < right.length) {
      final ca = left.codeUnitAt(i);
      final cb = right.codeUnitAt(i);
      if (_isAsciiDigit(ca) && _isAsciiDigit(cb)) {
        var startA = i;
        var startB = i;
        while (startA < left.length && left.codeUnitAt(startA) == 0x30) {
          startA++;
        }
        while (startB < right.length && right.codeUnitAt(startB) == 0x30) {
          startB++;
        }
        // 位数优先于首个差值。逐位同步前进，不把长数字转成整数。
        var k = 0;
        var diff = 0;
        while (startA + k < left.length && startB + k < right.length) {
          final da = left.codeUnitAt(startA + k);
          final db = right.codeUnitAt(startB + k);
          if (!_isAsciiDigit(da) || !_isAsciiDigit(db)) break;
          if (diff == 0) diff = da - db;
          k++;
        }
        if (startA + k < left.length &&
            _isAsciiDigit(left.codeUnitAt(startA + k))) {
          return 1;
        }
        if (startB + k < right.length &&
            _isAsciiDigit(right.codeUnitAt(startB + k))) {
          return -1;
        }
        if (diff != 0) return diff;
        // 数值相同时前导零少的排在前面，长度也相同才可共用下一位置。
        if (startA != startB) return startA.compareTo(startB);
        i = startA + k;
        continue;
      }
      if (ca != cb) {
        // 汉字直接比较拼音序号，同一分桶仍按后文决定顺序。
        if (_isCjk(ca) && _isCjk(cb)) {
          final aRank = _cjkWeight(ca);
          final bRank = _cjkWeight(cb);
          if (aRank != bRank) return aRank.compareTo(bRank);
        } else {
          final ka = _charGroupAndWeight(ca);
          final kb = _charGroupAndWeight(cb);
          if (ka != kb) return ka.compareTo(kb);
        }
      }
      i++;
    }
    if (left.length != right.length) return left.length.compareTo(right.length);

    // 同拼音桶或仅大小写不同的条目以原始码位作稳定兜底，保证严格弱序。
    final byCode = left.compareTo(right);
    return byCode != 0 ? byCode : a.compareTo(b);
  }

  static bool _isAsciiDigit(int cu) => cu >= 0x30 && cu <= 0x39;

  static bool _isCjk(int cu) => cu >= _cjkStart && cu <= _cjkEnd;

  // 独立运行未提供词表时按码位稳定排序。
  static int _cjkWeight(int cu) => _loadedRanks?[cu - _cjkStart] ?? cu;

  /// 将单码元编码为 `(分组 << 20) | 组内权重`：0 符号，1 数字，2 英文，3 中文拼音，4 其他。
  static int _charGroupAndWeight(int cu) {
    if (_isAsciiDigit(cu)) {
      return (1 << 20) | cu;
    }
    if (cu >= 0x41 && cu <= 0x5A) {
      return (2 << 20) | (cu + 0x20);
    }
    if (cu >= 0x61 && cu <= 0x7A) {
      return (2 << 20) | cu;
    }
    if (_isCjk(cu)) return (3 << 20) | _cjkWeight(cu);
    if (cu < 0x80) {
      return cu;
    }
    return (4 << 20) | cu;
  }
}
