import 'dart:convert';
import 'dart:io';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_secure_storage_windows/flutter_secure_storage_windows.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('宿主真实 DPAPI 损坏密码经 WebDAV 仓储安全恢复', () async {
    final parent = Directory('.dart_tool/konata-webdav-dpapi-audit');
    await parent.create(recursive: true);
    final root = await parent.createTemp('case-');
    addTearDown(() => root.delete(recursive: true));
    final secrets = Directory('${root.path}/fixture-secrets');
    final previousPlatform = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = FlutterSecureStorageWindows(
      directory: secrets,
      readLegacy: (_) async => null,
    );
    addTearDown(() => FlutterSecureStoragePlatform.instance = previousPlatform);
    const vault = FlutterSecureStorageAdapter();
    final db = UserStateDatabase.openFile('${root.path}/state.db');
    addTearDown(db.close);
    final repository = WebDavSyncConfigRepository(
      scopedPrefs: ScopedPrefsStore(db),
      secureStorage: vault,
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
    );
    const healthyKey = 'fixture_unrelated_credential';
    await vault.write(healthyKey, 'fixture-healthy');
    const config = WebDavSyncConfig(
      baseUrl: 'https://fixture.invalid/dav',
      username: 'fixture-user',
      remoteDir: 'fixture-dir',
      password: 'fixture-original',
      enabled: true,
    );
    final saved = await repository.save(config);
    expect(saved.config.password, config.password);
    final row = db.scopedPrefs.findByNamespace('sync_webdav')!;
    final key = (jsonDecode(row.payloadJson) as Map)['credentialKey'] as String;
    File encryptedFile(String key) =>
        File('${secrets.path}/${base64Url.encode(utf8.encode(key))}.bin');
    final file = encryptedFile(key);
    final ciphertext = await file.readAsBytes();
    expect(ciphertext, isNot(containsAll(utf8.encode(config.password))));
    expect(row.payloadJson, isNot(contains(config.password)));

    final damaged = [1, 2, 3, 4];
    await file.writeAsBytes(damaged, flush: true);
    WebDavConfigRevision? revision;
    try {
      await repository.loadSnapshot();
      fail('损坏密文不可返回为空密码配置');
    } on WebDavCredentialReadException catch (error) {
      revision = error.revision;
    }
    expect(revision, isNotNull);
    await expectLater(
      repository.save(config.copyWith(password: '')),
      throwsA(isA<WebDavCredentialReadException>()),
    );
    expect(db.scopedPrefs.findByNamespace('sync_webdav'), row);
    expect(await file.readAsBytes(), damaged);
    expect(await vault.read(healthyKey), 'fixture-healthy');

    final restored = await repository.recoverPassword(
      'fixture-restored',
      clearPassword: false,
      expectedRevision: revision,
    );
    expect(restored.config.baseUrl, config.baseUrl);
    expect(restored.config.username, config.username);
    expect(restored.config.remoteDir, config.remoteDir);
    expect(restored.config.enabled, isTrue);
    expect(restored.config.password, 'fixture-restored');
    expect(await vault.read(key), isNull);
    expect(await vault.read(healthyKey), 'fixture-healthy');
    final next = db.scopedPrefs.findByNamespace('sync_webdav')!;
    final nextKey =
        (jsonDecode(next.payloadJson) as Map)['credentialKey'] as String;
    expect(nextKey, isNot(key));
    expect(next.payloadJson, isNot(contains('fixture-restored')));
    expect(
      await encryptedFile(nextKey).readAsBytes(),
      isNot(containsAll(utf8.encode('fixture-restored'))),
    );

    // 关闭并重新打开磁盘数据库，验证生效引用不依赖进程内缓存。
    final reopened = UserStateDatabase.openFile('${root.path}/state.db');
    addTearDown(reopened.close);
    final reopenedRepository = WebDavSyncConfigRepository(
      scopedPrefs: ScopedPrefsStore(reopened),
      secureStorage: vault,
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
    );
    expect((await reopenedRepository.load()).password, 'fixture-restored');
    expect(
      await vault.readAllWithPrefix(
        WebDavSyncConfigRepository.passwordSecretKey,
      ),
      {nextKey: 'fixture-restored'},
    );
  }, skip: !Platform.isWindows);
}
