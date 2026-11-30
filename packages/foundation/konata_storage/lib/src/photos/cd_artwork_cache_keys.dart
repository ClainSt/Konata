import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import '../library/dao/media_variant_dao.dart';

/// CD 衍生图片与目录缓存的共享持久身份契约。
/// 媒体源 ID 不变但协议、地址或用户名改变时，旧缓存不再具有可信归属。
/// 仅散列已有索引元数据，不读取或散列媒体文件内容，不接触密码。
abstract final class CdArtworkCacheKeys {
  static String _digest(List<Object?> fields) =>
      sha256.convert(utf8.encode(jsonEncode(fields))).toString();

  static List<Object?> _source(MediaSourceView source) => [
    source.id.value,
    source.kind.name,
    source.location,
    source.username,
  ];

  static String _path(String relativePath) =>
      relativePath.replaceAll(r'\', '/');

  /// 音轨专属封面：保留物理文件身份，CUE 虚拟分轨共用同一物理文件的封面。
  static String track({
    required MediaSourceView source,
    required MediaVariantRecord variant,
  }) {
    if (source.id != variant.sourceId) {
      throw ArgumentError('封面媒体源与物理版本归属不一致');
    }
    return 'cd_cover::v2::${_digest([..._source(source), variant.workId.value, variant.id.value, _path(variant.relativePath), variant.remoteFileId, variant.fileSize])}';
  }

  /// 专辑目录封面：同一媒体源同目录共享，作品归属由图片存储目录隔离。
  static String album({
    required MediaSourceView source,
    required String relativePath,
  }) => 'detail_cd_album::v2::${_directoryDigest(source, relativePath)}';

  /// 网关同目录条目缓存，不与旧版仅含源 ID 的缓存混用。
  static String directory({
    required MediaSourceView source,
    required String relativePath,
  }) => 'cd_directory::v2::${_directoryDigest(source, relativePath)}';

  static String _directoryDigest(MediaSourceView source, String relativePath) =>
      _digest([..._source(source), p.posix.dirname(_path(relativePath))]);
}
