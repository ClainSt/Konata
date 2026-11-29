import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feature_detail/feature_detail.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

Map<String, Object?> _encode(Map<String, Object?> value) => value;
Map<String, Object?> _decode(Map<String, Object?> value, int version) => value;
const _appearance = TypedPrefsSlice<Map<String, Object?>>(
  namespace: 'feature_settings.appearance',
  schemaVersion: 1,
  syncPolicy: SyncPolicy.portable,
  defaultValue: {},
  encode: _encode,
  decode: _decode,
);
KonataBackupService _service(KonataDatabaseBundle db) => KonataBackupService(
  databases: db,
  scopedPrefs: ScopedPrefsStore(db.userState),
  deviceStore: SyncDeviceStore(db.userState.syncMeta),
  nowMs: () => 1800000000000,
  legacyPreferenceMigrations: [
    ...featureDetailManifest.legacyPreferenceMigrations,
    ...featureSettingsManifest.legacyPreferenceMigrations,
  ],
);
Future<Uint8List> _fixture(int version, [String extension = 'konata']) => File(
  '../../packages/features/feature_sync/test/fixtures/legacy_backup/legacy-complete-v$version.$extension',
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
    root['payload'] = jsonDecode(SyncSanitizer.canonicalJsonEncode(payload));
    root['payloadSha256'] = SyncSanitizer.computeMapSha256(payload);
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
  test('旧版部分外观和完整详情偏好迁移保留新版专有字段', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seedV1(db);
    const detail = TypedPrefsSlice<Map<String, Object?>>(
      namespace: 'feature_detail.display',
      schemaVersion: 1,
      syncPolicy: SyncPolicy.portable,
      defaultValue: {},
      encode: _encode,
      decode: _decode,
    );
    final prefs = ScopedPrefsStore(db.userState);
    prefs.write(_appearance, {
      'themeMode': 'dark',
      'windowMaterial': 'mica',
      'ambientBackdropEnabled': true,
    }, updatedAtMs: 100);
    prefs.write(detail, {
      'showMainHeroBackdrop': false,
      'showEpisodeStillThumbnails': false,
      'autoSilentWarmup': false,
      'futureSafeFlag': 7,
    }, updatedAtMs: 100);
    final bytes = await _mutate(1, (p) {
      p['preferences'] = {
        'updatedAtMs': 1700000000000,
        'values': {
          'konata_v2_theme_mode': 'light',
          'konata.detail.show_title_text': true,
          'konata.detail.show_title_logo': false,
          'konata.detail.show_overview': false,
          'konata.detail.show_raw_video_filename': false,
          'konata.detail.show_cd_tab': false,
          'konata.detail.show_scan_tab': true,
        },
      };
    });
    final service = _service(db);
    final before = prefs.read(detail);
    final preview = await service.previewRestore(bytes);
    expect(preview.legacyFormatVersion, 1);
    expect(prefs.read(detail), before);
    await service.restoreFromArchiveBytes(bytes);
    expect(prefs.read(_appearance), {
      'themeMode': 'light',
      'windowMaterial': 'mica',
      'ambientBackdropEnabled': true,
    });
    final expected = {
      'showTitleText': true,
      'showTitleLogo': false,
      'showOverview': false,
      'showRawVideoFilename': false,
      'showCdTab': false,
      'showScanTab': true,
      'showMainHeroBackdrop': false,
      'showEpisodeStillThumbnails': false,
      'autoSilentWarmup': false,
      'futureSafeFlag': 7,
    };
    expect(prefs.read(detail), expected);
    await service.restoreFromArchiveBytes(bytes);
    expect(prefs.read(detail), expected);
    expect(db.userState.playbackRecords.listAllWithTombstones(), hasLength(1));
  });

  test('旧版偏好尊重新版较新时间，非法值与不可移植字段整份拒绝', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seedV1(db);
    const detail = TypedPrefsSlice<Map<String, Object?>>(
      namespace: 'feature_detail.display',
      schemaVersion: 1,
      syncPolicy: SyncPolicy.portable,
      defaultValue: {},
      encode: _encode,
      decode: _decode,
    );
    final prefs = ScopedPrefsStore(db.userState);
    final service = _service(db);
    final bytes = await _mutate(1, (p) {
      p['preferences'] = {
        'updatedAtMs': 1700000000000,
        'values': {'konata.detail.show_title_logo': false},
      };
    });
    prefs.write(detail, {
      'showTitleLogo': true,
      'showTitleText': false,
      'showOverview': false,
    }, updatedAtMs: 1800000000000);
    await service.restoreFromArchiveBytes(bytes);
    expect(prefs.read(detail), {
      'showTitleLogo': true,
      'showTitleText': false,
      'showOverview': false,
    });
    final invalid = await _mutate(1, (p) {
      p['preferences'] = {
        'updatedAtMs': 1800000000001,
        'values': {'konata.detail.show_cd_tab': 'false'},
      };
    });
    await expectLater(service.previewRestore(invalid), throwsFormatException);
    prefs.write(detail, {
      'showTitleLogo': true,
      'localPath': 'D:/private',
    }, updatedAtMs: 100);
    final before = prefs.read(detail);
    await expectLater(
      service.restoreFromArchiveBytes(bytes),
      throwsFormatException,
    );
    expect(prefs.read(detail), before);
  });
}
