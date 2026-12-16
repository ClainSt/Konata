import 'dart:io';
import 'dart:isolate';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart' show LocalSourceGateway;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'scan_image_identity.dart';

/// 一次批量文件头探测。只传入读取所需的路径和只读媒体源，避免捕获界面与数据库。
typedef ScanHeaderTarget = ({ScanImageIdentity image, MediaSourceView? source});

/// 在同一后台线程内优先读缓存，仅允许直接路径回退到本地原图文件头。
Future<Map<ScanImageIdentity, double>> probeScanHeaders(String directory, List<ScanHeaderTarget> targets) =>
    Isolate.run(() {
      final result = <ScanImageIdentity, double>{};
      final dir = Directory(directory);
      final cacheExists = dir.existsSync();
      for (final target in targets) {
        final image = target.image;
        final source = target.source;
        double? ratio;
        if (cacheExists) {
          final cached = PhotosStorage.scanThumbnailIn(
            dir,
            variantId: image.id,
            relativePath: image.relativePath,
            fileSize: image.fileSize,
            source: source,
            remoteFileId: image.remoteFileId,
            allowLegacyRead: true,
          );
          ratio = _readRatio(cached, 32);
        }
        if (ratio == null && source != null && MediaSourceLocation.usesDirectPath(source.kind, source.location)) {
          final path = LocalSourceGateway.resolveWithinRoot(source.location, image.relativePath);
          if (path != null) ratio = _readRatio(File(path), 64 * 1024);
        }
        if (ratio != null) result[image] = ratio;
      }
      return result;
    });

double? _readRatio(File file, int limit) {
  RandomAccessFile? handle;
  try {
    if (!file.existsSync()) return null;
    handle = file.openSync();
    return ImageHeaderParser.parseAspectRatio(handle.readSync(limit));
  } on FileSystemException {
    return null;
  } finally {
    try {
      handle?.closeSync();
    } on FileSystemException {
      // 单张损坏或被替换时不影响其他图片。
    }
  }
}
