import 'package:sqlite3/sqlite3.dart';

import 'konata_sqlite_engine.dart';

/// 先在整个请求内去重，再分批绑定，避免重复计数并兼容较低的参数数量上限。
final class SqlIdBatch {
  SqlIdBatch._(this.values);

  /// 本批绑定的主键值。
  final List<String> values;

  /// 用于集合查询的参数占位符，主键内容不进入查询文本。
  String get placeholders => List.filled(values.length, '?').join(',');

  /// 空输入不会生成查询。
  static Iterable<SqlIdBatch> split(Iterable<String> ids) sync* {
    const size = 500;
    final unique = ids.toSet().toList(growable: false);
    for (var i = 0; i < unique.length; i += size) {
      yield SqlIdBatch._(unique.sublist(i, (i + size).clamp(0, unique.length)));
    }
  }

  /// 表名与列名仅取自库内结构常量，缺失或被过滤的行不进入结果。
  static Map<K, V> findByIds<K, V>(
    KonataSqliteEngine engine,
    Iterable<String> ids, {
    required String table,
    required String idColumn,
    required String deletedColumn,
    required bool includeDeleted,
    required V Function(Row) decode,
    required K Function(V) key,
  }) {
    final result = <K, V>{};
    final active = includeDeleted ? '' : ' AND $deletedColumn IS NULL';
    for (final batch in split(ids)) {
      final rows = engine.select(
        'SELECT * FROM $table WHERE $idColumn IN (${batch.placeholders})$active;',
        batch.values,
      );
      for (final row in rows) {
        final record = decode(row);
        result[key(record)] = record;
      }
    }
    return result;
  }
}
