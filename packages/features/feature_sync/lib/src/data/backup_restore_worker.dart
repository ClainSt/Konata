part of 'konata_backup_service.dart';

/// 扩展切片在后台连接上的构造器，须为不捕获宿主状态的函数。
typedef BackgroundSyncSlices = List<SyncSliceContributor<Object?>> Function(KonataDatabaseBundle db);

typedef _RestoreOperation<T> =
    Future<T> Function(KonataBackupService service, Uint8List data, KonataRestoreMode mode, Set<String>? selected);

Future<T> _runRestoreTask<T>(
  KonataBackupService service,
  Uint8List bytes,
  KonataRestoreMode mode,
  Set<String>? selected,
  _RestoreOperation<T> operation, {
  bool preview = false,
}) async {
  if (bytes.length > KonataBackupService.maxArchiveBytes) {
    throw const FormatException('备份文件超过 32 MiB 安全上限');
  }
  // 旧备份的分轨清单必须在宿主通过已认证的媒体源读取，后台只接收核验结果。
  final read = service.readLegacyCue;
  final requests = read == null ? null : ReceivePort();
  requests?.listen((message) async {
    final (id, reply) = message as (String, SendPort);
    try {
      reply.send(await read!(id));
    } catch (_) {
      reply.send(null);
    }
  });
  try {
    final task = _RestoreTask(
      TransferableTypedData.fromList([bytes]),
      mode,
      selected == null ? null : Set.of(selected),
      service._nowMs(),
      service.backgroundSlices,
      [for (final slice in service.registeredSlices) slice.sliceId],
      service.legacyPreferenceMigrations,
      requests?.sendPort,
      operation,
    );
    // 初次预览的设备标识由宿主创建，后台只读两库。
    if (preview) service._deviceStore.getOrCreateDeviceId();
    return await service._databases.runInBackground(task.run, readOnly: preview);
  } finally {
    requests?.close();
  }
}

/// 仅向后台发送压缩字节和恢复参数，解压、完整性校验、规划和落库留在同一隔离区。
final class _RestoreTask<T> {
  const _RestoreTask(
    this.bytes,
    this.mode,
    this.selected,
    this.now,
    this.extras,
    this.ids,
    this.migrations,
    this.cuePort,
    this.operation,
  );

  final TransferableTypedData bytes;
  final KonataRestoreMode mode;
  final Set<String>? selected;
  final int now;
  final BackgroundSyncSlices? extras;
  final List<String> ids;
  final List<LegacyPreferenceMigrationContribution> migrations;
  final SendPort? cuePort;
  final _RestoreOperation<T> operation;

  Future<List<LegacyCueTrack>?> _readCue(String id) async {
    final response = ReceivePort();
    try {
      cuePort!.send((id, response.sendPort));
      final tracks = await response.first.timeout(const Duration(seconds: 30), onTimeout: () => null);
      return tracks as List<LegacyCueTrack>?;
    } finally {
      response.close();
    }
  }

  Future<T> run(KonataDatabaseBundle db) {
    int clock() => now;
    final service = KonataBackupService(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState, nowMs: clock),
      deviceStore: SyncDeviceStore(db.userState.syncMeta, nowMs: clock),
      extraSlices: extras?.call(db) ?? const [],
      nowMs: clock,
      readLegacyCue: cuePort == null ? null : _readCue,
      legacyPreferenceMigrations: migrations,
    );
    final slices = service.registeredSlices;
    if (ids.length != slices.length || ids.asMap().entries.any((e) => slices[e.key].sliceId != e.value)) {
      throw StateError('后台恢复切片与当前注册列表不一致');
    }
    return operation(service, bytes.materialize().asUint8List(), mode, selected);
  }

  static Future<KonataBackupPreviewReport> preview(
    KonataBackupService service,
    Uint8List bytes,
    KonataRestoreMode mode,
    Set<String>? selected,
  ) => service._preview(bytes, mode, selected);

  static Future<(KonataSyncOutcome, int)> restore(
    KonataBackupService service,
    Uint8List bytes,
    KonataRestoreMode mode,
    Set<String>? selected,
  ) => service._restore(bytes, mode, selected);
}
