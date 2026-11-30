import 'dart:convert';
import 'dart:io';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

const _package = 'com.anime.konata.android_audit.validation';
const _requestName = 'konata-credential-process-request';
const _fixtureName = 'konata-credential-process-fixture';
const _pendingNamespace = 'sync_webdav_pending_credential';

Future<Directory> _sandbox() async {
  if (!Platform.isAndroid) throw StateError('仅允许 Android 实机验收');
  final root = Directory(
    await (await createAndroidStorageRoot()).resolveAppRootPath(),
  );
  if (!root.path.split(Platform.pathSeparator).contains(_package)) {
    throw StateError('不是隔离验收包的私有目录');
  }
  return root;
}

/// 仅用私有目录中的合成值隔离系统密钥库缓存语义，真实进程锁、数据库与仓储均不替换。
final class _FixtureVault implements SecureStoragePort {
  _FixtureVault(this.directory, {this.pauseAfterWrite, this.pauseBeforeDelete});

  final Directory directory;
  final Future<void> Function(String)? pauseAfterWrite;
  final Future<void> Function(String)? pauseBeforeDelete;

  File _file(String key) {
    if (!RegExp(r'^[a-z0-9_]+$').hasMatch(key)) {
      throw ArgumentError('非法验收槽名');
    }
    return File('${directory.path}/$key');
  }

  @override
  Future<String?> read(String key) async {
    try {
      return await _file(key).readAsString();
    } on PathNotFoundException {
      return null;
    }
  }

  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      await delete(key);
      return;
    }
    await _file(key).writeAsString(value, flush: true);
    await pauseAfterWrite?.call(key);
  }

  @override
  Future<void> delete(String key) async {
    await pauseBeforeDelete?.call(key);
    try {
      await _file(key).delete();
    } on PathNotFoundException {
      // 已被持锁的恢复流程清理。
    }
  }

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async {
    final result = <String, String>{};
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is File && entry.uri.pathSegments.last.startsWith(prefix)) {
        result[entry.uri.pathSegments.last] = await entry.readAsString();
      }
    }
    return result;
  }
}

WebDavSyncConfig _config(String label) => WebDavSyncConfig(
  baseUrl: 'https://fixture.invalid/$label',
  password: 'fixture-$label',
);

String? _slot(UserStateDatabase db, String namespace, String field) {
  final row = db.scopedPrefs.findByNamespace(namespace);
  if (row == null) return null;
  return (jsonDecode(row.payloadJson) as Map<String, dynamic>)[field]
      as String?;
}

WebDavSyncConfigRepository _repository(
  Directory root,
  UserStateDatabase db,
  SecureStoragePort vault,
) => WebDavSyncConfigRepository(
  scopedPrefs: ScopedPrefsStore(db),
  secureStorage: vault,
  storageRoot: PortableStorageRootService(overrideRootPath: root.path),
);

Future<void> _until(bool Function() condition, String description) async {
  final deadline = DateTime.now().add(const Duration(seconds: 45));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) throw StateError(description);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

Future<void> _worker(Directory parent) async {
  final root = Directory('${parent.path}/$_fixtureName');
  final request = File('${parent.path}/$_requestName');
  final mode =
      (jsonDecode(await request.readAsString()) as Map<String, dynamic>)['mode']
          as String;
  if (mode != 'before' && mode != 'after') throw StateError('未知验收阶段');
  final db = UserStateDatabase.openFile('${root.path}/state.db');
  final ready = File('${root.path}/$mode-ready.json');
  Future<void> pause(String key) async {
    final pending = _slot(db, _pendingNamespace, 'slot');
    final active = _slot(db, 'sync_webdav', 'credentialKey');
    if (pending == null) throw StateError('没有持久暂存登记');
    final temp = File('${ready.path}.tmp');
    await temp.writeAsString(
      jsonEncode({
        'pid': pid,
        'pending': pending,
        'active': active,
        'pausedKey': key,
      }),
      flush: true,
    );
    await temp.rename(ready.path);
    // 主进程通过真实进程终止回收操作系统锁，不执行本进程的正常清理。
    await Future<void>.delayed(const Duration(minutes: 2));
    throw StateError('验收控制进程未终止本进程');
  }

  final vault = _FixtureVault(
    Directory('${root.path}/vault'),
    pauseAfterWrite: mode == 'before' ? pause : null,
    pauseBeforeDelete: mode == 'after' ? pause : null,
  );
  try {
    await _repository(root, db, vault).save(_config(mode));
    throw StateError('未命中指定暂停边界');
  } catch (error) {
    await File(
      '${root.path}/$mode-error',
    ).writeAsString(error.runtimeType.toString(), flush: true);
    rethrow;
  } finally {
    await db.close();
  }
}

