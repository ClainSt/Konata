import 'dart:io';
import 'dart:isolate';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

KonataBackupService _service(KonataDatabaseBundle db, {BackgroundSyncSlices? slices}) => KonataBackupService(
  databases: db,
  scopedPrefs: ScopedPrefsStore(db.userState),
  deviceStore: SyncDeviceStore(db.userState.syncMeta),
  backgroundSlices: slices,
);

Future<KonataDatabaseBundle> _open() async {
  final parent = Directory('.dart_tool/restore_worker').absolute..createSync(recursive: true);
  final dir = parent.createTempSync('case_');
  final db = await KonataDatabaseBundle.openFromStorageRoot(PortableStorageRootService(overrideRootPath: dir.path));
  addTearDown(() async {
    await db.close();
    dir.deleteSync(recursive: true);
  });
  return db;
}

List<SyncSliceContributor<Object?>> _interruptMarker(KonataDatabaseBundle db) {
  db.userState.engine.execute(
    'CREATE TEMP TRIGGER fail_marker BEFORE INSERT ON main.konata_pair_applied '
    "BEGIN SELECT RAISE(ABORT,'中断后台持久标记'); END;",
  );
  return const [];
}

void main() {
  test('后台预览不占用宿主刮削快照，预览连接只读', () async {
    final db = await _open();
    final token = db.library.engine.readSnapshotToken;
    expect(token, isNotNull);
    final result = db.runInBackground((worker) async {
      return (
        worker.library.engine.select('PRAGMA query_only').single.values.first,
        worker.userState.engine.select('PRAGMA query_only').single.values.first,
      );
    }, readOnly: true);
    expect(db.library.engine.readSnapshotToken, token);
    expect(await result, (1, 1));
    db.library.works.upsert(const WorkRecord(id: WorkId.trusted('local'), title: '预览后可写'));
  });

  test('独立连接预览不改目录，后台双库提交后宿主收到表通知并可立刻查询', () async {
    final db = await _open();
    final child = await db.runInBackground((_) async => Isolate.current.controlPort);
    expect(child, isNot(Isolate.current.controlPort));
    final source = KonataDatabaseBundle.openInMemory();
    addTearDown(source.close);
    source.library.works.upsert(const WorkRecord(id: WorkId.trusted('test'), title: '后台恢复'));
    final bytes = await _service(source).exportArchiveBytes();
    final service = _service(db);
    final changed = <Set<String>>[];
    final sub = db.library.engine.changeBus.stream.listen(changed.add);
    addTearDown(sub.cancel);
    final preview = await service.previewRestore(bytes);
    expect(preview.totalInserts, 1);
    expect(db.library.works.listVisible(), isEmpty);
    expect(changed, isEmpty);
    final outcome = await service.restoreFromArchiveBytes(bytes);
    await Future<void>.delayed(Duration.zero);
    expect(outcome.totalInserts, 1);
    expect(changed.single, contains('works'));
    expect(db.library.works.listVisible().single.title, '后台恢复');
    expect(db.userState.syncMeta.get(SyncDeviceStore.metaKeyLocalBackupLastAtMs), isNotNull);
    expect(db.isCacheOpen, isFalse);
    await expectLater(service.previewRestore(bytes.sublist(0, 5)), throwsFormatException);
    expect((await service.previewRestore(bytes)).totalInserts, 0);
  });

  test('后台持久决策后标记写入失败时，宿主两个连接都停止提供旧数据', () async {
    final db = await _open();
    final source = KonataDatabaseBundle.openInMemory();
    addTearDown(source.close);
    source.library.works.upsert(const WorkRecord(id: WorkId.trusted('test'), title: '等待恢复'));
    final bytes = await _service(source).exportArchiveBytes();
    await expectLater(_service(db, slices: _interruptMarker).restoreFromArchiveBytes(bytes), throwsStateError);
    expect(() => db.library.works.listVisible(), throwsStateError);
    expect(() => db.userState.syncMeta.get(SyncDeviceStore.metaKeyLocalBackupLastAtMs), throwsStateError);
  });
}
