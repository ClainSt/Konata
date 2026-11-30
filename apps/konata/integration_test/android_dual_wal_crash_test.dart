import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

const _package = 'com.anime.konata.android_audit.validation';
const _process = '$_package:dual_wal_audit';
const _requestName = 'konata-dual-wal-crash-request';
const _fixtureName = 'konata-dual-wal-crash-fixture';
const _phases = ['before-decision', 'after-library', 'after-user'];
const _work = WorkId.trusted('dual-wal-audit');
const _meta = 'dual_wal_audit';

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

String? _processName(int processId) {
  try {
    return File(
      '/proc/$processId/cmdline',
    ).readAsStringSync().split('\u0000').first;
  } on FileSystemException {
    return null;
  }
}

Future<void> _until(bool Function() predicate, String description) async {
  final deadline = DateTime.now().add(const Duration(seconds: 45));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) throw StateError(description);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

Future<KonataDatabaseBundle> _open(Directory root) =>
    KonataDatabaseBundle.openFromStorageRoot(
      PortableStorageRootService(overrideRootPath: root.path),
    );

Future<void> _worker(Directory parent) async {
  final request = File('${parent.path}/$_requestName');
  final phase =
      (jsonDecode(await request.readAsString())
              as Map<String, dynamic>)['phase']
          as String;
  if (!_phases.contains(phase)) throw StateError('未知双库验收阶段');
  final root = Directory('${parent.path}/$_fixtureName/$phase');
  final bundle = await _open(root);
  final ready = File('${root.path}/ready.json');

  Never pauseAtBoundary() {
    final temp = File('${ready.path}.tmp');
    temp.writeAsStringSync(
      jsonEncode({'pid': pid, 'phase': phase}),
      flush: true,
    );
    temp.renameSync(ready.path);
    // 在真实事务提交边界阻塞本进程，由独立控制进程强制终止。
    sleep(const Duration(seconds: 90));
    throw StateError('验收控制进程没有终止故障进程');
  }

  try {
    if (phase != 'before-decision') {
      final afterLibrary = phase == 'after-library';
      final engine = afterLibrary
          ? bundle.userState.engine
          : bundle.library.engine;
      final operation = afterLibrary
          ? 'BEFORE INSERT ON main.konata_pair_applied'
          : 'BEFORE DELETE ON main.konata_pair_decision';
      engine.runTransaction((tx) {
        tx.rawDatabase.createFunction(
          functionName: 'konata_audit_pause',
          function: (_) => pauseAtBoundary(),
          directOnly: false,
        );
        tx.execute(
          'CREATE TEMP TRIGGER konata_audit_boundary $operation '
          'BEGIN SELECT konata_audit_pause(); END;',
        );
      });
    }
    bundle.runRecoverableWrite((library, user) {
      library.execute(
        "UPDATE works SET title='after' WHERE id=?;",
        [_work.value],
        {'works'},
      );
      user.execute(
        "UPDATE sync_meta SET meta_value='after' WHERE meta_key=?;",
        [_meta],
        {'sync_meta'},
      );
      if (phase == 'before-decision') pauseAtBoundary();
    });
    throw StateError('未命中双库提交边界');
  } catch (error) {
    await File(
      '${root.path}/error',
    ).writeAsString(error.runtimeType.toString(), flush: true);
    rethrow;
  } finally {
    await bundle.close();
  }
}

