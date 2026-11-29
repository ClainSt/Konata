import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

KonataBackupService _service(KonataDatabaseBundle db) => KonataBackupService(
  databases: db,
  scopedPrefs: ScopedPrefsStore(db.userState),
  deviceStore: SyncDeviceStore(db.userState.syncMeta),
  nowMs: () => 1800000000000,
);
Future<Uint8List> _fixture(int version, [String extension = 'konata']) => File(
  'test/fixtures/legacy_backup/legacy-complete-v$version.$extension',
).readAsBytes();
Future<Uint8List> _mutate(
  int version,
  void Function(Map<String, Object?>) change, {
  bool rehash = true,
}) async {
  final root =
      jsonDecode(utf8.decode(await _fixture(version, 'json')))
          as Map<String, Object?>;
  final payload = root['payload']! as Map<String, Object?>;
  change(payload);
  if (rehash) {
    root['payloadSha256'] = sha256
        .convert(utf8.encode(jsonEncode(payload)))
        .toString();
  }
  return Uint8List.fromList(utf8.encode(jsonEncode(root)));
}

void _seedV1(KonataDatabaseBundle db) {
  db.library.mediaSources.upsert(
    const MediaSourceRecord(
      id: SourceId.trusted('local-source'),
      kind: MediaSourceKind.local,
      label: '隔离源',
      location: 'D:/isolated',
    ),
  );
  db.library.works.upsert(
    const WorkRecord(
      id: WorkId.trusted('local-work'),
      title: '合成作品',
      tmdbId: 100565,
      tmdbMediaType: TmdbMediaType.tv,
      matchedSeason: 1,
      bangumiId: 293049,
    ),
  );
  db.library.episodes.upsert(
    const EpisodeRecord(
      id: EpisodeId.trusted('local-ep'),
      workId: WorkId.trusted('local-work'),
      seasonNumber: 1,
      episodeNumber: 1,
    ),
  );
  db.library.mediaVariants.upsert(
    const MediaVariantRecord(
      id: VariantId.trusted('local-video'),
      workId: WorkId.trusted('local-work'),
      episodeId: EpisodeId.trusted('local-ep'),
      sourceId: SourceId.trusted('local-source'),
      relativePath: '01.mkv',
      fileName: '01.mkv',
      fileSize: 1024,
    ),
  );
}

void main() {
  test('未注册设置模块时拒绝旧外观和网络字段', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seedV1(db);
    final service = _service(db);
    for (final values in [
      {'konata_v2_theme_mode': 'light'},
      {'konata_v2_proxy_mode': 'system'},
    ]) {
      final bytes = await _mutate(1, (p) {
        p['preferences'] = {'updatedAtMs': 1700000000000, 'values': values};
      });
      await expectLater(service.previewRestore(bytes), throwsFormatException);
      expect(ScopedPrefsStore(db.userState).exportPortableEntries(), isEmpty);
      expect(db.userState.playbackRecords.listAllWithTombstones(), isEmpty);
    }
  });

  test('未认领旧字段及不安全迁移贡献整份拒绝', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seedV1(db);
    final bytes = await _mutate(1, (p) {
      p['preferences'] = {
        'updatedAtMs': 1700000000000,
        'values': {'legacy.sample': true},
      };
    });
    final prefs = ScopedPrefsStore(db.userState);
    LegacyPreferenceMigrationContribution contribution({
      String namespace = 'sample.display',
      SyncPolicy policy = SyncPolicy.portable,
      Map<String, Object?>? payload = const {'visible': true},
    }) => LegacyPreferenceMigrationContribution(
      namespace: namespace,
      schemaVersion: 1,
      syncPolicy: policy,
      section: LegacyPreferenceSection.flat,
      keys: const {'legacy.sample'},
      migrate: (_, _, _) => payload,
    );
    final cases = <List<LegacyPreferenceMigrationContribution>>[
      [],
      [contribution(), contribution()],
      [contribution(namespace: 'sync_webdav')],
      [contribution(policy: SyncPolicy.deviceLocal)],
      [
        contribution(payload: {'localPath': 'D:/private'}),
      ],
    ];
    for (final contributions in cases) {
      final service = KonataBackupService(
        databases: db,
        scopedPrefs: prefs,
        deviceStore: SyncDeviceStore(db.userState.syncMeta),
        legacyPreferenceMigrations: contributions,
      );
      await expectLater(
        service.restoreFromArchiveBytes(bytes),
        throwsFormatException,
      );
      expect(prefs.exportPortableEntries(), isEmpty);
      expect(db.userState.playbackRecords.listAllWithTombstones(), isEmpty);
    }
    final service = KonataBackupService(
      databases: db,
      scopedPrefs: prefs,
      deviceStore: SyncDeviceStore(db.userState.syncMeta),
      legacyPreferenceMigrations: [
        contribution(),
        contribution(namespace: 'sample.other'),
      ],
    );
    await service.restoreFromArchiveBytes(bytes);
    final migrated = prefs.exportPortableEntries();
    expect(
      migrated.map((entry) => entry.namespace),
      containsAll(['sample.display', 'sample.other']),
    );
    expect(migrated.every((entry) => entry.payload['visible'] == true), isTrue);
  });
}