@pragma('vm:entry-point')
Future<void> credentialProcessAuditWorker() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!Platform.isAndroid ||
      File('/proc/self/cmdline').readAsStringSync().split('\u0000').first !=
          '$_package:credential_audit') {
    throw StateError('不是独立凭据验收进程');
  }
  await _worker(await _sandbox());
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Android 真实双进程暂存凭据独占与异常退出恢复', (tester) async {
    final parent = await _sandbox();
    final root = Directory('${parent.path}/$_fixtureName');
    final request = File('${parent.path}/$_requestName');
    expect(root.existsSync(), isFalse);
    expect(request.existsSync(), isFalse);
    await root.create();
    final vaultDir = await Directory('${root.path}/vault').create();
    final vault = _FixtureVault(vaultDir);
    final db = UserStateDatabase.openFile('${root.path}/state.db');
    final repository = _repository(root, db, vault);
    int? workerPid;
    try {
      await repository.save(_config('original'));
      final original = _slot(db, 'sync_webdav', 'credentialKey')!;
      const unrelated = 'audit_unrelated';
      await vault.write(unrelated, 'fixture-unrelated');
      for (final mode in ['before', 'after']) {
        final ready = File('${root.path}/$mode-ready.json');
        final error = File('${root.path}/$mode-error');
        const library = String.fromEnvironment(
          'KONATA_CREDENTIAL_PROCESS_LIBRARY',
        );
        expect(library, startsWith('file:'));
        await request.writeAsString(
          jsonEncode({'mode': mode, 'library': library}),
          flush: true,
        );
        await _until(
          () => ready.existsSync() || error.existsSync(),
          '独立进程没有到达指定仓储边界',
        );
        expect(error.existsSync(), isFalse);
        final state =
            jsonDecode(await ready.readAsString()) as Map<String, dynamic>;
        workerPid = state['pid'] as int;
        expect(workerPid, isNot(pid));
        expect(
          File(
            '/proc/$workerPid/cmdline',
          ).readAsStringSync().split('\u0000').first,
          '$_package:credential_audit',
        );
        final pending = state['pending'] as String;
        final active = state['active'] as String;
        final pausedKey = state['pausedKey'] as String;
        expect(_slot(db, _pendingNamespace, 'slot'), pending);
        expect(_slot(db, 'sync_webdav', 'credentialKey'), active);
        expect(active, mode == 'before' ? original : pending);
        expect(pausedKey, mode == 'before' ? pending : original);
        expect(await vault.read(original), 'fixture-original');
        expect(await vault.read(pending), 'fixture-$mode');
        final currentRow = db.scopedPrefs.findByNamespace('sync_webdav');
        final busy = isA<WebDavConfigSaveException>().having(
          (error) => error.requiresReload,
          '需要重新读取',
          isTrue,
        );
        await expectLater(repository.load(), throwsA(busy));
        await expectLater(repository.save(_config('competing')), throwsA(busy));
        expect(db.scopedPrefs.findByNamespace('sync_webdav'), currentRow);
        expect(_slot(db, _pendingNamespace, 'slot'), pending);
        expect(await vault.read(original), 'fixture-original');
        expect(await vault.read(pending), 'fixture-$mode');

        expect(Process.killPid(workerPid, ProcessSignal.sigkill), isTrue);
        final killedPid = workerPid;
        await _until(
          () => !Directory('/proc/$killedPid').existsSync(),
          '独立持锁进程尚未退出',
        );
        workerPid = null;
        final restored = await repository.load();
        expect(
          restored.password,
          mode == 'before' ? 'fixture-original' : 'fixture-after',
        );
        expect(
          restored.baseUrl,
          mode == 'before'
              ? 'https://fixture.invalid/original'
              : 'https://fixture.invalid/after',
        );
        expect(_slot(db, _pendingNamespace, 'slot'), isNull);
        expect(
          await vault.read(original),
          mode == 'before' ? 'fixture-original' : isNull,
        );
        expect(
          await vault.read(pending),
          mode == 'before' ? isNull : 'fixture-after',
        );
        expect(await vault.read(unrelated), 'fixture-unrelated');
        final repeated = await repository.load();
        expect(repeated.password, restored.password);
        debugPrint(
          'ANDROID_CREDENTIAL_PROCESS_EVIDENCE=${jsonEncode({'phase': mode, 'ownerPid': killedPid, 'contenderPid': pid, 'competingReadRejected': true, 'competingWriteRejected': true, 'pendingPreservedWhileLocked': true, 'ownerKilled': true, 'recovered': true, 'publishedPreserved': mode == 'after', 'unrelatedPreserved': true, 'fixtureVault': true})}',
        );
      }
    } finally {
      if (workerPid != null) Process.killPid(workerPid, ProcessSignal.sigkill);
      await db.close();
      if (request.existsSync()) await request.delete();
      // 隔离包由硬件门禁清理，失败时保留夹具供定位。
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