@pragma('vm:entry-point')
Future<void> dualWalCrashAuditWorker() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!Platform.isAndroid || _processName(pid) != _process) {
    throw StateError('不是独立双库验收进程');
  }
  await _worker(await _sandbox());
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Android 双库独立进程强制终止及恢复', (tester) async {
    final parent = await _sandbox();
    final root = Directory('${parent.path}/$_fixtureName');
    final request = File('${parent.path}/$_requestName');
    expect(root.existsSync(), isFalse);
    expect(request.existsSync(), isFalse);
    await root.create();
    int? workerPid;
    try {
      for (final phase in _phases) {
        final fixture = await Directory('${root.path}/$phase').create();
        final seed = await _open(fixture);
        try {
          seed.library.works.upsert(
            const WorkRecord(id: _work, title: 'before'),
          );
          seed.userState.syncMeta.put(_meta, 'before', updatedAtMs: 1);
        } finally {
          await seed.close();
        }
        const libraryUri = String.fromEnvironment(
          'KONATA_DUAL_WAL_CRASH_LIBRARY',
        );
        expect(libraryUri, startsWith('file:'));
        await request.writeAsString(
          jsonEncode({'phase': phase, 'library': libraryUri}),
          flush: true,
        );
        final ready = File('${fixture.path}/ready.json');
        final error = File('${fixture.path}/error');
        await _until(
          () => ready.existsSync() || error.existsSync(),
          '故障进程没有到达指定双库提交边界',
        );
        expect(error.existsSync(), isFalse);
        final state =
            jsonDecode(await ready.readAsString()) as Map<String, dynamic>;
        expect(state['phase'], phase);
        final candidatePid = state['pid'] as int;
        expect(candidatePid, isNot(pid));
        expect(_processName(candidatePid), _process);
        workerPid = candidatePid;
        expect(Process.killPid(candidatePid, ProcessSignal.sigkill), isTrue);
        await _until(
          () => !Directory('/proc/$candidatePid').existsSync(),
          '故障进程没有退出',
        );
        workerPid = null;

        final paths = PortableStorageRootService(
          overrideRootPath: fixture.path,
        );
        final libraryPath = await paths.resolveDatabaseFilePath(
          StoragePathNames.libraryDbFile,
        );
        final userPath = await paths.resolveDatabaseFilePath(
          StoragePathNames.userStateDbFile,
        );
        final lib = LibraryDatabase.openFile(libraryPath);
        final user = UserStateDatabase.openFile(userPath);
        final expected = phase == 'before-decision' ? 'before' : 'after';
        try {
          expect(lib.works.findById(_work)?.title, expected);
          expect(
            user.syncMeta.get(_meta)?.value,
            phase == 'after-user' ? 'after' : 'before',
          );
          expect(
            lib.engine.select('SELECT * FROM konata_pair_decision;'),
            hasLength(phase == 'before-decision' ? 0 : 1),
          );
          expect(
            user.engine.select('SELECT * FROM konata_pair_applied;'),
            hasLength(phase == 'after-user' ? 1 : 0),
          );
        } finally {
          await user.close();
          await lib.close();
        }

        List<Object?>? markers;
        for (var attempt = 0; attempt < 2; attempt++) {
          final restored = await _open(fixture);
          try {
            expect(restored.library.works.findById(_work)?.title, expected);
            expect(restored.userState.syncMeta.get(_meta)?.value, expected);
            expect(
              restored.library.engine.select(
                'SELECT * FROM konata_pair_decision;',
              ),
              isEmpty,
            );
            final tokens = restored.userState.engine
                .select('SELECT * FROM konata_pair_applied;')
                .map((row) => row['token'])
                .toList();
            expect(tokens, hasLength(phase == 'before-decision' ? 0 : 1));
            if (markers != null) expect(tokens, markers);
            markers = tokens;
            expect(restored.isCacheOpen, isFalse);
            for (final engine in [
              restored.library.engine,
              restored.userState.engine,
            ]) {
              expect(
                engine.select('PRAGMA integrity_check;').single.columnAt(0),
                'ok',
              );
              expect(engine.select('PRAGMA foreign_key_check;'), isEmpty);
              expect(
                engine.select('PRAGMA journal_mode;').single.columnAt(0),
                'wal',
              );
            }
          } finally {
            await restored.close();
          }
        }
        debugPrint(
          'ANDROID_DUAL_WAL_CRASH_EVIDENCE=${jsonEncode({'phase': phase, 'ownerPid': candidatePid, 'controllerPid': pid, 'ownerKilled': true, 'durableStateBeforeRecovery': true, 'recovered': true, 'repeatedOpenIdempotent': true, 'integrityCheck': true, 'cacheLazy': true})}',
        );
      }
    } finally {
      final remaining = workerPid;
      if (remaining != null && _processName(remaining) == _process) {
        Process.killPid(remaining, ProcessSignal.sigkill);
      }
      if (request.existsSync()) await request.delete();
      // 隔离包由硬件门禁清理，保留失败现场供定位。
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
