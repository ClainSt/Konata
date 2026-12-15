import 'dart:io';
import 'dart:isolate';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late PhotosStorage store;
  const source = 'left';
  const target = 'right';
  Future<File> picture(String work, String name, List<int> bytes) async {
    final sub = await store.resolveSubfolderDirectory(
      work,
      PhotoSubfolder.posters,
    );
    sub.createSync(recursive: true);
    return File(p.join(sub.path, name))..writeAsBytesSync(bytes);
  }

  Future<void> merge() =>
      store.mergeWorkPhotos(sourceWorkId: source, targetWorkId: target);
  setUp(() async {
    root = await Directory.systemTemp.createTemp('konata-photo-move-');
    store = PhotosStorage(overrideRoot: root);
  });
  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('作品标识与另一作品编码标签相同，禁止原地清空图片目录', () async {
    const raw = 'media:complex/path';
    final alias = PhotosStorage.encodeWorkIdTag(raw);
    final image = await picture(raw, 'custom_1.png', [1, 2]);
    await store.mergeWorkPhotos(sourceWorkId: raw, targetWorkId: alias);
    expect(image.readAsBytesSync(), [1, 2]);
  });
  test('同名自选图内容不同，报告冲突并保留两份原图', () async {
    final first = await picture(source, 'custom_150000.png', [1, 2]);
    final second = await picture(target, 'custom_150000.png', [2, 1]);
    await expectLater(merge(), throwsA(isA<FileSystemException>()));
    expect(first.readAsBytesSync(), [1, 2]);
    expect(second.readAsBytesSync(), [2, 1]);
  });
  test('同名自选图内容一致可以去重，其他图片完整转移', () async {
    final first = await picture(source, 'custom_150000.png', [8, 2]);
    final second = await picture(target, 'custom_150000.png', [8, 2]);
    await picture(source, 'custom_190000.png', [3]);
    await merge();
    expect(first.parent.parent.existsSync(), isFalse);
    expect(second.readAsBytesSync(), [8, 2]);
    expect(
      File(p.join(second.parent.path, 'custom_190000.png')).readAsBytesSync(),
      [3],
    );
  });
  test('作品清理等待驱逐时替换目录，不删除新作品和新加入的文件', () async {
    final first = await picture(source, 'custom_one.png', [1]);
    final work = first.parent.parent;
    store = PhotosStorage(
      overrideRoot: root,
      onEvictImageFile: (file) async {
        work.renameSync(p.join(root.path, 'parked'));
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync([9, 8, 7]);
      },
    );
    await expectLater(
      store.deleteWorkPhotos(source),
      throwsA(isA<FileSystemException>()),
    );
    expect(first.readAsBytesSync(), [9, 8, 7]);
  });
  test('作品清理等待驱逐时目录内新增了图片，拒绝清空未观察到的文件', () async {
    final first = await picture(source, 'custom_one.png', [1]);
    final another = File(p.join(first.parent.path, 'new.png'));
    store = PhotosStorage(
      overrideRoot: root,
      onEvictImageFile: (file) async {
        another.writeAsBytesSync([4]);
      },
    );
    await expectLater(
      store.deleteWorkPhotos(source),
      throwsA(isA<FileSystemException>()),
    );
    expect(another.readAsBytesSync(), [4]);
  });
  test('逐文件合并遇到仍在写入的临时文件时保留原路径', () async {
    final temp = await picture(source, 'a.jpg.part.10', [2, 3]);
    final peer = await picture(target, 'b.jpg', [4]);
    await expectLater(merge(), throwsA(isA<FileSystemException>()));
    expect(temp.readAsBytesSync(), [2, 3]);
    expect(peer.readAsBytesSync(), [4]);
  });
  test('重命名至已有目录时发现同名非缓存文件，不能静默丢弃', () async {
    final original = await picture(source, 'info.txt', [7]);
    final other = File(p.join(root.path, '新标题 [left]', 'posters', 'info.txt'));
    other.parent.createSync(recursive: true);
    other.writeAsBytesSync([6]);
    await expectLater(
      store.renameWorkFolderIfNeeded(source, '新标题'),
      throwsA(isA<FileSystemException>()),
    );
    expect(original.readAsBytesSync(), [7]);
    expect(other.readAsBytesSync(), [6]);
  });
  test('移出作品只清理可重建缓存，保留手选原图、备注及非标准子目录', () async {
    final custom = await picture(source, 'custom_1700111222.png', [1, 2, 3]);
    final note = await picture(source, 'notes.txt', [5]);
    final cache = await picture(source, '2047915976452edc4cb2.bin', [4]);
    final side = Directory(p.join(custom.parent.parent.path, '手动收集'))
      ..createSync();
    final extra = File(p.join(side.path, '绘图.png'))..writeAsBytesSync([6]);
    await store.deleteWorkPhotos(source);
    expect(custom.readAsBytesSync(), [1, 2, 3]);
    expect(note.readAsBytesSync(), [5]);
    expect(extra.readAsBytesSync(), [6]);
    expect(cache.existsSync(), isFalse);
    await store.deleteWorkPhotos(source);
    expect(custom.readAsBytesSync(), [1, 2, 3]);
  });
  test('未完成的缓存写入不会随作品名切换转移到新目录', () async {
    final temp = await picture(source, 'a.jpg.part.3', [1, 2]);
    await expectLater(
      store.renameWorkFolderIfNeeded(source, '新标题'),
      throwsA(isA<FileSystemException>()),
    );
    expect(temp.readAsBytesSync(), [1, 2]);
  });
  test('驱逐回调可以持有主线程独有的资源，后台任务不捕获回调', () async {
    final handle = ReceivePort();
    addTearDown(handle.close);
    final events = <String>[];
    final sub = handle.listen((message) => events.add(message as String));
    addTearDown(sub.cancel);
    final file = await picture(source, 'ep.jpg', [3]);
    store = PhotosStorage(
      overrideRoot: root,
      onEvictImageFile: (entity) async {
        handle.sendPort.send(entity.path);
      },
    );
    await store.deleteWorkPhotos(source);
    await Future<void>.delayed(Duration.zero);
    expect(file.existsSync(), isFalse);
    expect(events, [file.path]);
  });
}
