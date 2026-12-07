import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 详情轨道与完整列表共享的封面读取接口。
typedef DetailCdCoverLoader =
    Future<Uint8List?> Function(MediaVariant variant, MediaSource source);

/// 缓存优先、按媒体身份去重且全局串行的只读封面加载。
class DetailCdArtworkService {
  DetailCdArtworkService({
    required this.databases,
    required this.photosStorage,
    required this.gatewayFactory,
  });

  final KonataDatabaseBundle databases;
  final PhotosStorage photosStorage;
  final MediaSourceGatewayFactoryPort gatewayFactory;
  final _pending = <String, Future<Uint8List?>>{};
  final _memoryBytes = <String, Uint8List>{};
  final _missedUntil = <String, DateTime>{};
  static const int _maxMemoryEntries = 48;
  Future<void> _tail = Future<void>.value();

  Uint8List? _peekMemory(String key) {
    final hit = _memoryBytes.remove(key);
    if (hit != null) {
      _memoryBytes[key] = hit;
    }
    return hit;
  }

  void _rememberBytes(String key, Uint8List bytes) {
    if (bytes.isEmpty) return;
    _memoryBytes.remove(key);
    if (_memoryBytes.length >= _maxMemoryEntries) {
      _memoryBytes.remove(_memoryBytes.keys.first);
    }
    _memoryBytes[key] = bytes;
  }

  /// 不允许过期页面快照读取已变更来源的缓存或发起新网关请求。
  ({MediaVariantRecord variant, MediaSourceView source})? _current(
    MediaVariant variant,
    MediaSource source,
  ) {
    final record = databases.library.mediaVariants.findById(
      VariantId.trusted(variant.id),
    );
    final sourceRecord = databases.library.mediaSources.findById(
      SourceId.trusted(source.id),
    );
    if (record == null ||
        sourceRecord == null ||
        record.sourceId.value != variant.sourceId ||
        record.sourceId != sourceRecord.id ||
        record.workId.value != variant.workId ||
        record.relativePath != variant.relativePath ||
        record.remoteFileId != variant.remoteFileId ||
        record.fileSize != variant.fileSize ||
        record.assetKind != AssetKind.cdAlbum ||
        sourceRecord.kind != source.kind ||
        sourceRecord.location != source.location ||
        sourceRecord.username != source.username) {
      return null;
    }
    return (variant: record, source: sourceRecord.toReadView());
  }

  Future<Uint8List?> load(MediaVariant variant, MediaSource source) {
    final current = _current(variant, source);
    if (current == null) return Future.value(null);
    final trackKey = CdArtworkCacheKeys.track(
      source: current.source,
      variant: current.variant,
    );
    final albumKey = CdArtworkCacheKeys.album(
      source: current.source,
      relativePath: current.variant.relativePath,
    );
    // 不让另一物理轨道的在途请求遮蔽本轨专属缓存。
    final identity = trackKey;
    final memTrackKey = '${variant.workId}::$trackKey';
    final memAlbumKey = '${variant.workId}::$albumKey';
    final cachedMem = _peekMemory(memTrackKey) ?? _peekMemory(memAlbumKey);
    if (cachedMem != null && cachedMem.isNotEmpty) {
      return Future<Uint8List?>.value(cachedMem);
    }
    final missedUntil = _missedUntil[identity];
    if (missedUntil != null && DateTime.now().isAfter(missedUntil)) {
      _pending.remove(identity);
      _missedUntil.remove(identity);
    }
    final existing = _pending[identity];
    if (existing != null) {
      return existing.then(
        (bytes) => _current(variant, source) == null ? null : bytes,
      );
    }
    final future = _tail
        .then((_) => _load(variant, source, trackKey, albumKey))
        .then((bytes) {
          if (bytes == null || bytes.isEmpty) {
            // 短期去重失败结果，允许后续页面重访时重新检测。
            _missedUntil[identity] = DateTime.now().add(
              const Duration(seconds: 30),
            );
            if (_missedUntil.length > 64) {
              _missedUntil.remove(_missedUntil.keys.first);
            }
          } else {
            _rememberBytes(memTrackKey, bytes);
            _rememberBytes(memAlbumKey, bytes);
          }
          return bytes;
        });
    _tail = future.then<void>((_) {}, onError: (Object _) {});
    _pending[identity] = future;
    if (_pending.length > 64) _pending.remove(_pending.keys.first);
    return future.then(
      (bytes) => _current(variant, source) == null ? null : bytes,
    );
  }

  Future<Uint8List?> _load(
    MediaVariant variant,
    MediaSource source,
    String trackKey,
    String albumKey,
  ) async {
    try {
      if (_current(variant, source) == null) return null;
      for (final cacheKey in [trackKey, albumKey]) {
        final cached = await photosStorage.readArtwork(
          workId: variant.workId,
          subfolder: PhotoSubfolder.thumbnails,
          cacheKey: cacheKey,
        );
        if (_current(variant, source) == null) return null;
        if (cached != null && cached.isNotEmpty) return cached;
      }
      final current = _current(variant, source);
      if (current == null) return null;
      final bytes = await AudioAssetExtractor.resolveAlbumCoverBytes(
        source: current.source,
        variant: current.variant,
        gatewayFactory: gatewayFactory,
      );
      if (_current(variant, source) == null) return null;
      if (bytes != null && bytes.isNotEmpty) {
        try {
          await photosStorage.writeArtwork(
            workId: variant.workId,
            subfolder: PhotoSubfolder.thumbnails,
            cacheKey: albumKey,
            bytes: bytes,
          );
        } catch (_) {}
      }
      return _current(variant, source) == null ? null : bytes;
    } catch (_) {
      return null;
    }
  }
}
