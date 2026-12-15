import 'dart:ui' as ui;
import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart' show MediaVariant;
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 真实附件读取、原图解码与冷暖微缩图采样。
Future<void> sampleSupplementaryAssets({
  required String name,
  required MediaSourceView source,
  required List<ScannedFileEntry> files,
  required MediaSourceGatewayFactoryPort gatewayFactory,
  required ScanThumbnailScheduler thumbnails,
  required ScanLightboxLoader lightbox,
  required List<Map<String, Object>> samples,
  required void Function(String, String, Object) fail,
  required int rounds,
}) async {
  final images =
      files
          .where(
            (f) =>
                f.assetKind == AssetKind.scanGallery &&
                f.fileSize > 0 &&
                f.fileSize <= 8 * 1024 * 1024 &&
                RegExp(
                  r'\.(jpe?g|png|webp)$',
                  caseSensitive: false,
                ).hasMatch(f.fileName),
          )
          .toList()
        ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
  final audio =
      files
          .where(
            (f) =>
                f.assetKind == AssetKind.cdAlbum &&
                f.fileSize > 0 &&
                f.fileName.toLowerCase().endsWith('.flac'),
          )
          .toList()
        ..sort((a, b) => a.relativePath.compareTo(b.relativePath));

  Future<({int width, int height})> decode(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      try {
        return (width: frame.image.width, height: frame.image.height);
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  void unavailable(String asset, int count) {
    final row = <String, Object>{
      'source': name,
      'media': 'asset_unavailable',
      'asset': asset,
      'available': count,
    };
    samples.add(row);
    debugPrint('REAL_ASSET_UNAVAILABLE: $row');
  }

  for (var round = 0; round < rounds && round < images.length; round++) {
    final f = images[round];
    final variant = MediaVariant(
      id: 'real-scan-$name-$round',
      workId: 'real-asset-$name',
      sourceId: source.id.value,
      relativePath: f.relativePath,
      fileName: f.fileName,
      fileSize: f.fileSize,
      assetKind: AssetKind.scanGallery,
    );
    Future<Uint8List> thumbnail() async {
      final task = thumbnails.schedule(
        workId: variant.workId,
        variant: variant,
        source: source,
      );
      try {
        return await task.future.timeout(const Duration(seconds: 45));
      } finally {
        task.ticket.cancel();
      }
    }

    try {
      final cold = Stopwatch()..start();
      final first = await thumbnail();
      cold.stop();
      expect(first, isNotEmpty);
      final thumb = await decode(first);
      expect(thumb.width, inInclusiveRange(1, 360));
      expect(thumb.height, inInclusiveRange(1, 360));
      final warm = Stopwatch()..start();
      final repeat = await thumbnail();
      warm.stop();
      expect(listEquals(first, repeat), isTrue);
      final watch = Stopwatch()..start();
      final handle = lightbox.startLoad(variant: variant, source: source);
      try {
        final bytes = await handle.future.timeout(const Duration(seconds: 45));
        watch.stop();
        expect(bytes, isNotNull);
        expect(bytes!.length, f.fileSize);
        final decodeWatch = Stopwatch()..start();
        final size = await decode(bytes);
        decodeWatch.stop();
        expect(size.width, greaterThan(0));
        expect(size.height, greaterThan(0));
        final row = <String, Object>{
          'source': name,
          'round': round,
          'media': 'scan_image',
          'bytes': f.fileSize,
          'width': size.width,
          'height': size.height,
          'thumbnail_bytes': first.length,
          'thumbnail_cold_us': cold.elapsedMicroseconds,
          'thumbnail_warm_us': warm.elapsedMicroseconds,
          'original_read_us': watch.elapsedMicroseconds,
          'original_decode_us': decodeWatch.elapsedMicroseconds,
        };
        samples.add(row);
        debugPrint('REAL_SCAN_IMAGE: $row');
      } finally {
        await handle.cancel();
      }
    } catch (error) {
      fail(name, 'scan_image', error);
    }
  }
  if (images.length < rounds) unavailable('scan_image', images.length);
  if (audio.isEmpty) {
    unavailable('cd', 0);
    return;
  }

  MediaVariantRecord? coverVariant;
  Uint8List? reference;
  Future<Uint8List?> cover(MediaVariantRecord variant) async {
    final result = await AudioAssetExtractor.resolveAlbumCover(
      source: source,
      variant: variant,
      gatewayFactory: gatewayFactory,
    ).timeout(const Duration(seconds: 45));
    return result?.bytes;
  }

  // 仅从实际专辑寻找专属封面，不用占位图代替。
  for (final file in audio.take(5)) {
    final candidate = MediaVariantRecord(
      id: VariantId.trusted('real-cover-$name'),
      workId: WorkId.trusted('real-asset-$name'),
      sourceId: source.id,
      relativePath: file.relativePath,
      fileName: file.fileName,
      fileSize: file.fileSize,
      assetKind: AssetKind.cdAlbum,
      updatedAtMs: 1,
    );
    final bytes = await cover(candidate);
    if (bytes != null && bytes.isNotEmpty) {
      coverVariant = candidate;
      reference = bytes;
      break;
    }
  }
  if (coverVariant == null || reference == null) {
    unavailable('cd_cover', 0);
    return;
  }
  try {
    final size = await decode(reference);
    for (var round = 0; round < rounds; round++) {
      final watch = Stopwatch()..start();
      final bytes = await cover(coverVariant);
      watch.stop();
      expect(bytes, isNotNull);
      expect(listEquals(reference, bytes), isTrue);
      final row = <String, Object>{
        'source': name,
        'media': 'cd_cover',
        'round': round,
        'elapsed_us': watch.elapsedMicroseconds,
        'bytes': reference.length,
        'width': size.width,
        'height': size.height,
      };
      samples.add(row);
      debugPrint('REAL_CD_COVER: $row');
    }
  } catch (error) {
    fail(name, 'cd_cover', error);
  }
}
