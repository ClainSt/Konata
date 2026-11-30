import 'dart:io';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 暂存意图或跨进程独占权无法确认，调用方必须停止发布与回收。
final class WebDavStageJournalException implements Exception {
  const WebDavStageJournalException(this.cause);
  final Object cause;
}

/// 本机配置发布的持久登记与进程锁；仅保存槽名，绝不保存密码。
/// 稳定锁文件不删除、不替换，所有登记读写均由同一独占句柄保护。
final class WebDavCredentialStageJournal {
  const WebDavCredentialStageJournal(this._storageRoot, this._prefs);

  final StorageRootPort _storageRoot;
  final ScopedPrefsStore _prefs;

  static const _slice = TypedPrefsSlice<String?>(
    namespace: 'sync_webdav_pending_credential',
    schemaVersion: 1,
    syncPolicy: SyncPolicy.deviceLocal,
    defaultValue: null,
    encode: _encode,
    decode: _decode,
  );

  static Map<String, Object?> _encode(String? slot) => {'slot': slot};

  static String? _decode(Map<String, Object?> json, int schema) {
    if (schema != 1 || !json.containsKey('slot')) {
      throw const FormatException('无效的 WebDAV 暂存登记');
    }
    return json['slot'] as String?;
  }

  /// 非阻塞申请进程锁。持锁进程退出后由操作系统释放，不依赖时钟或 PID。
  Future<T> runExclusive<T>(Future<T> Function() action) async {
    final RandomAccessFile handle;
    try {
      final root = await _storageRoot.ensureUserdataDirPath();
      handle = await File(
        '$root/webdav_credential_stage.lock',
      ).open(mode: FileMode.append);
    } catch (error, stack) {
      Error.throwWithStackTrace(WebDavStageJournalException(error), stack);
    }
    var failed = false;
    try {
      try {
        await handle.lock(FileLock.exclusive, 0, 1);
      } catch (error, stack) {
        Error.throwWithStackTrace(WebDavStageJournalException(error), stack);
      }
      return await action();
    } catch (_) {
      failed = true;
      rethrow;
    } finally {
      // 关闭句柄释放锁。不得用释放异常覆盖已经发生的原始业务失败。
      try {
        await handle.close();
      } catch (error, stack) {
        if (!failed) {
          Error.throwWithStackTrace(WebDavStageJournalException(error), stack);
        }
      }
    }
  }

  String? readPending() {
    try {
      return _prefs.readDeviceLocalSnapshot(_slice).value;
    } catch (error, stack) {
      Error.throwWithStackTrace(WebDavStageJournalException(error), stack);
    }
  }

  /// 先提交本机非敏感槽名，确认后才能创建安全存储值。
  void register(String slot) => _replace(expected: null, next: slot);

  /// 仅确认本次登记仍然存在时清除，不能清除其他发布者的登记。
  void clear(String slot) => _replace(expected: slot, next: null);

  void _replace({required String? expected, required String? next}) {
    try {
      final snapshot = _prefs.readDeviceLocalSnapshot(_slice);
      if (snapshot.value != expected ||
          !_prefs.writeDeviceLocalIfUnchanged(
            _slice,
            next,
            expected: snapshot.record,
          )) {
        throw StateError('WebDAV 暂存登记已变化');
      }
    } catch (error, stack) {
      Error.throwWithStackTrace(WebDavStageJournalException(error), stack);
    }
  }
}
