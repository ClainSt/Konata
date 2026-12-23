part of 'fontinass_cloud_client.dart';

typedef _SubsetBody = ({Uint8List bytes, Digest digest, String text, AssSemanticVerificationResult verification});

// 只保存验证结论和摘要，不长期持有字幕正文或字体字节。
typedef _SubsetReceipt = ({Digest digest, AssSemanticVerificationResult verification});

/// 仅向后台传递数据，避免闭包捕获授权仓库、文件锁或播放器对象。
abstract final class _SubsetWorker {
  static const _threshold = 64 * 1024;

  static (String, String, Uint8List) _encode(String text) {
    final bytes = utf8.encode(text);
    return (sha1.convert(bytes).toString(), sha256.convert(bytes).toString(), bytes);
  }

  static Future<(String, String, Uint8List)> source(String text) =>
      text.length < _threshold ? Future.value(_encode(text)) : Isolate.run(() => _encode(text));

  static _SubsetBody _verify(String original, Uint8List bytes) {
    final digest = sha256.convert(bytes);
    final text = utf8.decode(bytes);
    return (
      bytes: bytes,
      digest: digest,
      text: text,
      verification: AssSemanticVerifier.verify(originalAss: original, subsettedAss: text),
    );
  }

  static Future<_SubsetBody> response(String original, List<Uint8List> chunks, int length) {
    if (length < _threshold && original.length < _threshold) {
      final buffer = BytesBuilder(copy: false);
      for (final chunk in chunks) {
        buffer.add(chunk);
      }
      return Future.value(_verify(original, buffer.takeBytes()));
    }
    // 一次拼接并移交，返回的原始字节直接落盘，无需把解码后的长字符串重新编码。
    final payload = TransferableTypedData.fromList(chunks);
    chunks.clear();
    return Isolate.run(() => _verify(original, payload.materialize().asUint8List()));
  }

  static Future<_SubsetBody?> read(String path, _SubsetReceipt receipt, int length) {
    if (length < _threshold) return _readFile(path, receipt, length);
    return Isolate.run(() => _readFile(path, receipt, length));
  }

  static Future<_SubsetBody?> _readFile(String path, _SubsetReceipt receipt, int length) async {
    final file = File(path);
    if (!_SubsetSessionCache._safeFolder(file.parent) || _SubsetSessionCache._type(file) != FileSystemEntityType.file) {
      return null;
    }
    // 按已检查的长度一次读取，避免多份大缓冲区。文件在读取时增减均视为未命中。
    final handle = await file.open();
    final Uint8List data;
    try {
      data = await handle.read(length + 1);
    } finally {
      await handle.close();
    }
    if (data.length != length) return null;
    // 路径绑定服务地址和原文摘要，回读字节必须与本会话已通过语义、字形检查的响应完全一致。
    if (sha256.convert(data) != receipt.digest) return null;
    return (bytes: data, digest: receipt.digest, text: utf8.decode(data), verification: receipt.verification);
  }
}

/// 一个客户端对应一次应用运行。磁盘只存字幕，已验证的内容摘要只留在当前进程内。
final class _SubsetSessionCache {
  _SubsetSessionCache(StorageRootPort root) {
    directory = _open(root);
  }

  static final _legacy = RegExp(r'^[0-9a-f]{12}_[0-9a-f]{40}\.ass(?:\.part\.\d+|\.bak\.\d+_\d+)?$');
  static final _owned = RegExp(r'^[0-9a-f]{64}\.ass(?:\.part\.\d+|\.bak\.\d+_\d+)?$');
  static final _folder = RegExp(r'^fontinass-[a-zA-Z0-9_-]{6,32}$');
  // POSIX 文件锁按进程生效，同一进程内的并行实例也要相互避让。
  static final _live = <String>{};
  late final Future<Directory> directory;
  late final RandomAccessFile _lease;
  final _verified = <String, _SubsetReceipt>{};
  bool get hasEntries => _verified.isNotEmpty;
  final _pending = <Future<void>>{};
  bool _closed = false;

  static FileSystemEntityType _type(FileSystemEntity f) => FileSystemEntity.typeSync(f.path, followLinks: false);
  static File _marker(Directory dir) => File(p.join(dir.path, '.konata-fontinass.lock'));
  static bool _safeFolder(Directory dir) =>
      _type(dir) == FileSystemEntityType.directory && _type(dir.parent) == FileSystemEntityType.directory;

