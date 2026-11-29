import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Android 独立磁盘双库提交、失败关闭及幂等恢复', (tester) async {
    expect(Platform.isAndroid, isTrue);
    final parent = Directory(
      await (await createAndroidStorageRoot()).resolveAppRootPath(),
    );
    // 仅允许本轮独立测试包私有沙箱内创建合成库。
    expect(parent.path, contains('com.anime.konata.android_audit.validation'));
    await parent.create(recursive: true);
    final fixture = await parent.createTemp('konata-storage-audit-');
    final paths = PortableStorageRootService(overrideRootPath: fixture.path);
    var bundle = await KonataDatabaseBundle.openFromStorageRoot(paths);
    const work = WorkId.trusted('android-storage-fixture');
    const meta = 'android_storage_fixture';

    String? title() => bundle.library.works.findById(work)?.title;
    String? value() => bundle.userState.syncMeta.get(meta)?.value;

    void update(String next) {
      bundle.runRecoverableWrite((library, user) {
        library.execute(
          'UPDATE works SET title=? WHERE id=?;',
          [next, work.value],
          {'works'},
        );
        user.execute(
          'UPDATE sync_meta SET meta_value=? WHERE meta_key=?;',
          [next, meta],
          {'sync_meta'},
        );
      });
    }

    try {
      bundle.library.works.upsert(const WorkRecord(id: work, title: 'before'));
      bundle.userState.syncMeta.put(meta, 'before', updatedAtMs: 1);
      expect(
        bundle.library.engine.userVersion,
        LibraryMigrations.currentVersion,
      );
      expect(
        bundle.userState.engine.userVersion,
        UserStateMigrations.currentVersion,
      );
      expect(bundle.isCacheOpen, isFalse);
      for (final engine in [bundle.library.engine, bundle.userState.engine]) {
        expect(engine.select('PRAGMA journal_mode;').single.columnAt(0), 'wal');
        expect(engine.select('PRAGMA synchronous;').single.columnAt(0), 1);
      }

      expect(
        () => bundle.runRecoverableWrite((library, user) {
          library.execute(
            "UPDATE works SET title='discarded' WHERE id=?;",
            [work.value],
            {'works'},
          );
          user.execute(
            "UPDATE sync_meta SET meta_value='discarded' WHERE meta_key=?;",
            [meta],
            {'sync_meta'},
          );
          throw StateError('合成写入失败');
        }),
        throwsStateError,
      );
      expect(title(), 'before');
      expect(value(), 'before');

      update('committed');
      expect(title(), 'committed');
      expect(value(), 'committed');
      expect(
        bundle.library.engine.select('SELECT * FROM konata_pair_decision;'),
        isEmpty,
      );

      final libraryEvents = <Set<String>>[];
      final userEvents = <Set<String>>[];
      final libSub = bundle.library.engine.changeBus.stream.listen(
        libraryEvents.add,
      );
      final userSub = bundle.userState.engine.changeBus.stream.listen(
        userEvents.add,
      );
      try {
        // 在真实文件库中只让提交决策后的应用标记写入失败。
        bundle.userState.engine.execute(
          'CREATE TEMP TRIGGER fail_marker BEFORE INSERT ON main.konata_pair_applied '
          "BEGIN SELECT RAISE(ABORT,'fixture marker'); END;",
        );
        expect(() => update('recovered'), throwsStateError);
        expect(title, throwsStateError);
        expect(value, throwsStateError);
        await Future<void>.delayed(Duration.zero);
        expect(libraryEvents, isEmpty);
        expect(userEvents, isEmpty);
      } finally {
        await libSub.cancel();
        await userSub.cancel();
      }

      await bundle.close();
      bundle = await KonataDatabaseBundle.openFromStorageRoot(paths);
      expect(title(), 'recovered');
      expect(value(), 'recovered');
      expect(
        bundle.library.engine.select('SELECT * FROM konata_pair_decision;'),
        isEmpty,
      );
      final marker = bundle.userState.engine
          .select('SELECT * FROM konata_pair_applied;')
          .single['token'];
      expect(marker, isNotEmpty);
      expect(bundle.isCacheOpen, isFalse);
      await bundle.close();
      bundle = await KonataDatabaseBundle.openFromStorageRoot(paths);
      expect(title(), 'recovered');
      expect(value(), 'recovered');
      expect(
        bundle.userState.engine
            .select('SELECT * FROM konata_pair_applied;')
            .single['token'],
        marker,
      );
      expect(bundle.isCacheOpen, isFalse);
      for (final engine in [bundle.library.engine, bundle.userState.engine]) {
        expect(
          engine.select('PRAGMA integrity_check;').single.columnAt(0),
          'ok',
        );
        expect(engine.select('PRAGMA foreign_key_check;'), isEmpty);
        expect(engine.select('PRAGMA synchronous;').single.columnAt(0), 1);
      }
      final view = binding.platformDispatcher.views.first;
      debugPrint(
        'ANDROID_STORAGE_EVIDENCE=${jsonEncode({'formFactor': view.physicalSize.shortestSide / view.devicePixelRatio >= 600 ? 'tablet' : 'phone', 'wal': true, 'rollbackBeforeDecision': true, 'nativeSessionCommit': true, 'failedClosedAfterDecision': true, 'reopenedRecovered': true, 'repeatedOpenIdempotent': true, 'integrityCheck': true, 'cacheLazy': true})}',
      );
    } finally {
      await bundle.close();
      if (fixture.existsSync()) {
        await fixture.delete(recursive: true);
      }
    }
  });
}
