import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:konata_storage/konata_storage.dart';

/// 订阅即读，扫描期间先合并提交信号再读库，手动编辑和扫描终态立即刷新。
Stream<T> watchSourceCatalog<T>({
  required KonataSqliteEngine engine,
  required Listenable? progress,
  required bool Function() isScanning,
  required Duration interval,
  required FutureOr<T> Function() read,
}) {
  const tables = {WorksSchema.table, MediaVariantsSchema.table};
  if (progress == null) {
    return engine.watchQuery(tables: tables, query: (_) => read()).asyncMap((result) => result);
  }

  late final StreamController<void> signals;
  late final StreamSubscription<Set<String>> subscription;
  Timer? pending;
  var dirty = false;
  var revision = -1;

  void flush() {
    pending?.cancel();
    pending = null;
    if (!dirty) return;
    dirty = false;
    signals.add(null);
    // 第一笔入库立即可见。后续写入只标脏，不重置计时，持续写入也能定期看到最新结果。
    if (isScanning()) pending = Timer(interval, flush);
  }

  void onProgress() {
    if (pending != null && !isScanning()) flush();
  }

  signals = StreamController<void>(
    onListen: () {
      progress.addListener(onProgress);
      subscription = engine.changeBus.stream.listen(
        (changed) {
          if (!changed.any(tables.contains)) return;
          // 同一事件循环内连续提交的作品与文件，首笔查询已覆盖后续排队的通知。
          if (isScanning() && revision == engine.changeBus.revision) return;
          revision = engine.changeBus.revision;
          dirty = true;
          if (pending == null) flush();
        },
        onDone: () {
          pending?.cancel();
          pending = null;
          unawaited(signals.close());
        },
      );
      signals.add(null);
    },
    onCancel: () {
      pending?.cancel();
      progress.removeListener(onProgress);
      return subscription.cancel();
    },
  );
  return signals.stream.asyncMap((_) => engine.readCommittedSnapshot<FutureOr<T>>(read).then<T>((result) => result));
}
