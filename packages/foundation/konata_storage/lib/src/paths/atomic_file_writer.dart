import 'dart:developer' as developer;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// 跨平台同卷原子替换落盘工具（兼容既有目标文件覆盖与并发占用重试）。
///
/// 针对桌面端目标缓存文件已存在或短时被并发句柄占用的场景：
/// 1. 优先执行同卷重命名原子发布；
/// 2. 目标已存在导致文件系统异常时，先将旧目标挪至同卷备份路径再原子发布新文件，
///    成功即删除备份，失败即回滚还原旧目标，严禁留下半包文件或丢失原有可用缓存；
/// 3. 遇短时共享冲突时最多退避重试两次。
abstract final class AtomicFileWriter {
  /// 每次发布前复核临时文件完整性，异步清理或换图后可通过 [canPublish] 终止重试。
  static Future<void> replaceFile(
    File partFile,
    File targetFile, {
    int? expectedLength,
    bool Function()? canPublish,
  }) async {
    if (p.equals(p.absolute(partFile.path), p.absolute(targetFile.path))) {
      throw const FileSystemException('临时文件与目标文件不能相同');
    }

    void verify() {
      if (canPublish?.call() == false) {
        throw const FileSystemException('已取消文件发布');
      }
      if (FileSystemEntity.typeSync(partFile.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FileSystemException('临时文件不存在或类型不符', partFile.path);
      }
      if (expectedLength != null &&
          File(partFile.path).lengthSync() != expectedLength) {
        throw FileSystemException('临时文件长度与预期不符', partFile.path);
      }
      final targetType = FileSystemEntity.typeSync(
        targetFile.path,
        followLinks: false,
      );
      if (targetType != FileSystemEntityType.notFound &&
          targetType != FileSystemEntityType.file) {
        throw FileSystemException('目标路径不是普通文件', targetFile.path);
      }
    }

    const retryDelaysMs = <int>[0, 20, 60];
    FileSystemException? lastError;

    for (var attempt = 0; attempt < retryDelaysMs.length; attempt++) {
      if (retryDelaysMs[attempt] > 0) {
        await Future<void>.delayed(
          Duration(milliseconds: retryDelaysMs[attempt]),
        );
      }

      verify();
      try {
        await partFile.rename(targetFile.path);
        return;
      } on FileSystemException catch (err) {
        lastError = err;
        // 仅文件系统明确拒绝覆盖时才移动旧文件。共享冲突、磁盘异常和临时文件消失只重试。
        final code = err.osError?.errorCode;
        final existsError = Platform.isWindows
            ? code == 80 || code == 183
            : code == 17;
        if (!existsError || !targetFile.existsSync()) continue;
        verify();
        // 目标文件已存在时使用备份挪位、原子发布与清理备份流程，失败自动回滚。
        final backupFile = File(
          '${targetFile.path}.bak.${DateTime.now().microsecondsSinceEpoch}_$attempt',
        );
        var movedOldToBackup = false;
        try {
          await targetFile.rename(backupFile.path);
          movedOldToBackup = true;
          verify();
          await partFile.rename(targetFile.path);
          movedOldToBackup = false;
          if (backupFile.existsSync()) {
            await backupFile.delete().catchError((_) => backupFile);
          }
          return;
        } on FileSystemException catch (swapErr) {
          lastError = swapErr;
        } finally {
          if (movedOldToBackup &&
              !targetFile.existsSync() &&
              backupFile.existsSync()) {
            try {
              await backupFile.rename(targetFile.path);
            } on FileSystemException catch (error) {
              developer.log(
                '回滚旧目标文件失败',
                name: 'konata.atomic_file_writer',
                error: error,
              );
            }
          }
        }
      }
    }

    // 仅在发布重试耗尽时逐块核对内容，正常写入不额外读取文件。
    if (expectedLength != null &&
        expectedLength > 0 &&
        targetFile.existsSync()) {
      verify();
      final part = File(partFile.path);
      final before = targetFile.statSync();
      if (before.size == expectedLength) {
        final desired = await sha256.bind(part.openRead()).single;
        final actual = await sha256.bind(targetFile.openRead()).single;
        verify();
        final after = targetFile.statSync();
        if (desired == actual &&
            before.size == after.size &&
            before.modified == after.modified &&
            before.changed == after.changed) {
          await part.delete().catchError((_) => part);
          return;
        }
      }
    }

    throw lastError ?? FileSystemException('同卷原子替换目标文件失败', targetFile.path);
  }
}