  static Future<void> _deleteFile(File file) async {
    try {
      if (_type(file) == FileSystemEntityType.file) await file.delete();
    } on FileSystemException {
      // 播放器仍占用时留到下次启动重试。
    }
  }

  static Future<void> _clean(Directory dir, RandomAccessFile handle) async {
    try {
      if (!_safeFolder(dir)) return;
      await for (final item in dir.list(followLinks: false)) {
        if (item is File && _owned.hasMatch(p.basename(item.path))) await _deleteFile(item);
      }
    } finally {
      await handle.close();
    }
    if (await dir.list(followLinks: false).any((item) => item.path != _marker(dir).path)) return;
    await _deleteFile(_marker(dir));
    await dir.delete();
  }

  static Future<void> _recover(Directory dir) async {
    if (_live.contains(dir.path) || !_safeFolder(dir)) return;
    final marker = _marker(dir);
    if (_type(marker) != FileSystemEntityType.file || marker.lengthSync() != 1) return;
    final handle = await marker.open(mode: FileMode.append);
    try {
      // 非阻塞独占锁。持有者崩溃后系统自动释放，锁被占用时不动任何文件。
      await handle.lock(FileLock.exclusive, 0, 1);
    } on FileSystemException {
      await handle.close();
      return;
    }
    await _clean(dir, handle);
  }

  Future<Directory> _open(StorageRootPort root) async {
    final base = await PlaybackStoragePaths.ensureCloudSubsetDir(root);
    if (!_safeFolder(base)) throw const FileSystemException('字幕缓存目录不可信');
    await for (final item in base.list(followLinks: false)) {
      final name = p.basename(item.path);
      if (item is File && _legacy.hasMatch(name)) await _deleteFile(item);
      if (item is Directory && _folder.hasMatch(name)) {
        try {
          await _recover(item);
        } on FileSystemException {
          // 其他实例可能刚好完成清理，单个目录失败不影响本次使用。
        }
      }
    }
    final dir = await base.createTemp('fontinass-');
    _live.add(dir.path);
    try {
      _lease = await _marker(dir).open(mode: FileMode.append);
      try {
        await _lease.lock(FileLock.exclusive, 0, 1);
        await _lease.writeByte(1);
        return dir;
      } catch (_) {
        await _lease.close();
        rethrow;
      }
    } catch (_) {
      _live.remove(dir.path);
      rethrow;
    }
  }

  Future<File> fileFor(Uri endpoint, String sourceDigest) async {
    final dir = await directory;
    final key = sha256.convert(utf8.encode('$endpoint\n$sourceDigest'));
    return File(p.join(dir.path, '$key.ass'));
  }

  Future<T> _track<T>(Future<T> Function() action) async {
    final done = Completer<void>();
    _pending.add(done.future);
    try {
      return await action();
    } finally {
      _pending.remove(done.future);
      done.complete();
    }
  }

  Future<_SubsetBody?> read(File file, int limit) async {
    final receipt = _verified[file.path];
    if (_closed || receipt == null) return null;
    try {
      if (!_safeFolder(file.parent) || _type(file) != FileSystemEntityType.file) return null;
      final length = file.lengthSync();
      if (length <= 0 || length > limit) return null;
      final body = await _track(() => _SubsetWorker.read(file.path, receipt, length));
      return _closed ? null : body;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<void> write(File target, _SubsetBody body, void Function() check) => _track(() async {
    check();
    if (!_safeFolder(target.parent)) throw const FileSystemException('字幕缓存目录不可信');
    final part = File('${target.path}.part.${DateTime.now().microsecondsSinceEpoch}');
    await part.create(exclusive: true);
    try {
      await part.writeAsBytes(body.bytes, flush: true);
      await AtomicFileWriter.replaceFile(
        part,
        target,
        expectedLength: body.bytes.length,
        canPublish: () {
          check();
          return true;
        },
      );
      check();
      _verified[target.path] = (digest: body.digest, verification: body.verification);
    } finally {
      await _deleteFile(part);
    }
  });

  Future<void> dispose() async {
    _closed = true;
    try {
      final dir = await directory;
      try {
        await Future.wait(_pending);
        await _clean(dir, _lease);
      } finally {
        _live.remove(dir.path);
      }
    } on FileSystemException catch (error) {
      developer.log('字幕缓存将在下次启动重试清理', name: 'konata.fontinass_cloud_client', error: error);
    }
  }
}
