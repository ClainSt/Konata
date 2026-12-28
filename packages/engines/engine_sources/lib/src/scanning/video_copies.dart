import 'package:konata_contracts/konata_contracts.dart';

/// 已核对作品、分集和来源的旧副本，以副本路径索引原件路径及共同大小。
typedef IndexedVideoCopies = Map<String, ({String original, int size})>;

/// 只折叠同源同目录、原名完全相同、有明确复制后缀且字节数相同的视频。
abstract final class VideoCopies {
  static final _suffix = RegExp(
    r'(?:\s+[(（][1-9]\d{0,2}[)）]|\s+-\s+(?:副本|Copy)(?:\s*\(\d+\))?)(?=\.[^./\\]+$)',
    caseSensitive: false,
  );

  /// 仅提取候选原名，实际折叠还需要核对同源路径和字节数。
  static String? originalPath(String name) {
    // 长路径中的目录年份、组名和参数块不是复制后缀。只检查扩展名前的末尾字符。
    final end = name.lastIndexOf('.');
    if (end < 4) return null;
    final last = name[end - 1];
    if (last == ')' || last == '）') {
      final digit = name.codeUnitAt(end - 2);
      if (digit < 0x30 || digit > 0x39) return null;
    } else if (last != '本' && last != 'y' && last != 'Y') {
      return null;
    }
    final match = _suffix.firstMatch(name);
    if (match == null || !KonataMediaExtensions.isVideoFile(name)) return null;
    return name.replaceRange(match.start, match.end, '');
  }

  /// 未知大小、实际编码组不同、只有带后缀的文件等情形均保留。
  static Set<T> find<T extends Object>(
    Iterable<T> entries, {
    required String Function(T) path,
    required int Function(T) size,
    Object Function(T)? source,
  }) => pairs(entries, path: path, size: size, source: source).keys.toSet();

  /// 保留副本到原件的对应关系，便于重扫时核对原件是否仍在。
  static Map<T, T> pairs<T extends Object>(
    Iterable<T> entries, {
    required String Function(T) path,
    required int Function(T) size,
    Object Function(T)? source,
  }) {
    final candidates = <T, String>{};
    for (final item in entries) {
      if (size(item) <= 0) continue;
      final original = originalPath(path(item));
      if (original != null) candidates[item] = original;
    }
    if (candidates.isEmpty) return <T, T>{};
    final wanted = <String>{};
    for (final first in candidates.values) {
      String? name = first;
      while (name != null && wanted.add(name)) {
        name = originalPath(name);
      }
    }
    final originals = {
      for (final item in entries)
        if (wanted.contains(path(item))) (source?.call(item), path(item)): item,
    };
    final matches = <T, T>{};
    for (final e in candidates.entries) {
      final owner = source?.call(e.key);
      String? name = e.value;
      while (name != null) {
        final original = originals[(owner, name)];
        if (original != null) {
          // 中间一份的大小不符时，不能跳过它去匹配更早的文件。
          if (size(original) == size(e.key)) matches[e.key] = original;
          break;
        }
        name = originalPath(name);
      }
    }
    // 多次复制会叠加后缀。沿已核过大小的对应关系回到原件，结果与目录顺序无关。
    if (matches.length > 1) {
      matches.updateAll((_, original) {
        while (matches.containsKey(original)) {
          original = matches[original]!;
        }
        return original;
      });
    }
    return matches;
  }
}
