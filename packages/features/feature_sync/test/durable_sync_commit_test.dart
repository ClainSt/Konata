import 'dart:convert';
import 'dart:io';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

Map<String, Object?> _encode(Map<String, Object?> value) => value;
Map<String, Object?> _decode(Map<String, Object?> value, int _) => value;

void main() {
  test('本地备份成功标记失败时整份回滚，持久决策后失败由文件库启动恢复', () async {
    final parent = Directory('.dart_tool/durable_backup_fixture').absolute;
    parent.createSync(recursive: true);
    final root = parent.createTempSync('case_');
    final paths = PortableStorageRootService(overrideRootPath: root.path);
    final source = KonataDatabaseBundle.openInMemory();
    var target = await KonataDatabaseBundle.openFromStorageRoot(paths);
    final bus = InMemoryDomainEventBus();
    addTearDown(() async {
      await bus.dispose();
      await target.close();
      await source.close();
      root.deleteSync(recursive: true);
    });
    const appearance = TypedPrefsSlice<Map<String, Object?>>(
      namespace: 'appearance',
      schemaVersion: 1,
      syncPolicy: SyncPolicy.portable,
      defaultValue: <String, Object?>{},
      encode: _encode,
      decode: _decode,
    );
    final sourcePrefs = ScopedPrefsStore(source.userState);
    sourcePrefs.write(appearance, {
      'themeMode': 'dark',
    }, sourceDeviceId: 'fixture_source');
    source.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('fixture'), title: '恢复作品'),
    );
    final archive = await KonataBackupService(
      databases: source,
      scopedPrefs: sourcePrefs,
      deviceStore: SyncDeviceStore(source.userState.syncMeta),
    ).exportArchiveBytes();

    KonataBackupService service() => KonataBackupService(
      databases: target,
      scopedPrefs: ScopedPrefsStore(target.userState),
      deviceStore: SyncDeviceStore(target.userState.syncMeta),
      eventBus: bus,
      nowMs: () => 12345,
    );

    final events = <DomainEvent>[];
    final sub = bus.stream.listen(events.add);
    addTearDown(sub.cancel);
    target.userState.engine.execute(
      "CREATE TRIGGER fail_backup_meta BEFORE INSERT ON sync_meta "
      "WHEN NEW.meta_key='local_backup_last_at_ms' "
      "BEGIN SELECT RAISE(ABORT,'fixture metadata failure'); END;",
    );
    await expectLater(
      service().restoreFromArchiveBytes(archive),
      throwsA(
        predicate<Object>(
          (e) => e.toString().contains('fixture metadata failure'),
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(target.library.works.listVisible(), isEmpty);
    expect(ScopedPrefsStore(target.userState).read(appearance), isEmpty);
    expect(
      target.userState.syncMeta.get(SyncDeviceStore.metaKeyLocalBackupLastAtMs),
      isNull,
    );
    expect(events.whereType<SyncCompletedEvent>(), isEmpty);
    target.userState.engine.execute('DROP TRIGGER fail_backup_meta;');

    // 只让提交决策之后的应用标记写入失败；临时触发器不会随文件库重开而保留。
    target.userState.engine.execute(
      'CREATE TEMP TRIGGER fail_marker BEFORE INSERT ON main.konata_pair_applied '
      "BEGIN SELECT RAISE(ABORT,'fixture marker failure'); END;",
    );
    await expectLater(
      service().restoreFromArchiveBytes(archive),
      throwsStateError,
    );
    expect(() => target.library.works.listVisible(), throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<SyncCompletedEvent>(), isEmpty);
    await target.close();
    target = await KonataDatabaseBundle.openFromStorageRoot(paths);
    expect(target.library.works.listVisible().single.title, '恢复作品');
    expect(
      ScopedPrefsStore(target.userState).read(appearance)['themeMode'],
      'dark',
    );
    expect(
      target.userState.syncMeta
          .get(SyncDeviceStore.metaKeyLocalBackupLastAtMs)
          ?.value,
      '12345',
    );
    expect(
      target.userState.syncMeta
          .get(SyncDeviceStore.metaKeyLocalBackupLastSummary)
          ?.value,
      isNotEmpty,
    );
    expect(
      target.library.engine.select('SELECT * FROM konata_pair_decision;'),
      isEmpty,
    );
    expect(target.isCacheOpen, isFalse);
    final recoveredArchive = await service().exportArchiveBytes(
      compressGzip: false,
    );
    final json = utf8.decode(recoveredArchive);
    expect(json, isNot(contains('konata_pair_')));
    expect(json, isNot(contains('local_backup_last_at_ms')));
    final repeated = await service().restoreFromArchiveBytes(archive);
    expect(repeated.updatedSliceIds, isEmpty);
    expect(target.library.works.listVisible(), hasLength(1));
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<SyncCompletedEvent>(), hasLength(1));
  });
}
