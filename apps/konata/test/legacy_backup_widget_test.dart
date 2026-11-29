import 'dart:io';
import 'dart:typed_data';

import 'package:feature_settings/feature_settings.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

final class _RecordingBackupFilePort implements BackupFilePort {
  String? pathToPick;
  String? pathToSave = r'C:\virtual\exported_backup.konata';
  String? lastSavedFileName;
  Uint8List? lastSavedBytes;

  @override
  Future<String?> pickBackupFile({
    String? dialogTitle,
    List<String> allowedExtensions = const <String>['konata', 'json'],
  }) async {
    return pathToPick;
  }

  @override
  Future<String?> saveFile({
    required String fileName,
    required Uint8List bytes,
    String? dialogTitle,
  }) async {
    lastSavedFileName = fileName;
    lastSavedBytes = bytes;
    return pathToSave;
  }
}

Widget _wrapForTest({
  required Widget child,
  required KonataToastController toastController,
  required FeatureSyncDependencies dependencies,
  bool isDark = true,
}) {
  final themeData = isDark ? KonataTheme.darkTheme() : KonataTheme.lightTheme();
  return ProviderScope(
    overrides: [
      featureSyncDependenciesProvider.overrideWithValue(dependencies),
    ],
    child: KonataToastScope(
      controller: toastController,
      child: KonataBottomClearanceScope(
        bottomClearance: 0,
        child: MaterialApp(
          theme: themeData,
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                child,
                KonataToastViewport(controller: toastController),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('旧版 v2 恢复预览锁定全部迁移切片，取消不落库，确认一次性恢复', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    final bytes = File(
      '../../packages/features/feature_sync/test/fixtures/legacy_backup/legacy-complete-v2.konata',
    ).readAsBytesSync();
    await tester.pumpWidget(
      _wrapForTest(
        toastController: toast,
        dependencies: FeatureSyncDependencies(
          databases: db,
          scopedPrefs: ScopedPrefsStore(db.userState),
          secureStorage: InMemorySecureStorage(),
          backupFilePort: _RecordingBackupFilePort()
            ..pathToPick = '/virtual/legacy.konata',
          readFileBytes: (_) async => bytes,
          legacyPreferenceMigrations:
              featureSettingsManifest.legacyPreferenceMigrations,
        ),
        child: const SettingsBackupSyncPanel(),
      ),
    );
    await tester.pumpAndSettle();
    final importBtn = find.byKey(const Key('import_konata_button'));
    Future<void> open() async {
      await tester.ensureVisible(importBtn);
      await tester.tap(importBtn);
      await tester.pumpAndSettle();
      expect(find.textContaining('须一次性智能合并全部项目'), findsOneWidget);
      expect(find.byKey(const Key('restore_mode_segmented')), findsNothing);
      for (final id in [
        'library_catalog_slice',
        'playback_history_slice',
        'prefs_slice',
      ]) {
        final toggle = find.byKey(Key('preview_slice_$id'));
        expect(tester.widget<KonataSwitch>(toggle).value, isTrue);
        expect(tester.widget<KonataSwitch>(toggle).onChanged, isNull);
      }
    }

    await open();
    await tester.tap(find.byKey(const Key('restore_preview_cancel_button')));
    await tester.pumpAndSettle();
    expect(db.library.works.listVisible(), isEmpty);
    await open();
    await tester.tap(find.byKey(const Key('restore_preview_confirm_button')));
    await tester.pumpAndSettle();
    expect(db.library.works.listVisible().single.id.value, 'old-work');
    expect(
      db.userState.playbackRecords
          .listAllWithTombstones()
          .single
          .positionSeconds,
      42,
    );
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
  });
}
