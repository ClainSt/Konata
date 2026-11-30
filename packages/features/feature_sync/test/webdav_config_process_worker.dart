import 'dart:convert';
import 'dart:io';

import 'package:feature_sync/src/data/sync_models.dart';
import 'package:feature_sync/src/data/webdav_sync_config_repository.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 独立进程共享的测试专用凭据目录，只使用合成值，不访问真实安全存储。
final class ProcessFixtureVault implements SecureStoragePort {
  ProcessFixtureVault(this.root, this.mode);

  final Directory root;
  final String mode;

  File _file(String key) {
    if (!RegExp(r'^[a-z0-9_]+$').hasMatch(key)) {
      throw ArgumentError('无效测试槽名');
    }
    return File('${root.path}/$key');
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
    if (mode == 'before-publish') exit(81);
    if (mode == 'pause') {
      stdout.writeln('STAGED');
      await stdout.flush();
      final input = await stdin
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      if (input != 'resume') throw StateError('无效测试握手');
    }
  }

  @override
  Future<void> delete(String key) async {
    if (mode == 'after-publish') exit(82);
    if (mode == 'inspect-fail-delete') {
      throw StateError('合成退役槽删除失败');
    }
    try {
      await _file(key).delete();
    } on PathNotFoundException {
      // 退役槽已经由另一个进程释放。
    }
  }

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async {
    final result = <String, String>{};
    await for (final entry in root.list(followLinks: false)) {
      if (entry is File) {
        final name = entry.uri.pathSegments.last;
        if (name.startsWith(prefix)) {
          final value = await read(name);
          if (value != null) result[name] = value;
        }
      }
    }
    return result;
  }
}

/// 在生产仓储真实发布与清理边界执行进程退出，不添加生产测试开关。
Future<void> main(List<String> args) async {
  final root = Directory(args[0]);
  final journal = args[1].startsWith('journal-');
  final mode = journal ? args[1].substring('journal-'.length) : args[1];
  final vaultDir = Directory('${root.path}/fixture-vault');
  await vaultDir.create(recursive: true);
  final db = UserStateDatabase.openFile('${root.path}/state.db');
  try {
    final vault = ProcessFixtureVault(vaultDir, mode);
    final repository = WebDavSyncConfigRepository(
      scopedPrefs: ScopedPrefsStore(db),
      secureStorage: vault,
      storageRoot: journal
          ? PortableStorageRootService(overrideRootPath: root.path)
          : null,
    );
    if (mode == 'corrupt') {
      db.scopedPrefs.upsert(
        const ScopedPrefRecord(
          namespace: 'sync_webdav_pending_credential',
          schemaVersion: 1,
          syncPolicy: SyncPolicy.deviceLocal,
          payloadJson: '{"slot":"fixture_unrelated_credential"}',
          updatedAtMs: 1,
        ),
      );
      return;
    }
    if (mode == 'inspect' || mode == 'inspect-fail-delete') {
      final config = await repository.load();
      final slots = await vault.readAllWithPrefix(
        WebDavSyncConfigRepository.passwordSecretKey,
      );
      // 输出仅含已知合成夹具的匹配结果及槽数，不输出凭据明文。
      stdout.writeln(
        jsonEncode({
          'address': config.baseUrl,
          'matches':
              config.password ==
              'fixture-${Uri.parse(config.baseUrl).pathSegments.last}',
          'slots': slots.length,
        }),
      );
      return;
    }
    final label = switch (mode) {
      'seed' => 'old',
      'winner' => 'winner',
      'pause' || 'before-publish' || 'after-publish' => 'candidate',
      _ => throw ArgumentError('未知测试阶段'),
    };
    try {
      await repository.save(
        WebDavSyncConfig(
          baseUrl: 'https://fixture.invalid/$label',
          password: 'fixture-$label',
        ),
      );
    } on WebDavConfigSaveException catch (error) {
      if (mode == 'pause' && error.requiresReload) {
        stdout.writeln('CONFLICT');
        exitCode = 73;
        return;
      }
      rethrow;
    }
    stdout.writeln('COMMITTED');
  } on WebDavConfigSaveException catch (error) {
    if (journal && error.requiresReload) {
      stdout.writeln('BUSY');
      exitCode = 74;
    } else {
      rethrow;
    }
  } finally {
    await db.close();
  }
}
