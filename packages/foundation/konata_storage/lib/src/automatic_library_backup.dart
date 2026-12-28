import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'engine/recoverable_pair_commit.dart';
import 'konata_database_bundle.dart';

/// 本机双库安全副本。独立于跨设备同步，不包含凭据、媒体文件或图片缓存。
abstract final class AutomaticLibraryBackup {
  static const _files = [StoragePathNames.libraryDbFile, StoragePathNames.userStateDbFile];
  static const _manifest = 'konata-backup.json';
  static final _name = RegExp(r'^pair-[0-9]{16}$');
  static final _running = <String, Future<String?>>{};

  /// 每天首次使用时创建，删除媒体源等高风险操作前可强制建立新副本。
  static Future<String?> ensure(KonataDatabaseBundle databases, {bool force = false}) async {
    final library = databases.library.engine.filePath;
    final user = databases.userState.engine.filePath;
    if (library == null || user == null) return null;
    final active = _running[library];
    if (active != null) {
      if (!force) return active;
      await active;
      return ensure(databases, force: true);
    }
    final task = _start(library, user, force);
    _running[library] = task;
    try {
      return await task;
    } finally {
      final _ = _running.remove(library);
    }
  }

  /// 自动备份失败不能阻止应用启动或覆盖已有副本。
  static Future<void> onStartup(KonataDatabaseBundle databases, DiagnosticLogPort log) async {
    try {
      await ensure(databases);
    } catch (error, stack) {
      log.logError(
        subsystem: DiagnosticSubsystem.app,
        code: 'LIBRARY_BACKUP_FAILED',
        message: '媒体库自动备份失败，已保留旧副本',
        error: error,
        stackTrace: stack,
        severity: DiagnosticSeverity.warn,
        source: 'AutomaticLibraryBackup.onStartup',
      );
    }
  }

  static Future<String?> _start(String library, String user, bool force) =>
      Isolate.run(() => _create(library, user, force));

  static Future<String> _digest(File file) async => (await sha256.bind(file.openRead()).first).toString();

  /// 只将本程序生成、结构完整且校验和相符的目录计入轮换。
  static Future<bool> _verified(Directory dir) async {
    if (!_name.hasMatch(p.basename(dir.path))) return false;
    try {
      final entries = dir.listSync(followLinks: false);
      if (entries.length != 3 ||
          !entries.every((e) => e is File && [..._files, _manifest].contains(p.basename(e.path)))) {
        return false;
      }
      final manifest = File(p.join(dir.path, _manifest));
      if (manifest.lengthSync() > 1024) return false;
      final data = jsonDecode(manifest.readAsStringSync());
      if (data is! Map || data['pair'] != p.basename(dir.path)) return false;
      for (final name in _files) {
        if (data[name] != await _digest(File(p.join(dir.path, name)))) return false;
      }
      return true;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  static Future<String?> _create(String library, String user, bool force) async {
    final root = Directory(p.join(p.dirname(p.dirname(library)), 'auto-backups'));
    await root.create(recursive: true);
    if (FileSystemEntity.typeSync(root.path, followLinks: false) != FileSystemEntityType.directory) {
      throw StateError('自动备份路径不是普通目录');
    }
    final now = DateTime.now();
    final existing =
        root
            .listSync(followLinks: false)
            .whereType<Directory>()
            .where((d) => _name.hasMatch(p.basename(d.path)))
            .toList()
          ..sort((a, b) => b.path.compareTo(a.path));
    if (!force) {
      for (final dir in existing) {
        final time = DateTime.fromMicrosecondsSinceEpoch(int.parse(p.basename(dir.path).substring(5)));
        final age = now.difference(time);
        if (age >= const Duration(days: 1)) break;
        if (!age.isNegative && await _verified(dir)) return dir.path;
      }
    }
    final name = 'pair-${now.microsecondsSinceEpoch}';
    final staging = await root.createTemp('.building-');
    var published = false;
    try {
      final copied = await _copyPair(library, user, staging, includeSources: force);
      if (!copied) return null;
      final manifest = <String, String>{'pair': name};
      for (final db in _files) {
        manifest[db] = await _digest(File(p.join(staging.path, db)));
      }
      await File(p.join(staging.path, _manifest)).writeAsString(jsonEncode(manifest), flush: true);
      final result = await staging.rename(p.join(root.path, name));
      published = true;
      var kept = 1;
      for (final dir in existing) {
        if (!await _verified(dir) || ++kept <= 3) continue;
        for (final file in [..._files, _manifest]) {
          await File(p.join(dir.path, file)).delete();
        }
        await dir.delete();
      }
      return result.path;
    } finally {
      if (!published && staging.existsSync()) await staging.delete(recursive: true);
    }
  }

  static Future<bool> _copyPair(String library, String user, Directory staging, {required bool includeSources}) async {
    final sources = <Database>[];
    try {
      for (final path in [library, user]) {
        sources.add(sqlite3.open(path, mode: OpenMode.readOnly));
      }
      // 先固定两库的只读视图。两次读取间若存在跨库提交，拒绝发布混合版本。
      int version(Database db) => db.select('PRAGMA data_version').single.columnAt(0) as int;
      final before = sources.map(version).toList();
      for (final db in sources) {
        db.execute('BEGIN');
        db.select('SELECT count(*) FROM sqlite_schema');
      }
      if (sources.first.select('SELECT 1 FROM ${RecoverablePairCommit.decisionTable} LIMIT 1').isNotEmpty) {
        throw StateError('双库提交尚未完成，稍后重试备份');
      }
      // 日常空库不轮换。主动删除或恢复之前，尚未扫描的来源配置也需要保留。
      if (sources.first.select('SELECT 1 FROM works LIMIT 1').isEmpty &&
          sources.last.select('SELECT 1 FROM playback_records LIMIT 1').isEmpty &&
          (!includeSources ||
              sources.first.select('SELECT 1 FROM media_sources WHERE deleted_at_ms IS NULL LIMIT 1').isEmpty)) {
        return false;
      }
      // 先复制较小的用户库，缩短需要防止观看进度变化的窗口。
      for (final i in [1, 0]) {
        final dest = sqlite3.open(p.join(staging.path, _files[i]));
        try {
          final clock = Stopwatch()..start();
          await for (final _ in sources[i].backup(dest, nPage: -1)) {
            if (clock.elapsed > const Duration(seconds: 30)) throw StateError('数据库备份超时');
          }
          dest.execute('PRAGMA journal_mode = DELETE');
          if (dest.select('PRAGMA quick_check').single.columnAt(0) != 'ok') throw StateError('数据库备份校验失败');
        } finally {
          dest.close();
        }
        sources[i].execute('ROLLBACK');
        if (version(sources[i]) != before[i]) throw StateError('备份期间数据库发生变更，稍后重试');
      }
      return true;
    } finally {
      for (final db in sources) {
        db.close();
      }
    }
  }
}
