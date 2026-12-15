import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  late KonataDatabaseBundle backup;
  late KonataDatabaseBundle local;
  late LibraryCatalogSyncSlice remoteSlice;
  late LibraryCatalogSyncSlice localSlice;
  const localSource = SourceId.trusted('local-source');
  const remoteSource = SourceId.trusted('remote-source');
  const removedSource = SourceId.trusted('removed-source');

  setUp(() {
    backup = KonataDatabaseBundle.openInMemory();
    local = KonataDatabaseBundle.openInMemory();
    remoteSlice = LibraryCatalogSyncSlice(
      libraryDb: backup.library,
      nowMs: () => 5000,
    );
    localSlice = LibraryCatalogSyncSlice(
      libraryDb: local.library,
      nowMs: () => 5000,
    );
    backup.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: remoteSource,
        kind: MediaSourceKind.webdav,
        label: '备份同址源',
        location: 'https://fixture.invalid/dav',
        updatedAtMs: 1000,
      ),
    );
    local.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: localSource,
        kind: MediaSourceKind.webdav,
        label: '本机同址源',
        location: 'https://fixture.invalid/dav',
        updatedAtMs: 2000,
      ),
    );
    local.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: removedSource,
        kind: MediaSourceKind.local,
        label: '仅本机旧源',
        location: 'D:/isolated-readonly',
        updatedAtMs: 2000,
      ),
    );
  });

  tearDown(() async {
    await local.close();
    await backup.close();
  });

  void put(
    KonataDatabaseBundle db,
    SourceId source,
    String path, {
    int timestamp = 2000,
    int? deleted,
  }) {
    final id = '${source.value}::$path';
    db.library.ignoredFolders.upsert(
      IgnoredFolderRecord(
        id: id,
        canonicalKey: id,
        sourceId: source,
        relativePath: path,
        createdAtMs: 500,
        updatedAtMs: timestamp,
        deletedAtMs: deleted,
        sourceDeviceId: 'fixture-device',
      ),
    );
  }

  Future<void> apply({required bool overwrite}) async {
    final l = await localSlice.exportSlice(localDeviceId: 'local');
    final r = await remoteSlice.exportSlice(localDeviceId: 'remote');
    final plan = overwrite
        ? localSlice.planOverwrite(local: l, remote: r)
        : localSlice.planMerge(local: l, remote: r);
    local.library.engine.runTransaction((tx) {
      localSlice.applyMergePlan(
        DatabaseBundleSyncTransactionContext(
          localDeviceId: 'local',
          appliedAtMs: 5000,
          libraryTx: tx,
        ),
        plan,
      );
    });
  }

  for (final overwrite in [false, true]) {
    test('同一媒体源改址后其他源沿用原址，不可让两条记录写入同一目标，覆盖 $overwrite', () async {
      backup.library.mediaSources.upsert(
        const MediaSourceRecord(
          id: localSource,
          kind: MediaSourceKind.webdav,
          label: '原媒体源已改地址',
          location: 'https://fixture.invalid/new',
          updatedAtMs: 3000,
        ),
      );
      put(backup, localSource, 'FolderA');
      put(backup, remoteSource, 'FolderB');
      final before = await localSlice.exportSlice(localDeviceId: 'local');
      await expectLater(apply(overwrite: overwrite), throwsFormatException);
      final after = await localSlice.exportSlice(localDeviceId: 'local');
      expect(after.data, before.data);
    });
  }

  test('覆盖还原清除快照未包含的旧忽略目录并保留既有墓碑', () async {
    put(local, localSource, '仅本机忽略');
    put(local, removedSource, '随旧源消失');
    put(local, localSource, '历史墓碑', timestamp: 1500, deleted: 1500);
    await apply(overwrite: true);
    expect(local.library.ignoredFolders.listAll(), isEmpty);
    final rows = {
      for (final row in local.library.ignoredFolders.listAll(
        includeDeleted: true,
      ))
        row.relativePath: row,
    };
    for (final path in ['仅本机忽略', '随旧源消失']) {
      expect(rows[path]!.deletedAtMs, 5000);
      expect(rows[path]!.updatedAtMs, 5000);
      expect(rows[path]!.sourceDeviceId, 'local');
      expect(rows[path]!.createdAtMs, 500);
    }
    expect(rows['历史墓碑']!.deletedAtMs, 1500);
    expect(rows['历史墓碑']!.updatedAtMs, 1500);
  });

  test('普通合并保留快照未包含的本机忽略目录', () async {
    put(local, localSource, '仅本机忽略');
    await apply(overwrite: false);
    expect(
      local.library.ignoredFolders
          .listBySource(localSource)
          .single
          .relativePath,
      '仅本机忽略',
    );
  });

  test('覆盖还原保留快照明确携带的忽略目录墓碑', () async {
    put(local, localSource, '远端已删除');
    put(backup, remoteSource, '远端已删除', timestamp: 1500, deleted: 1500);
    await apply(overwrite: true);
    expect(local.library.ignoredFolders.listBySource(localSource), isEmpty);
    final row = local.library.ignoredFolders
        .listBySource(localSource, includeDeleted: true)
        .single;
    expect(row.id, 'local-source::远端已删除');
    expect(row.deletedAtMs, 1500);
  });

  for (final overwrite in [false, true]) {
    test('同址源重映射的新忽略规则使用本机可恢复的主键（覆盖：$overwrite）', () async {
      put(backup, remoteSource, '应忽略', timestamp: 1000);
      await apply(overwrite: overwrite);
      final rows = local.library.ignoredFolders.listBySource(localSource);
      expect(rows, hasLength(1));
      expect(rows.single.id, 'local-source::应忽略');
      expect(rows.single.sourceId, localSource);
      local.library.ignoredFolders.softDelete(
        'local-source::应忽略',
        deletedAtMs: 6000,
        sourceDeviceId: 'local',
      );
      expect(local.library.ignoredFolders.listBySource(localSource), isEmpty);
    });
  }

  test('覆盖还原同址重映射不会留下重复活跃规则', () async {
    put(local, localSource, '共同规则');
    put(backup, remoteSource, '共同规则', timestamp: 1000);
    await apply(overwrite: true);
    final rows = local.library.ignoredFolders.listBySource(localSource);
    expect(rows, hasLength(1));
    expect(rows.single.id, 'local-source::共同规则');
    expect(rows.single.updatedAtMs, 1000);
    await apply(overwrite: true);
    expect(
      local.library.ignoredFolders.listBySource(localSource),
      hasLength(1),
    );
  });

  test('大小写不同的真实目录规则分别合并', () async {
    put(local, localSource, 'SP');
    put(backup, remoteSource, 'sp', timestamp: 3000);
    await apply(overwrite: false);
    expect(
      local.library.ignoredFolders
          .listBySource(localSource)
          .map((row) => row.relativePath),
      unorderedEquals(['SP', 'sp']),
    );
  });

  void legacyAlias(String path, {int timestamp = 1800}) {
    local.library.ignoredFolders.upsert(
      IgnoredFolderRecord(
        id: 'legacy-source::$path',
        sourceId: localSource,
        relativePath: path,
        updatedAtMs: timestamp,
        createdAtMs: 500,
        sourceDeviceId: 'legacy',
      ),
    );
  }

  test('覆盖恢复后的历史别名墓碑不能让再次同步删除有效规则', () async {
    put(local, localSource, 'SP');
    legacyAlias('SP');
    put(backup, remoteSource, 'SP', timestamp: 1000);
    await apply(overwrite: true);
    expect(
      local.library.ignoredFolders.listBySource(localSource),
      hasLength(1),
    );
    final restored = await localSlice.exportSlice(localDeviceId: 'local');
    final original = await remoteSlice.exportSlice(localDeviceId: 'remote');
    final plan = remoteSlice.planMerge(local: original, remote: restored);
    backup.library.engine.runTransaction((tx) {
      remoteSlice.applyMergePlan(
        DatabaseBundleSyncTransactionContext(
          localDeviceId: 'remote',
          appliedAtMs: 6000,
          libraryTx: tx,
        ),
        plan,
      );
    });
    expect(
      backup.library.ignoredFolders.listBySource(remoteSource),
      hasLength(1),
    );
    final entries = restored.data['ignoredFolders'] as List;
    expect(entries, hasLength(1));
    expect((entries.single as Map)['deletedAtMs'], isNull);
  });

  test('远端更新墓碑同时结束同一路径的全部活跃历史别名', () async {
    put(local, localSource, 'SP');
    legacyAlias('SP');
    put(local, localSource, 'SP2');
    put(backup, remoteSource, 'SP', timestamp: 3000, deleted: 3000);
    await apply(overwrite: false);
    final rows = local.library.ignoredFolders.listBySource(localSource);
    expect(rows.map((row) => row.relativePath), ['SP2']);
    final all = local.library.ignoredFolders.listBySource(
      localSource,
      includeDeleted: true,
    );
    expect(all.where((row) => row.relativePath == 'SP'), hasLength(2));
    expect(
      all
          .where((row) => row.relativePath == 'SP')
          .every((row) => row.deletedAtMs == 3000),
      isTrue,
    );
  });
}
