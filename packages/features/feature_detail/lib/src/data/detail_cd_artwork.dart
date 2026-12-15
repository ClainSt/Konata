import 'dart:async';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart'
    show KonataThumbnailByteLru;
import 'package:konata_storage/konata_storage.dart';

/// 详情轨道与完整列表共享的封面读取接口。
typedef DetailCdCoverLoader =
    Future<Uint8List?> Function(MediaVariant variant, MediaSource source);

/// 按物理曲目去重，优先读取播放器缓存，远程探测按来源限流。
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

  final _memory = KonataThumbnailByteLru(
    maxEntries: 48,
    maxBytesPerEntry: 8 * 1024 * 1024,
  );
  final _missedUntil = <String, DateTime>{};
  final _reads = _CoverReads();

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
        sourceRecord.username != source.username ||
        sourceRecord.updatedAtMs != source.updatedAtMs) {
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

    final albumId = (variant.workId, albumKey);
    final cached = _memory.get(trackKey);
    if (cached != null) return Future.value(cached);
    final pending = _pending.putIfAbsent(
      trackKey,
      () => _load(variant, source, trackKey, albumId).whenComplete(() {
        _pending.remove(trackKey);
      }),
    );
    return pending.then(
      (bytes) => _current(variant, source) == null ? null : bytes,
    );
  }

  Future<Uint8List?> _readDisk(String workId, String cacheKey) async {
    try {
      final bytes = await photosStorage.readArtwork(
        workId: workId,
        subfolder: PhotoSubfolder.thumbnails,
        cacheKey: cacheKey,
      );
      if (bytes != null && bytes.isNotEmpty) return bytes;
    } catch (_) {
      // 缓存目录不可用时仍允许直接读取媒体源。
    }
    return null;
  }

  Future<Uint8List?> _load(
    MediaVariant variant,
    MediaSource source,
    String trackKey,
    (String, String) albumId,
  ) async {
    // 同目录不同曲目可能各有内嵌封面，目录命中不能抢在曲目专属缓存前面。
    final track = await _readDisk(variant.workId, trackKey);
    if (_current(variant, source) == null) return null;
    if (track != null) {
      _memory.put(trackKey, track);
      return track;
    }
    final folder =
        _memory.get(albumId) ?? await _readDisk(variant.workId, albumId.$2);
    if (_current(variant, source) == null) return null;
    if (folder != null) {
      _memory.put(albumId, folder);
      return folder;
    }
    final until = _missedUntil[trackKey];
    if (until != null && DateTime.now().isBefore(until)) return null;
    _missedUntil.remove(trackKey);

    return _reads.run(source, albumId, () async {
      final current = _current(variant, source);
      if (current == null) return null;
      // 排队时同专辑的另一曲目可能已经取回目录封面。
      final shared = _memory.get(albumId);
      if (shared != null) return shared;
      ({Uint8List bytes, bool fromFolder})? result;
      try {
        result = await AudioAssetExtractor.resolveAlbumCover(
          source: current.source,
          variant: current.variant,
          gatewayFactory: gatewayFactory,
        );
      } catch (_) {
        // 连接或释放失败只影响本次探测。
      }
      if (_current(variant, source) == null) return null;
      if (result == null || result.bytes.isEmpty) {
        _missedUntil[trackKey] = DateTime.now().add(
          const Duration(seconds: 30),
        );
        if (_missedUntil.length > 64) {
          _missedUntil.remove(_missedUntil.keys.first);
        }
        return null;
      }
      final bytes = result.bytes;
      _memory.put(result.fromFolder ? albumId : trackKey, bytes);
      try {
        await photosStorage.writeArtwork(
          workId: variant.workId,
          subfolder: PhotoSubfolder.thumbnails,
          cacheKey: result.fromFolder ? albumId.$2 : trackKey,
          bytes: bytes,
        );
      } catch (_) {
        // 无法写入缓存时本次显示不受影响。
      }
      return bytes;
    });
  }
}

/// 远程读取不能堵住磁盘命中。一个目录同一时间只探测一次，优先处理新进入视口的专辑。
final class _CoverReads {
  final _queue =
      <
        ({
          MediaSource source,
          (String, String) album,
          Future<void> Function() start,
        })
      >[];
  final _albums = <(String, String)>{};
  final _active = <String, int>{};

  Future<Uint8List?> run(
    MediaSource source,
    (String, String) album,
    Future<Uint8List?> Function() read,
  ) {
    final result = Completer<Uint8List?>();
    _queue.add((
      source: source,
      album: album,
      start: () async {
        try {
          result.complete(await read());
        } catch (error, stack) {
          result.completeError(error, stack);
        } finally {
          _albums.remove(album);
          final remaining = _active[source.id]! - 1;
          if (remaining == 0) {
            _active.remove(source.id);
          } else {
            _active[source.id] = remaining;
          }
          _drain();
        }
      },
    ));
    _drain();
    return result.future;
  }

  void _drain() {
    for (var i = _queue.length - 1; i >= 0 && _albums.length < 6; i--) {
      final job = _queue[i];
      final limit = switch (job.source.kind) {
        MediaSourceKind.local => 4,
        MediaSourceKind.smb => 2,
        MediaSourceKind.webdav || MediaSourceKind.cloudDrive => 1,
      };
      final count = _active[job.source.id] ?? 0;
      if (count >= limit || _albums.contains(job.album)) continue;
      _queue.removeAt(i);
      _albums.add(job.album);
      _active[job.source.id] = count + 1;
      unawaited(job.start());
    }
  }
}
