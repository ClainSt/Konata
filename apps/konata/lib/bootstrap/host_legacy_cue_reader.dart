import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 仅从本机数据库中已登记的 CUE 读取小文件，不访问归档提供的新地址。
Future<List<LegacyCueTrack>?> readIndexedLegacyCue(
  KonataDatabaseBundle databases,
  MediaSourceGatewayFactoryPort gatewayFactory,
  String id,
) async {
  final db = databases.library;
  final variant = db.mediaVariants.findById(VariantId.trusted(id));
  if (variant == null ||
      variant.isDeleted ||
      variant.assetKind != AssetKind.cdAlbum ||
      !KonataMediaExtensions.isCueSheetFile(variant.fileName) ||
      variant.fileSize <= 0 ||
      variant.fileSize >= 1024 * 1024) {
    return null;
  }
  final source = db.mediaSources.findById(variant.sourceId);
  if (source == null ||
      source.isDeleted ||
      source.kind != MediaSourceKind.local) {
    return null;
  }
  try {
    final gateway = await gatewayFactory.create(
      MediaSourceView(
        id: source.id,
        kind: source.kind,
        label: source.label,
        location: source.location,
      ),
    );
    try {
      if (gateway is! ByteRangeReadableGateway) return null;
      final bytes = await AudioAssetExtractor.readBoundedBytes(
        gateway as ByteRangeReadableGateway,
        variant.relativePath,
        maxBytes: variant.fileSize + 1,
      );
      if (bytes == null || bytes.length != variant.fileSize) return null;
      final decoded = await MultibyteTextDecoder.decodeWithInfoAsync(bytes);
      final sheet = CueParser.parseText(decoded.text);
      final declarations = RegExp(
        r'^\s*TRACK\s+\d+\s+AUDIO\b',
        multiLine: true,
        caseSensitive: false,
      ).allMatches(decoded.text).length;
      if (decoded.text.contains('\uFFFD') ||
          sheet.rejectedUnsafeFileCount != 0 ||
          sheet.tracks.length != declarations ||
          declarations == 0) {
        return null;
      }
      return [
        for (final track in sheet.tracks)
          (
            number: track.trackNumber,
            title: track.title,
            fileName: track.fileName,
          ),
      ];
    } finally {
      await gateway.close();
    }
  } catch (_) {
    return null;
  }
}
