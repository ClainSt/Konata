import 'dart:convert';
import 'dart:typed_data';

/// 仅处理当前事务内由 SQLite 会话直接生成的完整变化集。持久决策仍由行镜像重放。
/// 参照 SQLite 源码 ext/session/sqlite3session.c 的变化集格式，直接读取主键，
/// 避免跨原生调用持有变化集游标，也不为无关列创建值对象。
final class SessionChangeKeys {
  SessionChangeKeys._(this._bytes);

  final Uint8List _bytes;
  int _offset = 0;

  /// 只接受经过真实表结构校验的单列文本主键。遇到未知格式时终止整个事务。
  static Set<({String table, String key})> read(
    Uint8List bytes,
    Map<String, ({int columns, int primary})> tables,
  ) => SessionChangeKeys._(bytes)._read(tables);

  static const _header = 0x54;
  static const _insert = 0x12;
  static const _update = 0x17;
  static const _delete = 0x09;
  static const _text = 3;

  Set<({String table, String key})> _read(
    Map<String, ({int columns, int primary})> tables,
  ) {
    final keys = <({String table, String key})>{};
    while (_offset < _bytes.length) {
      if (_byte() != _header) throw StateError('双库事务变化集表头无效');
      final count = _length();
      final flags = _offset;
      _skip(count);
      final end = _bytes.indexOf(0, _offset);
      if (end < 0) throw StateError('双库事务变化集表名缺少结束符');
      final name = utf8.decode(Uint8List.sublistView(_bytes, _offset, end));
      _offset = end + 1;
      final table = tables[name];
      if (table == null) throw StateError('双库事务修改了不支持的用户状态表');
      if (count != table.columns ||
          table.primary < 0 ||
          table.primary >= count) {
        throw StateError('双库事务变化集列数与实际表结构不符');
      }
      for (var i = 0; i < count; i++) {
        if (_bytes[flags + i] != (i == table.primary ? 1 : 0)) {
          throw StateError('双库事务变化集主键与实际表结构不符');
        }
      }

      while (_offset < _bytes.length && _bytes[_offset] != _header) {
        final op = _byte();
        if ((op != _insert && op != _update && op != _delete) || _byte() > 1) {
          throw StateError('双库事务变化集操作无效');
        }
        // 新增取新行，删除和更新取旧行。更新时还需完整消费新行。
        final key = _record(count, table.primary, update: op == _update);
        if (key == null || !keys.add((table: name, key: key))) {
          throw StateError('无法唯一定位用户状态变化集记录');
        }
        if (op == _update) {
          _record(count, table.primary, update: true, after: true);
        }
      }
    }
    return keys;
  }

  String? _record(
    int count,
    int primary, {
    required bool update,
    bool after = false,
  }) {
    String? key;
    for (var i = 0; i < count; i++) {
      final type = _byte();
      if (i == primary && type != (after ? 0 : _text)) {
        throw StateError('变化集缺少可靠的文本主键');
      }
      switch (type) {
        case 0:
          if (!update) throw StateError('非更新操作含未定义列');
        case 1 || 2:
          _skip(8);
        case _text || 4:
          final length = _length();
          final start = _offset;
          _skip(length);
          if (i == primary) {
            key = utf8.decode(Uint8List.sublistView(_bytes, start, _offset));
          }
        case 5:
          break;
        default:
          throw StateError('变化集字段类型无效');
      }
    }
    return key;
  }

  int _byte() {
    if (_offset >= _bytes.length) throw StateError('变化集提前结束');
    return _bytes[_offset++];
  }

  void _skip(int length) {
    if (length > _bytes.length - _offset) throw StateError('变化集字段越界');
    _offset += length;
  }

  // SQLite 按高位组在前的顺序编码长度，列数和字段字节数均受原生有符号整型限制。
  int _length() {
    var value = 0;
    for (var i = 0; i < 5; i++) {
      final byte = _byte();
      value = (value << 7) | (byte & 0x7f);
      if (byte < 0x80 && value <= 0x7fffffff) return value;
    }
    throw StateError('变化集长度编码无效');
  }
}
