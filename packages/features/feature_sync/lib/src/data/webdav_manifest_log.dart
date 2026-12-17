import 'dart:convert';

import 'package:xml/xml.dart';

import 'sync_models.dart';

/// 无强 ETag 的新目录使用不可变的完整快照。根文件也是第 0 版，旧客户端会拒绝 v3。
final class WebDavManifestRevision {
  WebDavManifestRevision._(this.manifest, this.sequence, this.rootId, this.parent, this.digest);

  /// 追加协议独立于内部水位格式，保留 v2 分片解析和版本检查。
  static const schemaVersion = 3;
  static final _digestPattern = RegExp(r'^[0-9a-f]{64}$');

  /// 完整的设备与分片水位。
  final WebDavSyncManifest manifest;

  /// 目录中的连续序号。
  final int sequence;

  /// 初次发布时生成的随机标识，防止目录重建后串用遗留文件。
  final String rootId;

  /// 上一版的摘要，首版为空。
  final String? parent;

  /// 当前快照及其协议字段的规范化摘要。
  final String digest;

  /// 生成下一个只能条件创建的新文件。
  static Map<String, Object?> encode(WebDavSyncManifest manifest, WebDavManifestRevision? previous, String rootId) {
    final content = <String, Object?>{
      'schemaVersion': schemaVersion,
      'rootId': rootId,
      'sequence': (previous?.sequence ?? -1) + 1,
      'parent': previous?.digest,
      'manifest': manifest.toJson(),
    };
    return {...content, 'sha256': SyncSanitizer.computeMapSha256(content)};
  }

  /// 校验文件所属目录、序号与摘要后再解释内部水位。
  factory WebDavManifestRevision.parse(Map<String, Object?> json, int expected, {String? expectedRoot}) {
    final root = json['rootId'];
    final parent = json['parent'];
    final body = json['manifest'];
    final digest = json['sha256'];
    if (json['schemaVersion'] != schemaVersion ||
        json['sequence'] is! int ||
        json['sequence'] != expected ||
        root is! String ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(root) ||
        (expectedRoot != null && root != expectedRoot) ||
        (expected == 0 ? parent != null : parent is! String || !_digestPattern.hasMatch(parent)) ||
        body is! Map ||
        digest is! String ||
        digest != SyncSanitizer.computeMapSha256({...json}..remove('sha256'))) {
      throw const FormatException('远端分版清单的目录、序号或摘要不匹配，已停止同步');
    }
    return WebDavManifestRevision._(
      WebDavSyncManifest.fromJson(SyncSanitizer.coerceStringKeyMap(body)),
      expected,
      root,
      parent as String?,
      digest,
    );
  }

  /// 各代使用独立文件名，重建目录后原设备的迟到请求不会占用新目录的序号。
  String filename(int index) => 'manifest-$rootId-$index.json';

  /// 从 Depth 1 目录枚举中提取本代清单序号。仅读取文件名，不跟随远端提供的 URL。
  static int listedSequence(List<int> bytes, {required String? rootId}) {
    const damaged = FormatException('远端分版清单缺失或不连续，已停止同步');
    final text = utf8.decode(bytes);
    if (text.contains('<!DOCTYPE')) throw damaged;
    final doc = XmlDocument.parse(text);
    if (doc.rootElement.name.local != 'multistatus') throw damaged;
    final names = RegExp(r'^manifest-([0-9a-f]{32})-([1-9][0-9]{0,8})\.json$');
    final sequences = <int>{};
    var listedRoot = false;
    var highest = 0;
    for (final response in doc.rootElement.findElements('response', namespaceUri: '*')) {
      final href = response.getElement('href', namespaceUri: '*')?.innerText;
      if (href == null) throw damaged;
      final name = Uri.parse(href).pathSegments.lastOrNull;
      if (name == null || name.isEmpty) continue;
      if (name == 'manifest.json') listedRoot = true;
      final match = names.firstMatch(name);
      if (match == null) continue;
      if (rootId == null) throw damaged;
      if (rootId != match[1]) continue;
      final index = int.parse(match[2]!);
      sequences.add(index);
      if (index > highest) highest = index;
    }
    if ((rootId != null && !listedRoot) || sequences.length != highest) throw damaged;
    return highest;
  }

  /// 仅取末版和前版核对摘要，不逐个下载历史正文。
  Future<WebDavManifestRevision> latest(
    Future<WebDavManifestRevision> Function(int sequence) read, {
    required int highest,
    required int lastSeen,
    required String? lastDigest,
  }) async {
    const damaged = FormatException('远端分版清单缺失或不连续，已停止同步');
    if (highest < lastSeen) throw damaged;
    final latest = highest == 0 ? this : await read(highest);
    if (lastSeen == highest && lastDigest != null && latest.digest != lastDigest) throw damaged;
    if (highest > 0) {
      final previous = highest == 1 ? this : await read(highest - 1);
      if (latest.parent != previous.digest) throw damaged;
      if (lastSeen == highest - 1 && lastDigest != null && previous.digest != lastDigest) throw damaged;
    }
    return latest;
  }
}
