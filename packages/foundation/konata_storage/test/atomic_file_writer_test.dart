import 'dart:io';

import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('AtomicFileWriter 支持首次原子发布与覆写既有目标文件', () async {
    final dir = await Directory.systemTemp.createTemp('konata_atomic_writer_');
    addTearDown(() async {
      if (dir.existsSync()) {
        await dir.delete(recursive: true);
      }
    });

    final target = File(p.join(dir.path, 'cache.bin'));
    final part1 = File(p.join(dir.path, 'cache.bin.part1'));
    await part1.writeAsString('v1-content');
    await AtomicFileWriter.replaceFile(part1, target);

    expect(target.existsSync(), isTrue);
    expect(part1.existsSync(), isFalse);
    expect(await target.readAsString(), 'v1-content');

    final part2 = File(p.join(dir.path, 'cache.bin.part2'));
    await part2.writeAsString('v2-updated-content');
    await AtomicFileWriter.replaceFile(part2, target);

    expect(await target.readAsString(), 'v2-updated-content');
    expect(part2.existsSync(), isFalse);
  });
  group('发布前完整性复核', () {
    late Directory dir;
    late File target;
    late File part;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('atomic_check_');
      target = File(p.join(dir.path, 'cached.jpg'))
        ..writeAsBytesSync([9, 8, 7]);
      part = File(p.join(dir.path, 'incoming.part'));
    });
    tearDown(() => dir.delete(recursive: true));

    test('未写完的临时文件不能覆盖有效目标', () async {
      part.writeAsBytesSync([1, 2]);
      await expectLater(
        AtomicFileWriter.replaceFile(part, target, expectedLength: 3),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.readAsBytesSync(), [9, 8, 7]);
      expect(part.readAsBytesSync(), [1, 2]);
      expect(dir.listSync(), hasLength(2));
    });
    test('临时文件消失后不能凭旧文件同长度判定成功', () async {
      await expectLater(
        AtomicFileWriter.replaceFile(part, target, expectedLength: 3),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.readAsBytesSync(), [9, 8, 7]);
      expect(dir.listSync(), hasLength(1));
    });
    test('多次占用后同长度不同内容仍要报告失败并保留原文件', () async {
      part.writeAsBytesSync([1, 2, 3]);
      await expectLater(
        AtomicFileWriter.replaceFile(
          _OccupiedPart(part),
          target,
          expectedLength: 3,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.readAsBytesSync(), [9, 8, 7]);
      expect(part.readAsBytesSync(), [1, 2, 3]);
      expect(dir.listSync(), hasLength(2));
    });
    test('另一写入已发布完全相同内容可安全复用', () async {
      part.writeAsBytesSync([9, 8, 7]);
      await AtomicFileWriter.replaceFile(
        _OccupiedPart(part),
        target,
        expectedLength: 3,
      );
      expect(target.readAsBytesSync(), [9, 8, 7]);
      expect(part.existsSync(), isFalse);
      expect(dir.listSync(), hasLength(1));
    });
    test('第一次共享冲突后取消发布，不再等待、替换或删除旧文件', () async {
      part.writeAsBytesSync([1, 2, 3]);
      var attempts = 0;
      final blocked = _OccupiedPart(
        part,
        onAttempt: () {
          attempts++;
        },
      );
      await expectLater(
        AtomicFileWriter.replaceFile(
          blocked,
          target,
          expectedLength: 3,
          canPublish: () => attempts == 0,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(attempts, 1);
      expect(target.readAsBytesSync(), [9, 8, 7]);
      expect(part.readAsBytesSync(), [1, 2, 3]);
    });
    test('目标已存在时重试发布失败，必须回滚原文件且不留备份', () async {
      part.writeAsBytesSync([1, 2, 3]);
      var attempts = 0;
      var observedBackup = false;
      final conflict = _OccupiedPart(
        part,
        alreadyExists: true,
        onAttempt: () {
          attempts++;
          if (!target.existsSync() &&
              dir.listSync().any((f) => f.path.contains('.bak.'))) {
            observedBackup = true;
          }
        },
      );
      await expectLater(
        AtomicFileWriter.replaceFile(conflict, target, expectedLength: 3),
        throwsA(isA<FileSystemException>()),
      );
      expect(attempts, greaterThan(1));
      expect(observedBackup, isTrue);
      expect(target.readAsBytesSync(), [9, 8, 7]);
      expect(part.readAsBytesSync(), [1, 2, 3]);
      expect(dir.listSync(), hasLength(2));
    });
    test('外部校验回调异常退出也要回滚旧文件', () async {
      part.writeAsBytesSync([1, 2, 3]);
      final conflict = _OccupiedPart(part, alreadyExists: true);
      await expectLater(
        AtomicFileWriter.replaceFile(
          conflict,
          target,
          expectedLength: 3,
          canPublish: () {
            if (!target.existsSync()) {
              throw StateError('校验器已销毁');
            }
            return true;
          },
        ),
        throwsStateError,
      );
      expect(target.readAsBytesSync(), [9, 8, 7]);
      expect(dir.listSync(), hasLength(2));
    });
    test('大文件仅末尾一个字节不同也不能误判成功', () async {
      final bytes = List<int>.filled(150000, 3);
      target.writeAsBytesSync(bytes);
      bytes.last = 4;
      part.writeAsBytesSync(bytes);
      await expectLater(
        AtomicFileWriter.replaceFile(
          _OccupiedPart(part),
          target,
          expectedLength: bytes.length,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.readAsBytesSync().last, 3);
      expect(part.readAsBytesSync().last, 4);
    });
  });
}

/// 仅模拟发布时共享冲突，内容、备份和删除走真实临时磁盘。
final class _OccupiedPart implements File {
  _OccupiedPart(this.file, {this.onAttempt, this.alreadyExists = false});
  final void Function()? onAttempt;
  final bool alreadyExists;
  final File file;
  @override
  String get path => file.path;
  @override
  Future<File> rename(String newPath) async {
    onAttempt?.call();
    throw FileSystemException(
      '模拟占用',
      path,
      alreadyExists ? OSError('文件已存在', Platform.isWindows ? 183 : 17) : null,
    );
  }

  @override
  bool existsSync() => file.existsSync();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
