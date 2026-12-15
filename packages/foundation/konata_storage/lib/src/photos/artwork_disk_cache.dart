import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:konata_contracts/konata_contracts.dart';

import 'photos_storage.dart';

typedef _ArtworkGeneration = ({int memory, int cleanup});
typedef _ArtworkSlot = (String?, PhotoSubfolder?, String);

/// 基于 [PhotosStorage] 与有界内存 LRU 的纯 Dart 图片缓存实现（实现 [ArtworkCacheStore]）。
///
/// - 拥有明确归属作品（`owner`）且指定子目录的图片按作品目录落盘持久化；
/// - 无归属的候选预览图仅保留在有界内存中，绝不在磁盘建空文件夹。
final class ArtworkDiskCache implements RequestScopedArtworkCacheStore {
  /// 创建基于统一图片存储管理器的缓存实例。
  ArtworkDiskCache({
    required this.photosStorage,
    this.maxMemoryEntries = 96,
    this.maxMemoryBytes = 16 * 1024 * 1024,
  });

  /// 底层统一分作品目录存储管理器。
  final PhotosStorage photosStorage;

  /// 内存缓存最大条目数。
  final int maxMemoryEntries;

  /// 内存缓存总字节上限。
  final int maxMemoryBytes;

  static const int _maxSingleMemoryEntryBytes = 4 * 1024 * 1024;
  static const int _maxDiskBackedMemoryEntryBytes = 512 * 1024;

  final LinkedHashMap<_ArtworkSlot, ({int? quality, Uint8List bytes})> _memory =
      LinkedHashMap<_ArtworkSlot, ({int? quality, Uint8List bytes})>();
  int _memoryBytes = 0;
  int _epoch = 0;
  int _lastCleanup = 0;
  final _writing = <_ArtworkSlot, Object>{};

  _ArtworkGeneration get _generation =>
      (memory: _epoch, cleanup: photosStorage.cleanupGeneration);

  void _evictRemoved() {
    if (_lastCleanup == photosStorage.cleanupGeneration) return;
    _memory.removeWhere((slot, value) {
      final (owner, folder, _) = slot;
      if (owner == null ||
          folder == null ||
          !photosStorage.wasArtworkCleared(_lastCleanup, owner, folder)) {
        return false;
      }
      _memoryBytes -= value.bytes.length;
      return true;
    });
    _lastCleanup = photosStorage.cleanupGeneration;
  }

  /// 当前内存缓存占用字节数。
  int get currentMemoryBytes {
    _evictRemoved();
    return _memoryBytes;
  }

  /// 当前内存缓存条目数。
  int get memoryEntryCount {
    _evictRemoved();
    return _memory.length;
  }

  /// 清空内存字节缓存（磁盘图片文件保持完好）。
  void clearMemoryCache() {
    _lastCleanup = photosStorage.cleanupGeneration;
    _epoch++;
    _memory.clear();
    _memoryBytes = 0;
  }

  @override
  ArtworkCacheStore captureRequestScope() =>
      _ArtworkRequestScope(this, _generation);

  @override
  Future<Uint8List?> read(
    String key, {
    int minimumQuality = 0,
    String? owner,
    PhotoSubfolder? subfolder,
  }) => _read(
    key,
    generation: _generation,
    minimumQuality: minimumQuality,
    owner: owner,
    subfolder: subfolder,
  );

