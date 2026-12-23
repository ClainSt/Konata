part of 'webdav_sync_transport.dart';

/// WebDAV 同步传输异常（错误文本已自动经过凭据脱敏清洗）。
final class WebDavSyncException implements Exception {
  /// 创建 WebDAV 同步异常。
  const WebDavSyncException(this.message, {this.statusCode});

  /// 脱敏后的中文错误说明。
  final String message;

  /// 关联 HTTP 状态码（网络层失败时为空）。
  final int? statusCode;

  @override
  String toString() =>
      statusCode == null ? 'WebDavSyncException: $message' : 'WebDavSyncException($statusCode): $message';
}

/// 清单及其 HTTP 写入前置条件；不存在时只能使用 If-None-Match 创建。
final class WebDavManifestSnapshot {
  /// 保留读取时的强 ETag，避免覆盖其他设备随后发布的清单。
  const WebDavManifestSnapshot(this.manifest, {required this.exists, this.etag})
    : _appendOnly = false,
      _revision = null;

  WebDavManifestSnapshot._append(WebDavManifestRevision? revision)
    : _revision = revision,
      manifest = revision?.manifest ?? const WebDavSyncManifest(),
      exists = revision != null,
      etag = null,
      _appendOnly = true;

  final bool _appendOnly;
  final WebDavManifestRevision? _revision;

  /// 同步过程中切换目录代或发布协议时，不能复用先前上传的分片。
  bool canRetryWith(WebDavManifestSnapshot next) =>
      !exists || (next.exists && next._revision?.rootId == _revision?.rootId);

  /// 当前清单内容。
  final WebDavSyncManifest manifest;

  /// 远端是否已有清单。
  final bool exists;

  /// 读取时的强实体标记（服务器可能不提供）。
  final String? etag;

  /// 不允许降级为无条件写入。
  void requireWritable() {
    if (exists && !_appendOnly) _requireStrongEtag(etag);
  }
}

bool _isStrongEtag(String? tag) =>
    tag != null && RegExp(r'^"[\x21\x23-\x7E\x80-\xFF]*"$').firstMatch(tag)?.end == tag.length;

/// 条件覆盖只接受强实体标记，绝不把弱标记剥掉前缀后使用。
String _requireStrongEtag(String? tag) {
  if (!_isStrongEtag(tag)) throw const WebDavSyncException('未取得强 ETag，无法安全修改已有文件');
  return tag!;
}

/// 远端分片下载与校验返回包。
final class DownloadedSliceShard {
  /// 创建远端分片下载结果。
  const DownloadedSliceShard({required this.watermark, required this.payload});

  /// 远端清单水位条目标记。
  final WebDavSliceWatermark watermark;

  /// 解析并通过 `SHA-256` 校验的切片载荷。
  final SyncSlicePayload payload;
}
