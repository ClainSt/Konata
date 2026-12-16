/// 从表结构常量生成写入语句，键列排在数据列之前，所有记录值均通过占位符绑定。
/// 每个表只在第一次写入时创建语句，单条写入、批量写入和跨库事务使用同一列顺序。
String buildUpsertSql(String table, {required List<String> keys, required List<String> fields}) {
  assert(keys.isNotEmpty && fields.isNotEmpty);
  final columns = [...keys, ...fields];
  final slots = List.filled(columns.length, '?').join(', ');
  final updates = fields.map((column) => '$column = excluded.$column').join(', ');
  return 'INSERT INTO $table (${columns.join(', ')}) VALUES ($slots) '
      'ON CONFLICT(${keys.join(', ')}) DO UPDATE SET $updates;';
}
