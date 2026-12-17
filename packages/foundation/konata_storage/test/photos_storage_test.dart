import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _MeasuredRoot implements Directory {
  _MeasuredRoot(this.root);
  final Directory root;
  int enumerations = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  String get path => root.path;
  @override
  Directory get absolute => root.absolute;
  @override
  bool existsSync() => root.existsSync();
  @override
  FileStat statSync() => root.statSync();
  @override
  String resolveSymbolicLinksSync() => root.resolveSymbolicLinksSync();

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) {
    enumerations++;
    return root.list(recursive: recursive, followLinks: followLinks);
  }

  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) {
    enumerations++;
    return root.listSync(recursive: recursive, followLinks: followLinks);
  }
}

void main() {
  test('整批海报首次读取与陆续落盘共用一次目录枚举，外部更名后仍能定位原图', () async {
    final root = await Directory.systemTemp.createTemp('konata_photo_index_');
    addTearDown(() => root.delete(recursive: true));
    final measured = _MeasuredRoot(root);
    final store = PhotosStorage(overrideRoot: measured);
    const folder = PhotoSubfolder.posters;
    const key = 'cover';
    final ids = [for (var i = 0; i < 24; i++) 'work_$i'];
    Future<Uint8List?> read(String id) => store.readArtwork(workId: id, subfolder: folder, cacheKey: key);
    expect(await Future.wait(ids.take(8).map(read)), everyElement(isNull));
    expect(root.listSync(), isEmpty);
    for (final (i, id) in ids.indexed) {
      expect(await read(id), isNull);
      await store.writeArtwork(workId: id, subfolder: folder, cacheKey: key, bytes: Uint8List.fromList([i]));
    }
    expect(measured.enumerations, 1);
    final old = await store.resolveWorkDirectory(ids.first);
    final moved = old.renameSync(p.join(root.path, '外部更新 [${ids.first}]'));
    expect(await read(ids.first), [0]);
    expect((await store.resolveWorkDirectory(ids.first)).path, moved.path);
    expect(await read(ids.last), [23]);
  });

  test('内存清理阻止旧磁盘读写任务回填且保留持久化图片', () async {
    final root = await Directory.systemTemp.createTemp('konata_cache_generation_');
    addTearDown(() => root.delete(recursive: true));
    final entered = Completer<void>();
    final resume = Completer<void>();
    final storage = PhotosStorage(
      overrideRoot: root,
      onEvictImageFile: (_) async {
        if (!entered.isCompleted) entered.complete();
        await resume.future;
      },
    );
    final cache = ArtworkDiskCache(photosStorage: storage);
    final bytes = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 42]);
    const owner = 'generation-owner';
    const folder = PhotoSubfolder.posters;
    final pending = cache.write('poster', bytes, owner: owner, subfolder: folder);
    try {
      await entered.future.timeout(const Duration(seconds: 5));
      cache.clearMemoryCache();
    } finally {
      resume.complete();
      await pending;
    }
    expect(cache.currentMemoryBytes, 0);
    expect(cache.memoryEntryCount, 0);
    final reading = cache.read('poster', owner: owner, subfolder: folder);
    cache.clearMemoryCache();
    expect(await reading, bytes);
    expect(cache.currentMemoryBytes, 0);
    expect(cache.memoryEntryCount, 0);
    expect(await cache.read('poster', owner: owner, subfolder: folder), bytes);
    expect(cache.currentMemoryBytes, bytes.length);
    expect(cache.memoryEntryCount, 1);
  });

  test('清理保留新旧手选图片、发布临时文件与非图片，仅按实际删除计费', () async {
    final root = await Directory.systemTemp.createTemp('konata_photo_clean_');
    addTearDown(() => root.delete(recursive: true));
    final evicted = <String>[];
    final storage = PhotosStorage(
      overrideRoot: root,
      onEvictImageFile: (file) async {
        evicted.add(file.path);
      },
    );
    final custom = await storage.saveCustomArtwork(
      workId: 'w',
      subfolder: PhotoSubfolder.backdrops,
      bytes: Uint8List.fromList([1, 2, 3]),
    );
    final dir = custom.parent;
    File make(String name) => File(p.join(dir.path, name))..writeAsBytesSync([4, 5]);
    final legacy = make('custom_1517373931191.png');
    final temporary = make('a.jpg.part.777');
    final backup = make('b.png.bak.121');
    final unrelated = make('notes.txt');
    final disposable = make('cover.jpg');
    evicted.clear();
    final cleared = await storage.clearSelectedCategories(
      {PhotoStorageCategory.backdrops},
      workDirKeys: {p.basename(dir.parent.path)},
    );
    expect(custom.existsSync(), isTrue);
    expect(custom.readAsBytesSync(), [1, 2, 3]);
    for (final keep in [legacy, temporary, backup, unrelated]) {
      expect(keep.readAsBytesSync(), [4, 5]);
    }
    expect(disposable.existsSync(), isFalse);
    expect(evicted, [disposable.path]);
    expect(cleared, (removedFiles: 1, freedBytes: 2));
    final left = await storage.computeStats();
    expect(left.totalFiles, 2);
    expect(left.totalBytes, 5);
  });

  test('清理期间同名缓存被替换，不能删除刚发布的新内容', () async {
    final root = await Directory.systemTemp.createTemp('konata_photo_replace_');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/作品 [work]/scans/01.webp')..createSync(recursive: true);
    file.writeAsBytesSync([1]);
    final storage = PhotosStorage(
      overrideRoot: root,
      onEvictImageFile: (target) async {
        target.writeAsBytesSync([2, 3]);
      },
    );
    final result = await storage.clearCategories({PhotoStorageCategory.scans});
    expect(result, 0);
    expect(file.readAsBytesSync(), [2, 3]);
  });

  test('PhotosStorage 懒创建作品目录、读写扫图与统计清理', () async {
    final tempDir = await Directory.systemTemp.createTemp('konata_photos_');
    addTearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    final evicted = <String>[];
    final storage = PhotosStorage(overrideRoot: tempDir, onEvictImageFile: (file) async => evicted.add(file.path));
    storage.cacheWorkTitle('work::86', '86 -不存在的战区-');

    // 纯只读未命中时绝不建空目录。
    final miss = await storage.readScanThumbnail(
      workId: 'work::86',
      variantId: 'v1',
      relativePath: 'Booklet/01.png',
      fileSize: 1024,
    );
    expect(miss, isNull);
    expect(tempDir.listSync(), isEmpty);

    // 编码一张合法 WebP 并落盘。
    final rgba = Uint8List(4 * 4 * 4);
    for (var i = 0; i < rgba.length; i += 4) {
      rgba[i] = 0x20;
      rgba[i + 1] = 0x80;
      rgba[i + 2] = 0xE0;
      rgba[i + 3] = 0xFF;
    }
    final webp = CompactWebpEncoder.encodeRgba(rgba: rgba, width: 4, height: 4);
    expect(webp.length, greaterThan(12));
    expect(String.fromCharCodes(webp.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(webp.sublist(8, 12)), 'WEBP');

    await storage.writeScanThumbnail(
      workId: 'work::86',
      variantId: 'v1',
      relativePath: 'Booklet/01.png',
      fileSize: 1024,
      webpBytes: webp,
    );

    final hit = await storage.readScanThumbnail(
      workId: 'work::86',
      variantId: 'v1',
      relativePath: 'Booklet/01.png',
      fileSize: 1024,
    );
    expect(hit, webp);

    final stats = await storage.computeStats();
    expect(stats.workFolderCount, 1);
    expect(stats.regenerableFiles, 1);

    final cleared = await storage.clearCategories(const <PhotoStorageCategory>{PhotoStorageCategory.scans});
    expect(cleared, 1);
    expect(evicted, hasLength(1));
  });

  test('旧刮削哈希目录可被当前公共存储发现，改名后图片仍保留', () async {
    final root = await Directory.systemTemp.createTemp('konata_legacy_tag_');
    addTearDown(() => root.delete(recursive: true));
    final store = PhotosStorage(overrideRoot: root);
    const workId = 'Work_ABC';
    const oldTag = 'workabc-7886ecf74a';
    final dir = Directory('${root.path}/旧标题 [$oldTag]/thumbnails')..createSync(recursive: true);
    final file = File('${dir.path}/still.png')..writeAsBytesSync([1, 2, 3]);
    expect(PhotosStorage.matchesWorkDirectoryTag(oldTag, workId), isTrue);
    expect(await store.readLocalWorkFile(workId: workId, subfolder: PhotoSubfolder.thumbnails, fileName: 'still.png'), [
      1,
      2,
      3,
    ]);
    await store.renameWorkFolderIfNeeded(workId, '新标题');
    expect(file.existsSync(), isFalse);
    final current = await store.resolveSubfolderDirectory(workId, PhotoSubfolder.thumbnails);
    expect(File('${current.path}/still.png').readAsBytesSync(), [1, 2, 3]);
  });
  test('兼容标签扫描保留新旧作品目录并合并全部图片', () async {
    final root = await Directory.systemTemp.createTemp('konata_tag_merge_');
    addTearDown(() => root.delete(recursive: true));
    final store = PhotosStorage(overrideRoot: root);
    const workId = 'Work_ABC';
    const legacyTag = 'workabc-7886ecf74a';
    final modern = Directory('${root.path}/当前 [$workId]/posters')..createSync(recursive: true);
    final old = Directory('${root.path}/旧版 [$legacyTag]/posters')..createSync(recursive: true);
    final unrelated = Directory('${root.path}/其他 [Work_ABCD]/posters')..createSync(recursive: true);
    File('${modern.path}/one.png').writeAsBytesSync([1]);
    File('${old.path}/two.png').writeAsBytesSync([2]);
    final protected = File('${unrelated.path}/three.png')..writeAsBytesSync([3]);
    await store.renameWorkFolderIfNeeded(workId, '合并后');
    final resolved = await store.resolveSubfolderDirectory(workId, PhotoSubfolder.posters);
    expect(File('${resolved.path}/one.png').readAsBytesSync(), [1]);
    expect(File('${resolved.path}/two.png').readAsBytesSync(), [2]);
    expect(protected.readAsBytesSync(), [3]);
    expect(modern.existsSync(), isFalse);
    expect(old.existsSync(), isFalse);
  });
  test('分类统计清理与新图片写入拒绝受管目录内的链接重定向', () async {
    final temp = await Directory.systemTemp.createTemp('konata_photo_link_guard_');
    final root = Directory('${temp.path}/photos')..createSync();
    final external = Directory('${temp.path}/external')..createSync();
    final protected = File('${external.path}/original.png')..writeAsStringSync('外部文件');
    final storage = PhotosStorage(overrideRoot: root);
    final work = await storage.resolveWorkDirectory('w_link', title: '测试');
    work.createSync(recursive: true);
    final link = Link('${work.path}/thumbnails');
    if (Platform.isWindows) {
      final result = await Process.run('cmd.exe', [
        '/c',
        'mklink',
        '/J',
        link.path.replaceAll('/', r'\'),
        external.path.replaceAll('/', r'\'),
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    } else {
      await link.create(external.path);
    }
    try {
      expect(
        await storage.listManagedCategoryFiles(
          workDirKey: work.uri.pathSegments.where((s) => s.isNotEmpty).last,
          category: PhotoStorageCategory.thumbnails,
        ),
        isEmpty,
      );
      expect((await storage.computeStats()).totalFiles, 0);
      final removed = await storage.clearSelectedCategories({PhotoStorageCategory.thumbnails});
      expect(removed.removedFiles, 0);
      expect(removed.freedBytes, 0);
      await expectLater(
        storage.saveCustomArtwork(
          workId: 'w_link',
          subfolder: PhotoSubfolder.thumbnails,
          bytes: Uint8List.fromList([1, 2, 3]),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(protected.readAsStringSync(), '外部文件');
      expect(external.listSync(), hasLength(1));
    } finally {
      if (Platform.isWindows) {
        await Process.run('cmd.exe', ['/c', 'rmdir', link.path.replaceAll('/', r'\')]);
      } else {
        await link.delete();
      }
      await temp.delete(recursive: true);
    }
  });
  test('精准清理仅允许当前作品受管子目录内的图片，保护外部与其他作品', () async {
    final temp = await Directory.systemTemp.createTemp('konata_photo_guard_');
    addTearDown(() => temp.delete(recursive: true));
    final root = Directory('${temp.path}/photos')..createSync();
    final storage = PhotosStorage(overrideRoot: root);
    final own = await storage.resolveSubfolderDirectory('w1', PhotoSubfolder.thumbnails, title: '作品甲');
    final other = await storage.resolveSubfolderDirectory('w2', PhotoSubfolder.thumbnails, title: '作品乙');
    final wrongSlot = await storage.resolveSubfolderDirectory('w1', PhotoSubfolder.backdrops);
    for (final dir in [own, other, wrongSlot]) {
      dir.createSync(recursive: true);
    }
    final external = File('${temp.path}/video_still_legacy.png')..writeAsStringSync('原始图片');
    final sibling = File('${other.path}/video_still_legacy.png')..writeAsStringSync('其他作品');
    final backdrop = File('${wrongSlot.path}/video_still_legacy.png')..writeAsStringSync('其他槽位');
    final owned = File('${own.path}/video_still_legacy.png')..writeAsStringSync('可清理缓存');
    Future<bool> remove(String path) =>
        storage.deleteManagedArtworkFile(workId: 'w1', subfolder: PhotoSubfolder.thumbnails, path: path);
    expect(await remove(external.path), isFalse);
    expect(await remove(sibling.path), isFalse);
    expect(await remove(backdrop.path), isFalse);
    expect(await remove('video_still_legacy.png'), isFalse);
    expect(await remove('${own.path}/../../../video_still_legacy.png'), isFalse);
    expect(await remove(owned.path), isTrue);
    expect(await remove(owned.path), isFalse);
    expect(external.readAsStringSync(), '原始图片');
    expect(sibling.readAsStringSync(), '其他作品');
    expect(backdrop.readAsStringSync(), '其他槽位');
    expect(owned.existsSync(), isFalse);
  });
  test('ArtworkDiskCache 区分有归属持久化与无归属纯内存 LRU', () async {
    final tempDir = await Directory.systemTemp.createTemp('konata_artcache_');
    addTearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    final storage = PhotosStorage(overrideRoot: tempDir);
    final cache = ArtworkDiskCache(photosStorage: storage);
    final pngHeader = Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02]);

    await cache.write('preview_1', pngHeader, quality: 1);
    expect(tempDir.listSync(), isEmpty);
    expect(await cache.read('preview_1'), pngHeader);

    await cache.write('w500_/poster.png', pngHeader, owner: 'work_1', subfolder: PhotoSubfolder.posters, quality: 2);
    cache.clearMemoryCache();
    expect(await cache.read('w500_/poster.png', owner: 'work_1', subfolder: PhotoSubfolder.posters), pngHeader);
  });
}