  Future<Uint8List?> _read(
    String key, {
    int minimumQuality = 0,
    String? owner,
    PhotoSubfolder? subfolder,
    required _ArtworkGeneration generation,
  }) async {
    _evictRemoved();
    final memKey = (owner, subfolder, key);
    final hit = _memory.remove(memKey);
    if (hit != null) {
      _memory[memKey] = hit;
      // 持久化图片已按尺寸分键；一次离线兜底读取的门槛并不等于图片的真实质量。
      return hit.quality == null || hit.quality! >= minimumQuality
          ? hit.bytes
          : null;
    }
    if (owner != null && owner.trim().isNotEmpty && subfolder != null) {
      final diskBytes = await photosStorage.readArtwork(
        workId: owner,
        subfolder: subfolder,
        cacheKey: key,
      );
      if (photosStorage.wasArtworkCleared(
        generation.cleanup,
        owner,
        subfolder,
      )) {
        return null;
      }
      if (diskBytes != null && diskBytes.isNotEmpty) {
        // 清理前开始的读取可以返回结果，但不能重新占用内存预算。
        if (generation.memory == _epoch &&
            !_memory.containsKey(memKey) &&
            !_writing.containsKey(memKey)) {
          _putMemory(memKey, diskBytes, quality: null);
        }
        return diskBytes;
      }
    }
    return null;
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? owner,
    int quality = 0,
    PhotoSubfolder? subfolder,
  }) => _write(
    key,
    bytes,
    generation: _generation,
    owner: owner,
    quality: quality,
    subfolder: subfolder,
  );

  Future<void> _write(
    String key,
    Uint8List bytes, {
    String? owner,
    int quality = 0,
    PhotoSubfolder? subfolder,
    required _ArtworkGeneration generation,
  }) async {
    if (bytes.isEmpty) return;
    _evictRemoved();
    final memKey = (owner, subfolder, key);
    if (owner != null && owner.trim().isNotEmpty && subfolder != null) {
      // 仅清内存时仍可落盘；删除作品或清理本分类后禁止晚到的下载重建缓存。
      if (photosStorage.wasArtworkCleared(
        generation.cleanup,
        owner,
        subfolder,
      )) {
        return;
      }
      final token = Object();
      _writing[memKey] = token;
      bool current() =>
          identical(_writing[memKey], token) &&
          !photosStorage.wasArtworkCleared(
            generation.cleanup,
            owner,
            subfolder,
          );
      try {
        await photosStorage.writeArtwork(
          workId: owner,
          subfolder: subfolder,
          cacheKey: key,
          bytes: bytes,
          extension: _detectImageExtension(bytes),
          stillCurrent: current,
        );
        if (generation.memory == _epoch && current()) {
          _putMemory(memKey, bytes, quality: quality);
        }
      } on FileSystemException {
        if (current()) rethrow;
      } finally {
        if (identical(_writing[memKey], token)) _writing.remove(memKey);
      }
      return;
    }
    if (generation.memory == _epoch) {
      _putMemory(
        memKey,
        bytes,
        quality: quality,
        limit: _maxSingleMemoryEntryBytes,
      );
    }
  }

  @override
  Future<Uint8List?> readLocalWorkFile({
    required String owner,
    required PhotoSubfolder subfolder,
    required String fileName,
  }) {
    return photosStorage.readLocalWorkFile(
      workId: owner,
      subfolder: subfolder,
      fileName: fileName,
    );
  }

  void _putMemory(
    _ArtworkSlot key,
    Uint8List bytes, {
    required int? quality,
    int limit = _maxDiskBackedMemoryEntryBytes,
  }) {
    _evictRemoved();
    final previous = _memory.remove(key);
    if (previous != null) _memoryBytes -= previous.bytes.length;
    // 即使新图超限，也要废弃同键旧图；不驱逐其他仍能命中的条目。
    if (maxMemoryEntries <= 0 ||
        bytes.length > maxMemoryBytes ||
        bytes.length > limit) {
      return;
    }
    while ((_memory.length >= maxMemoryEntries ||
            _memoryBytes + bytes.length > maxMemoryBytes) &&
        _memory.isNotEmpty) {
      final oldestKey = _memory.keys.first;
      final removed = _memory.remove(oldestKey);
      if (removed != null) {
        _memoryBytes -= removed.bytes.length;
      }
    }
    // 切片可能仅占用原始网络缓冲区的一小部分，避免小图长期持有整个缓冲区。
    final retained = bytes.buffer.lengthInBytes == bytes.lengthInBytes
        ? bytes
        : Uint8List.fromList(bytes);
    _memory[key] = (quality: quality, bytes: retained);
    _memoryBytes += retained.length;
  }

  static String _detectImageExtension(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return '.png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return '.jpg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return '.webp';
    }
    return '.bin';
  }
}

/// 绑定单次请求启动时的内存代次；磁盘写入仍然由底层统一完成。
final class _ArtworkRequestScope implements ArtworkCacheStore {
  _ArtworkRequestScope(this.cache, this.generation);

  final ArtworkDiskCache cache;
  final _ArtworkGeneration generation;

  @override
  Future<Uint8List?> read(
    String key, {
    int minimumQuality = 0,
    String? owner,
    PhotoSubfolder? subfolder,
  }) => cache._read(
    key,
    generation: generation,
    minimumQuality: minimumQuality,
    owner: owner,
    subfolder: subfolder,
  );

  @override
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? owner,
    int quality = 0,
    PhotoSubfolder? subfolder,
  }) => cache._write(
    key,
    bytes,
    generation: generation,
    owner: owner,
    quality: quality,
    subfolder: subfolder,
  );

  @override
  Future<Uint8List?> readLocalWorkFile({
    required String owner,
    required PhotoSubfolder subfolder,
    required String fileName,
  }) => cache.readLocalWorkFile(
    owner: owner,
    subfolder: subfolder,
    fileName: fileName,
  );
}
