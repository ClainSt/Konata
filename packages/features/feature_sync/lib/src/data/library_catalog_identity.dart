import 'package:konata_contracts/konata_contracts.dart';

import 'library_catalog_sync_models.dart';

/// 只在两份快照之间寻找唯一对应，不把本轮刚导入的记录拿来匹配同一端的下一行。
/// 当一端同时保留已删除与有效记录时，只允许有效记录通过别名对齐。
Map<String, T> catalogAliases<T extends Object, K extends Object>({
  required List<T> local,
  required List<T> remote,
  required String Function(T) id,
  required bool Function(T) deleted,
  required K? Function(T) key,
  K? Function(T)? remoteKey,
}) {
  if (local.isEmpty || remote.isEmpty) return {};
  final multiple = <K>{};
  final ambiguous = <K>{};
  Map<K, T> index(List<T> rows, K? Function(T) keyOf) {
    final result = <K, T>{};
    for (final row in rows) {
      final k = keyOf(row);
      if (k == null || k == '') continue;
      final old = result[k];
      if (old != null) {
        multiple.add(k);
        if (deleted(row)) continue;
        if (!deleted(old)) ambiguous.add(k);
      }
      result[k] = row;
    }
    return result;
  }

  final byLocal = index(local, key);
  final byRemote = index(remote, remoteKey ?? key);
  final reserved = {for (final row in remote) id(row)};
  final aliases = <String, T>{};
  for (final entry in byRemote.entries) {
    final k = entry.key;
    final target = byLocal[k];
    if (target == null ||
        ambiguous.contains(k) ||
        reserved.contains(id(target))) {
      continue;
    }
    if (multiple.contains(k) && (deleted(target) || deleted(entry.value))) {
      continue;
    }
    aliases[id(entry.value)] = target;
  }
  return aliases;
}

/// 按媒体源处理路径大小写，避免把远端与安卓的两个真实文件挤到同一个路径。
final class CatalogVariantPaths {
  CatalogVariantPaths(Iterable<SyncLibrarySourceItem> sources)
    : _paths = MediaSourcePathKeys(
        sources.map((source) => (source.id, source.kind, source.location)),
      );

  final MediaSourcePathKeys _paths;

  (String, String) key(
    SyncLibraryVariantItem variant, [
    String? mappedSourceId,
  ]) {
    final source = mappedSourceId ?? variant.sourceId;
    final path = variant.normalizedRelativePath;
    return _paths.key(source, path);
  }
}
