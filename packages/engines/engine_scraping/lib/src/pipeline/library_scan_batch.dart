import 'dart:async';

import 'package:konata_storage/konata_storage.dart';

/// 同一数据库上的扫描共享入库进度。中途打开媒体库也能直接获知批次状态。
final class LibraryScanBatch {
  LibraryScanBatch._();

  static final _batches = Expando<LibraryScanBatch>();

  /// 按主库连接隔离不同媒体库，连接释放后不保留批次。
  factory LibraryScanBatch(KonataDatabaseBundle databases) =>
      _batches[databases.library.engine] ??= LibraryScanBatch._();

  final _updates = StreamController<String?>.broadcast();
  int _running = 0;

  /// 扫描与追更巡检可能在取消交接时短暂重叠。
  bool get active => _running > 0;

  /// 每部提交后发送作品主键，最后一个任务退出时发送空值，提示核对拆分、合并和移除。
  Stream<String?> get updates => _updates.stream;

  /// 失败、取消以及正常结束都须解除批次状态。
  Future<T> run<T>(Future<T> Function(void Function(String) persisted) task) async {
    _running++;
    try {
      return await task(_updates.add);
    } finally {
      if (--_running == 0) _updates.add(null);
    }
  }
}
