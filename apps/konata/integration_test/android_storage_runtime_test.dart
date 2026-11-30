import 'dart:convert';
import 'dart:io';

import 'package:feature_sync/feature_sync.dart';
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

  testWidgets('Android 真实安全存储与 WebDAV 暂存登记恢复', (tester) async {
    expect(Platform.isAndroid, isTrue);
    final parent = Directory(
      await (await createAndroidStorageRoot()).resolveAppRootPath(),
    );
    // 仅允许隔离验收包操作合成密码，绝不访问正式应用的安全存储。
    expect(parent.path, contains('com.anime.konata.android_audit.validation'));
    await parent.create(recursive: true);
    final fixture = await parent.createTemp('konata-credential-audit-');
    final paths = PortableStorageRootService(overrideRootPath: fixture.path);
    final dbPath = await paths.resolveDatabaseFilePath(
      StoragePathNames.userStateDbFile,
    );
    var db = UserStateDatabase.openFile(dbPath);
    const vault = FlutterSecureStorageAdapter();
    const prefix = WebDavSyncConfigRepository.passwordSecretKey;
    const pending = '${prefix}_v2_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const unknown = '${prefix}_v2_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    const unrelated = 'konata_android_audit_unrelated';
    const namespace = 'sync_webdav_pending_credential';
    final owned = <String>{pending, unknown, unrelated};

    WebDavSyncConfigRepository repository() => WebDavSyncConfigRepository(
      scopedPrefs: ScopedPrefsStore(db),
      secureStorage: vault,
      storageRoot: paths,
    );

    void markPending(String slot) {
      // 合成异常退出时持久化的非敏感登记，不在数据库保存密码。
      db.scopedPrefs.upsert(
        ScopedPrefRecord(
          namespace: namespace,
          schemaVersion: 1,
          syncPolicy: SyncPolicy.deviceLocal,
          payloadJson: jsonEncode({'slot': slot}),
          updatedAtMs: 1,
        ),
      );
    }

    try {
      for (final key in owned) {
        expect(await vault.read(key), isNull);
      }
      const original = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://fixture.invalid/dav',
        username: 'fixture-user',
        password: 'fixture-original',
      );
      final saved = await repository().save(original);
      expect(saved.config.password, original.password);
      final row = db.scopedPrefs.findByNamespace('sync_webdav')!;
      final active =
          (jsonDecode(row.payloadJson) as Map)['credentialKey'] as String;
      owned.add(active);
      expect(row.payloadJson, isNot(contains(original.password)));
      final root = await paths.ensureUserdataDirPath();
      expect(File('$root/webdav_credential_stage.lock').existsSync(), isTrue);

      await vault.write(unknown, 'fixture-unknown');
      await vault.write(unrelated, 'fixture-unrelated');
      markPending(pending);
      await vault.write(pending, 'fixture-staged');
      await db.close();
      db = UserStateDatabase.openFile(dbPath);
      final restored = await repository().load();
      expect(restored.baseUrl, original.baseUrl);
      expect(restored.username, original.username);
      expect(restored.password, original.password);
      expect(await vault.read(pending), isNull);
      expect(await vault.read(unknown), 'fixture-unknown');
      expect(await vault.read(unrelated), 'fixture-unrelated');
      expect(
        jsonDecode(db.scopedPrefs.findByNamespace(namespace)!.payloadJson),
        {'slot': null},
      );

      // 发布后异常退出：登记的槽已经生效，不得误删。
      markPending(active);
      expect((await repository().load()).password, original.password);
      expect(await vault.read(active), original.password);
      expect(
        jsonDecode(db.scopedPrefs.findByNamespace(namespace)!.payloadJson),
        {'slot': null},
      );

      // 非法槽引用拒绝操作并保留原行与无关凭据。
      markPending(unrelated);
      await expectLater(
        repository().load(),
        throwsA(isA<WebDavConfigSaveException>()),
      );
      await expectLater(
        repository().save(original.copyWith(password: 'fixture-rejected')),
        throwsA(isA<WebDavConfigSaveException>()),
      );
      expect(db.scopedPrefs.findByNamespace('sync_webdav'), row);
      expect(await vault.read(active), original.password);
      expect(await vault.read(unrelated), 'fixture-unrelated');
      final view = binding.platformDispatcher.views.first;
      debugPrint(
        'ANDROID_CREDENTIAL_EVIDENCE=${jsonEncode({'formFactor': view.physicalSize.shortestSide / view.devicePixelRatio >= 600 ? 'tablet' : 'phone', 'secureStorage': true, 'lockFile': true, 'diskReopen': true, 'registeredOrphanRecovered': true, 'activePreserved': true, 'untrackedPreserved': true, 'invalidJournalRejected': true, 'crossProcessLockTested': false})}',
      );
    } finally {
      try {
        for (final key in owned) {
          await vault.delete(key);
        }
      } finally {
        await db.close();
        await fixture.delete(recursive: true);
      }
    }
  });
}
