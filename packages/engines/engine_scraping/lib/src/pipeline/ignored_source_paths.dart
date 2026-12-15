import 'package:konata_contracts/konata_contracts.dart';

import '../models/media_source.dart';

/// 媒体源内相对路径规则。按整段从文件回溯至父目录，避免相似前缀误命中。
final class IgnoredSourcePaths {
  IgnoredSourcePaths(MediaSource source, Iterable<String> paths)
    : _source = source,
      _inputs = List.unmodifiable(paths),
      _keys = MediaSourcePathKeys([(source.id, source.kind, source.location)]) {
    for (final path in _inputs) {
      final key = _key(path);
      if (key.isNotEmpty) _paths.add(key);
    }
  }

  final List<String> _inputs;

  /// 在事务内核对规则的实际内容，只在列表变化时重新规范化和构造路径索引。
  IgnoredSourcePaths recheck(MediaSource source, List<String> paths) {
    if (_source.hasSameConnection(source) && paths.length == _inputs.length) {
      var i = 0;
      while (i < paths.length && paths[i] == _inputs[i]) {
        i++;
      }
      if (i == paths.length) return this;
    }
    return IgnoredSourcePaths(source, paths);
  }

  final MediaSource _source;
  final MediaSourcePathKeys _keys;
  final _paths = <String>{};
  static final _slashes = RegExp(r'[\\/]+');
  static final _edges = RegExp(r'^/+|/+$');

  bool get isEmpty => _paths.isEmpty;
  List<String> get sortedKeys => _paths.toList()..sort();
  static String normalize(String path) =>
      path.trim().replaceAll(_slashes, '/').replaceAll(_edges, '');
  String _key(String path) => _keys.key(_source.id, normalize(path)).$2;

  bool contains(String path) {
    if (_paths.isEmpty) return false;
    var key = _key(path);
    while (key.isNotEmpty) {
      if (_paths.contains(key)) return true;
      final slash = key.lastIndexOf('/');
      if (slash < 0) break;
      key = key.substring(0, slash);
    }
    return false;
  }

  /// 独占目录仍按目录忽略。源根目录和存在同级或下级其他作品时，按实际移走的文件忽略。
  static Iterable<String> forRemoval(
    MediaSource source,
    Iterable<String> moving,
    Iterable<String> remaining,
  ) {
    final selected = IgnoredSourcePaths(source, const []);
    final paths = <String, String>{};
    final parents = <String>{};
    for (final raw in moving) {
      final path = normalize(raw);
      if (path.isEmpty) continue;
      final key = selected._key(path);
      paths[key] = path;
      final end = key.lastIndexOf('/');
      if (end > 0) parents.add(key.substring(0, end));
    }
    for (final raw in remaining) {
      var key = selected._key(raw);
      paths.remove(key);
      while (parents.isNotEmpty) {
        final end = key.lastIndexOf('/');
        if (end < 0) break;
        key = key.substring(0, end);
        parents.remove(key);
      }
    }
    final ignored = <String, String>{};
    for (final item in paths.entries) {
      final end = item.key.lastIndexOf('/');
      if (end > 0 && parents.contains(item.key.substring(0, end))) {
        ignored[item.key.substring(0, end)] = item.value.substring(
          0,
          item.value.lastIndexOf('/'),
        );
      } else {
        ignored[item.key] = item.value;
      }
    }
    return ignored.values;
  }
}
