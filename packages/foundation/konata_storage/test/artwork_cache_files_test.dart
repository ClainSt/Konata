import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late PhotosStorage store;
  late Directory folder;
  const owner = 'media';
  const sub = PhotoSubfolder.posters;
  const key = 'paint';
  final digest = PhotosStorage.shortDigest(key);
  final bytes = Uint8List.fromList([9, 8, 7]);
  Future<Uint8List?> read() =>
      store.readArtwork(workId: owner, subfolder: sub, cacheKey: key);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('konata-art-');
    store = PhotosStorage(overrideRoot: root);
    folder = await store.resolveSubfolderDirectory(owner, sub);
    folder.createSync(recursive: true);
  });
  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('磁盘读取只命中已发布的完整文件，排除临时、备份与同前缀文件', () async {
    for (final suffix in [
      '.jpg.part.99',
      '.png.bak.2',
      '-copy.jpg',
      'another.webp',
      '.txt',
    ]) {
      File(p.join(folder.path, '$digest$suffix')).writeAsBytesSync([1]);
    }
    expect(await read(), isNull);
    File(p.join(folder.path, '$digest.webp')).writeAsBytesSync(bytes);
    expect(await read(), bytes);
  });

  test('同一缓存键换格式时优先读取最近完整图片，目录重开也保持一致', () async {
    final older = File(p.join(folder.path, '$digest.jpg'))
      ..writeAsBytesSync([1]);
    final newer = File(p.join(folder.path, '$digest.png'))
      ..writeAsBytesSync([2]);
    older.setLastModifiedSync(DateTime.utc(2015));
    newer.setLastModifiedSync(DateTime.utc(2022));
    expect(await read(), [2]);
    older.setLastModifiedSync(DateTime.utc(2024));
    expect(await read(), [1]);
    store = PhotosStorage(overrideRoot: root);
    expect(await read(), [1]);
  });

  test('缓存扩展名须为单一图片格式，不能改变作品子目录', () async {
    for (final ext in [
      'png/../unexpected.jpg',
      '../x.png',
      r'png\child.jpg',
      '.png.part.123',
    ]) {
      await expectLater(
        store.writeArtwork(
          workId: owner,
          subfolder: sub,
          cacheKey: key,
          bytes: bytes,
          extension: ext,
        ),
        throwsArgumentError,
      );
      await expectLater(
        store.saveCustomArtwork(
          workId: owner,
          subfolder: sub,
          bytes: bytes,
          extension: ext,
        ),
        throwsArgumentError,
      );
    }
    expect(folder.listSync(), isEmpty);
  });

  test('图片内存键按作品、子目录及远程键分别隔离', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    await cache.write(
      'tag|thumbnails|asset',
      bytes,
      owner: owner,
      subfolder: sub,
    );
    expect(
      await cache.read(
        'asset',
        owner: 'media|posters|tag',
        subfolder: PhotoSubfolder.thumbnails,
      ),
      isNull,
    );
    expect(
      await cache.read('tag|thumbnails|asset', owner: owner, subfolder: sub),
      bytes,
    );
  });

  test('小片段不会连带保留大缓冲区，超预算写入不驱逐无关热点', () async {
    final cache = ArtworkDiskCache(photosStorage: store, maxMemoryBytes: 128);
    final full = Uint8List(1024 * 1024)..setAll(42, bytes);
    await cache.write('small', Uint8List.sublistView(full, 42, 45));
    final cached = await cache.read('small');
    expect(
      cached!.buffer.lengthInBytes,
      lessThanOrEqualTo(cache.currentMemoryBytes),
    );
    await cache.write('large', Uint8List(4096));
    expect(await cache.read('small'), bytes);
    expect(await cache.read('large'), isNull);
    expect(cache.memoryEntryCount, 1);
  });

  test('已缓存的小图被大图替换后不再读取旧内存字节', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    final full = Uint8List(600 * 1024)..[0] = 88;
    await cache.write(key, bytes, owner: owner, subfolder: sub);
    await cache.write(key, full, owner: owner, subfolder: sub);
    final hit = await cache.read(key, owner: owner, subfolder: sub);
    expect(hit!.length, full.length);
    expect(hit.first, 88);
  });

  test('分类或作品目录清理后不再显示已清理图片的内存版本', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    await cache.write(key, bytes, owner: owner, subfolder: sub);
    expect(await store.clearCategories({PhotoStorageCategory.posters}), 1);
    expect(await cache.read(key, owner: owner, subfolder: sub), isNull);
    await cache.write(key, bytes, owner: owner, subfolder: sub);
    await store.deleteWorkPhotos(owner);
    expect(await cache.read(key, owner: owner, subfolder: sub), isNull);
  });
  test('旧下载不能在清理后重建已删作品，新请求和无关预览不受影响', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    await cache.write('preview', bytes);
    await cache.write(key, bytes, owner: owner, subfolder: sub);
    final request = cache.captureRequestScope();
    await store.deleteWorkPhotos(owner);
    expect(cache.memoryEntryCount, 1);
    expect(cache.currentMemoryBytes, bytes.length);
    expect(await request.read(key, owner: owner, subfolder: sub), isNull);
    await request.write('late', bytes, owner: owner, subfolder: sub);
    expect(folder.existsSync(), isFalse);
    expect(await cache.read('preview'), bytes);
    await cache.write(key, bytes, owner: owner, subfolder: sub);
    expect(await read(), bytes);
  });

  test('清理某部作品的海报不打断其他作品或同部剧照，首次未落盘也生效', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    final request = cache.captureRequestScope();
    await store.clearCategories({PhotoStorageCategory.posters}, workId: owner);
    await request.write(key, bytes, owner: owner, subfolder: sub);
    expect(await read(), isNull);
    await request.write(key, bytes, owner: 'other', subfolder: sub);
    await request.write(
      key,
      bytes,
      owner: owner,
      subfolder: PhotoSubfolder.thumbnails,
    );
    expect(cache.memoryEntryCount, 2);
    await store.deleteWorkPhotos('removed');
    await request.write(key, bytes, owner: 'removed', subfolder: sub);
    expect(await cache.read(key, owner: 'removed', subfolder: sub), isNull);
    expect(await cache.read(key, owner: 'other', subfolder: sub), bytes);
    expect(
      await cache.read(key, owner: owner, subfolder: PhotoSubfolder.thumbnails),
      bytes,
    );
  });

  test('按目录勾选清理只让目标分类的旧请求失效', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    await cache.write(key, bytes, owner: owner, subfolder: sub);
    await cache.write(key, bytes, owner: 'peer', subfolder: sub);
    final request = cache.captureRequestScope();
    await store.clearSelectedCategories(
      {PhotoStorageCategory.posters},
      workDirKeys: {p.basename(folder.parent.path)},
    );
    await request.write(key, bytes, owner: owner, subfolder: sub);
    expect(await read(), isNull);
    expect(await request.read(key, owner: 'peer', subfolder: sub), bytes);
    expect(cache.memoryEntryCount, 1);
  });
  test('早先的图片驱逐回调晚完成，不能覆盖更新的同键内存结果', () async {
    final entered = Completer<void>();
    final resume = Completer<void>();
    store = PhotosStorage(
      overrideRoot: root,
      onEvictImageFile: (file) async {
        if (entered.isCompleted) return;
        entered.complete();
        await resume.future;
      },
    );
    final cache = ArtworkDiskCache(photosStorage: store);
    final first = cache.write(key, bytes, owner: owner, subfolder: sub);
    final updated = Uint8List.fromList([12, 24]);
    try {
      await entered.future.timeout(const Duration(seconds: 5));
      await cache.write(key, updated, owner: owner, subfolder: sub);
    } finally {
      resume.complete();
      await first;
    }
    expect(await cache.read(key, owner: owner, subfolder: sub), updated);
    expect(await read(), updated);
  });

  test('低门槛离线读取后再按相同海报尺寸读取，仍能命中已持久化大图', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    const path = 'w500_/t.png';
    await cache.write(path, bytes, owner: owner, subfolder: sub, quality: 2);
    cache.clearMemoryCache();
    expect(await cache.read(path, owner: owner, subfolder: sub), bytes);
    expect(
      await cache.read(path, owner: owner, subfolder: sub, minimumQuality: 2),
      bytes,
    );
  });

  test('清理发生在异步定位目录期间，旧任务不能再次发布', () async {
    final cache = ArtworkDiskCache(photosStorage: store);
    final pending = cache.write(key, bytes, owner: owner, subfolder: sub);
    await store.clearCategories({PhotoStorageCategory.posters}, workId: owner);
    await pending;
    expect(await read(), isNull);
    expect(cache.memoryEntryCount, 0);
  });
}
