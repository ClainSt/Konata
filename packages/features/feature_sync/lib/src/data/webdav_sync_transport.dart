import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:engine_sources/engine_sources.dart';
import 'package:http/http.dart' as http;
import 'package:konata_contracts/konata_contracts.dart';

import 'sync_json_decoder.dart';
import 'sync_json_encoder.dart';
import 'sync_models.dart';
import 'webdav_manifest_log.dart';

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

/// WebDAV 多设备分片同步底层 HTTP 传输层（基于 `engine_sources` 复用连接池与认证逻辑，同时支持注入 `http.Client` 便于离线单测）。
///
/// 远端同步目录结构：
/// - `<remoteDir>/manifest.json`
/// - `<remoteDir>/manifest-<目录标识>-<序号>.json`（仅限追加模式）
/// - `<remoteDir>/slices/<sliceId>_<deviceId>_<sha256>.json.gz`
final class WebDavSyncTransport {
  /// 创建 WebDAV 同步传输器。
  WebDavSyncTransport({
    WebDavConnectionPool? connectionPool,
    this._clientFactory,
    this._requestTimeout = WebDavGatewayConfig.defaultRequestTimeout,
  }) : _effectivePool = connectionPool ?? WebDavConnectionPool();

  /// 远端总清单固定文件名。
  static const String manifestFileName = 'manifest.json';

  /// 远端切片压缩分片固定子目录名。
  static const String slicesDirectoryName = 'slices';

  /// 清单只记录设备与切片水位，不含目录正文。
  static const int maxManifestBytes = 4 * 1024 * 1024;

  /// 压缩分片安全上限。
  static const int maxShardBytes = 32 * 1024 * 1024;

  /// 解压正文安全上限，防止异常远端内容耗尽设备内存。
  static const int maxDecodedShardBytes = 128 * 1024 * 1024;

  final WebDavConnectionPool _effectivePool;
  final http.Client Function(WebDavSyncConfig config)? _clientFactory;
  final Duration _requestTimeout;
  // 只记住最近一个目录的位置，复用时仍向服务器核实，切换账号不会复用清单正文。
  ({String rootId, int sequence, String digest})? _lastRead;

  /// 新分片采用内容版本路径；已发布的旧分片不能被新数据覆盖。
  static String buildShardRelativePath({required String sliceId, required String deviceId, required String sha256}) {
    final safeSlice = _sanitizePathSegment(sliceId);
    final safeDevice = _sanitizePathSegment(deviceId);
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256)) {
      throw ArgumentError('无效的分片 SHA-256');
    }
    return '$slicesDirectoryName/${safeSlice}_${safeDevice}_$sha256.json.gz';
  }

  /// 解析远程基准 URI 与归一化同步根目录，构造目标接口完整地址。
  static Uri resolveRelativeUri(WebDavSyncConfig config, String relativePath) {
    final baseUri = _requireBaseUri(config);
    final remoteSegments = _requireRemoteSegments(config);
    final relSegments = _validatedPathSegments(SyncSanitizer.normalizeRelativePath(relativePath));

    final segments = <String>[...baseUri.pathSegments.where((s) => s.isNotEmpty), ...remoteSegments, ...relSegments];
    return baseUri.replace(pathSegments: segments, queryParameters: null);
  }

  /// 先匿名探测明文目录，避免在服务器要求升级到 HTTPS 时随首个请求发出凭据。
  Future<void> checkHttpEndpoint(WebDavSyncConfig config) async {
    if (_requireBaseUri(config).scheme != 'http' || (config.username.trim().isEmpty && config.password.isEmpty)) {
      return;
    }
    final response = await _sendWithAuth(
      config: config.copyWith(username: '', password: ''),
      method: 'PROPFIND',
      uri: resolveRelativeUri(config, manifestFileName).resolve('./'),
      headers: const {'Depth': '0'},
    );
    // 未授权和目录尚未创建都很常见，交给后续正常认证和目录准备处理。
    if (_isRedirect(response.statusCode)) {
      throw WebDavSyncException('WebDAV 重定向缺少目标地址（PROPFIND · HTTP ${response.statusCode}）');
    }
  }

  /// 校验服务器配置并确保同步目录结构（`<remoteDir>` 与 `<remoteDir>/slices`）存在。
  Future<void> testConnection(WebDavSyncConfig config) async {
    await checkHttpEndpoint(config);
    await ensureSyncDirectories(config);
    final manifest = await fetchManifest(config);
    await verifyWriteCapabilities(config, expected: manifest);
  }

  /// 正式发布与连接测试共用独立文件探测，不触碰清单或业务分片。
  Future<WebDavManifestSnapshot> verifyWriteCapabilities(
    WebDavSyncConfig config, {
    required WebDavManifestSnapshot expected,
    bool parallel = false,
  }) async {
    if (expected.exists && !expected._appendOnly && !_isStrongEtag(expected.etag)) {
      throw const WebDavSyncException('已有同步清单缺少强 ETag，已保留原数据。请恢复服务器的强 ETag 或在各设备改用同一个新目录');
    }
    Future<bool> probeManifest() => _verifyWriteAccess(config, isShard: false, appendOnly: expected._appendOnly);
    final bool needsAppend;
    if (parallel) {
      // 两个目录各用独立随机文件。即使一方失败，也等待另一方完成清理。
      final results = await Future.wait([probeManifest(), _verifyWriteAccess(config, isShard: true)]);
      needsAppend = results.first;
    } else {
      needsAppend = await probeManifest();
      await _verifyWriteAccess(config, isShard: true);
    }
    // 即使服务恢复强标记，旧目录若遗失根文件也不能重新初始化为 v2。
    if (!expected.exists) await _listedSequence(config, optional: !needsAppend);
    if (!needsAppend || expected._appendOnly) return expected;
    if (expected.exists) throw const WebDavSyncException('测试文件缺少强 ETag，已停止更新原同步清单');
    return WebDavManifestSnapshot._append(null);
  }

  static String _randomToken() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256)).map((value) => value.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 严格检查条件创建和原字节。返回 true 表示清单只能追加，不能有条件地覆盖。
  Future<bool> _verifyWriteAccess(WebDavSyncConfig config, {required bool isShard, bool appendOnly = false}) async {
    final token = _randomToken();
    final uri = resolveRelativeUri(
      config,
      isShard ? '$slicesDirectoryName/konata-probe-$token.json.gz' : 'konata-probe-$token.json',
    );
    List<int> revision(int value) {
      final bytes = utf8.encode(jsonEncode({'probe': token, 'revision': value}));
      return isShard ? gzip.encode(bytes) : bytes;
    }

    final bytes = revision(1);
    final updatedBytes = revision(2);
    final contentType = isShard ? 'application/gzip' : 'application/json; charset=utf-8';
    Future<http.Response> create(List<int> body) => _sendWithAuth(
      config: config,
      method: 'PUT',
      uri: uri,
      headers: {HttpHeaders.contentTypeHeader: contentType, 'If-None-Match': '*'},
      body: body,
    );
    try {
      final uploaded = await create(bytes);
      if (uploaded.statusCode < 200 || uploaded.statusCode >= 300) {
        throw _buildHttpException('服务器不允许写入同步目录', uploaded.statusCode);
      }
    } on WebDavSyncException catch (primary) {
      // 无明确成功响应或服务端异常时，写入可能已经生效。
      final status = primary.statusCode;
      if (status == null || status >= 500) {
        try {
          await _recoverUncertainProbeCreate(config, uri, bytes);
        } on WebDavSyncException catch (cleanupFailure) {
          throw _probeCleanupFailure(primary, cleanupFailure);
        }
      }
      rethrow;
    }
    WebDavSyncException? probeFailure;
    try {
      // 重复创建必须拒绝，并实际保留原字节；分片允许拒绝重复创建的 405。
      final duplicate = await create(updatedBytes);
      if (duplicate.statusCode != 412 && !(isShard && duplicate.statusCode == 405)) {
        throw WebDavSyncException(
          '服务器未正确拒绝重复条件创建，无法保证多设备同步安全（HTTP ${duplicate.statusCode}）',
          statusCode: duplicate.statusCode,
        );
      }
      final downloaded = await _sendWithAuth(config: config, method: 'GET', uri: uri);
      if (downloaded.statusCode != 200) {
        throw _buildHttpException('无法读取同步测试文件', downloaded.statusCode);
      }
      _verifyProbeBody(downloaded, bytes);
      if (isShard) return false;
      if (appendOnly) return true;

      final etag = await _verifiedEtag(config, uri, downloaded);
      if (etag == null) return true;
      Future<http.Response> putRevision(List<int> body) => _sendWithAuth(
        config: config,
        method: 'PUT',
        uri: uri,
        headers: {HttpHeaders.contentTypeHeader: contentType, 'If-Match': etag},
        body: body,
      );
      final updated = await putRevision(updatedBytes);
      if (updated.statusCode < 200 || updated.statusCode >= 300) {
        throw _buildHttpException('服务器无法条件覆盖同步文件', updated.statusCode);
      }
      final stale = await putRevision(bytes);
      if (stale.statusCode != 412) {
        throw WebDavSyncException(
          '服务器未正确拒绝过期 ETag，无法保证多设备同步安全（HTTP ${stale.statusCode}）',
          statusCode: stale.statusCode,
        );
      }
      final verified = await _sendWithAuth(config: config, method: 'GET', uri: uri);
      if (verified.statusCode != 200) {
        throw _buildHttpException('无法读取更新后的同步测试文件', verified.statusCode);
      }
      _verifyProbeBody(verified, updatedBytes);
      return false;
    } on WebDavSyncException catch (error) {
      probeFailure = error;
      rethrow;
    } finally {
      try {
        await _deleteProbe(config, uri);
      } on WebDavSyncException catch (cleanupFailure) {
        final primary = probeFailure;
        if (primary == null) rethrow;
        throw _probeCleanupFailure(primary, cleanupFailure);
      }
    }
  }

  /// 首次写入结果不明时，仅在原字节及强标记均核实后删除。
  Future<void> _recoverUncertainProbeCreate(WebDavSyncConfig config, Uri uri, List<int> expected) async {
    final readback = await _sendWithAuth(config: config, method: 'GET', uri: uri);
    if (readback.statusCode == 404) return;
    if (readback.statusCode != 200) {
      throw _buildHttpException('无法确认同步测试文件归属', readback.statusCode);
    }
    _verifyProbeBody(readback, expected);
    final etag = _requireStrongEtag(_readCaseInsensitiveHeader(readback.headers, 'etag'));
    await _deleteProbe(config, uri, etag: etag);
  }

  Future<void> _deleteProbe(WebDavSyncConfig config, Uri uri, {String? etag}) async {
    final deleted = await _sendWithAuth(config: config, method: 'DELETE', uri: uri, headers: {'If-Match': ?etag});
    if ((deleted.statusCode < 200 || deleted.statusCode >= 300) && deleted.statusCode != 404) {
      throw _buildHttpException('无法清理独立的同步测试文件', deleted.statusCode);
    }
  }

  static WebDavSyncException _probeCleanupFailure(WebDavSyncException primary, WebDavSyncException cleanup) =>
      WebDavSyncException('${primary.message}；清理测试文件也失败：${cleanup.message}', statusCode: primary.statusCode);

  static bool _sameBytes(List<int> actual, List<int> expected) {
    if (actual.length != expected.length) return false;
    for (var i = 0; i < actual.length; i++) {
      if (actual[i] != expected[i]) return false;
    }
    return true;
  }

  static void _verifyProbeBody(http.Response response, List<int> expected) {
    if (!_sameBytes(response.bodyBytes, expected)) {
      throw const WebDavSyncException('同步测试文件内容与上传内容不一致');
    }
  }

  /// 逐级 `MKCOL` 创建同步根目录及 `slices/` 子目录（幂等容忍已存在）。
  Future<void> ensureSyncDirectories(WebDavSyncConfig config) async {
    final baseUri = _requireBaseUri(config);
    final baseSegments = baseUri.pathSegments.where((s) => s.isNotEmpty).toList();
    final syncSegments = <String>[..._requireRemoteSegments(config), slicesDirectoryName];

    final current = List<String>.of(baseSegments);
    for (final segment in syncSegments) {
      current.add(segment);
      final dirUri = baseUri.replace(pathSegments: <String>[...current, ''], queryParameters: null);
      final res = await _sendWithAuth(config: config, method: 'MKCOL', uri: dirUri);
      if (res.statusCode == 200 || res.statusCode == 201 || res.statusCode == 204) {
        continue;
      }
      // 405 可表示目录已存在，也可能是服务端禁止写入；必须确认目标确实可访问。
      if (res.statusCode == 405 || res.statusCode == 409) {
        final probe = await _sendWithAuth(
          config: config,
          method: 'PROPFIND',
          uri: dirUri,
          headers: const {'Depth': '0'},
        );
        if (probe.statusCode == 207) continue;
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw WebDavSyncException('WebDAV 鉴权失败（HTTP ${res.statusCode}），请检查账号或应用密码', statusCode: res.statusCode);
      }
      throw WebDavSyncException('无法在 WebDAV 上准备同步目录（HTTP ${res.statusCode}）', statusCode: res.statusCode);
    }
  }

  /// 部分代理只在 HEAD 上保留强标记。用它重新条件读取同一资源，避免把新版本标记配给旧正文。
  Future<String?> _verifiedEtag(WebDavSyncConfig config, Uri uri, http.Response original) async {
    final direct = _readCaseInsensitiveHeader(original.headers, 'etag');
    if (_isStrongEtag(direct)) return direct;
    final head = await _sendWithAuth(config: config, method: 'HEAD', uri: uri);
    final candidate = _readCaseInsensitiveHeader(head.headers, 'etag');
    if (head.statusCode != 200 || !_isStrongEtag(candidate)) return null;
    final checked = await _sendWithAuth(config: config, method: 'GET', uri: uri, headers: {'If-Match': candidate!});
    final checkedTag = _readCaseInsensitiveHeader(checked.headers, 'etag');
    if (checked.statusCode != 200 ||
        (_isStrongEtag(checkedTag) && checkedTag != candidate) ||
        !_sameBytes(checked.bodyBytes, original.bodyBytes)) {
      throw const WebDavSyncException('核对同步文件时版本已变化，请重新同步', statusCode: 412);
    }
    return candidate;
  }

  /// 只列同步根目录的名称，确认清单没有缺号。已有强标记服务仍可不支持目录枚举。
  Future<int> _listedSequence(WebDavSyncConfig config, {String? rootId, bool optional = false}) async {
    final result = await _sendWithAuth(
      config: config,
      method: 'PROPFIND',
      uri: resolveRelativeUri(config, manifestFileName).resolve('./'),
      headers: const {'Depth': '1', HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8'},
      body: utf8.encode('<D:propfind xmlns:D="DAV:"><D:prop/></D:propfind>'),
    );
    if (optional && (result.statusCode == 405 || result.statusCode == 501)) return 0;
    if (result.statusCode != 207) throw _buildHttpException('无法列出同步目录中的清单', result.statusCode);
    return WebDavManifestRevision.listedSequence(result.bodyBytes, rootId: rootId);
  }

  /// 读取远端 `manifest.json`；若首次同步尚不存在则返回空清单。
  Future<WebDavManifestSnapshot> fetchManifest(WebDavSyncConfig config) async {
    final uri = resolveRelativeUri(config, manifestFileName);
    final res = await _sendWithAuth(config: config, method: 'GET', uri: uri);
    if (res.statusCode == 404) {
      return const WebDavManifestSnapshot(WebDavSyncManifest(), exists: false);
    }
    if (res.statusCode != 200) {
      throw _buildHttpException('读取同步清单失败', res.statusCode);
    }

    final json = _decodeManifest(res);
    if (json['schemaVersion'] == WebDavManifestRevision.schemaVersion) {
      final root = WebDavManifestRevision.parse(json, 0);
      final last = _lastRead?.rootId == root.rootId ? _lastRead : null;
      final latest = await root.latest(
        (seq) async {
          final target = resolveRelativeUri(config, root.filename(seq));
          final part = await _sendWithAuth(config: config, method: 'GET', uri: target);
          if (part.statusCode != 200) throw _buildHttpException('读取分版同步清单失败', part.statusCode);
          return WebDavManifestRevision.parse(_decodeManifest(part), seq, expectedRoot: root.rootId);
        },
        highest: await _listedSequence(config, rootId: root.rootId),
        lastSeen: last?.sequence ?? 0,
        lastDigest: last?.digest,
      );
      _lastRead = (rootId: root.rootId, sequence: latest.sequence, digest: latest.digest);
      return WebDavManifestSnapshot._append(latest);
    }
    final manifest = WebDavSyncManifest.fromJson(json);
    return WebDavManifestSnapshot(manifest, exists: true, etag: await _verifiedEtag(config, uri, res));
  }

  static Map<String, Object?> _decodeManifest(http.Response res) {
    final decoded = decodeSyncJson(
      res.bodyBytes,
      invalidEncoding: const WebDavSyncException('远端 manifest.json 编码无效'),
      empty: const WebDavSyncException('远端 manifest.json 内容为空，已终止同步'),
      invalidJson: const WebDavSyncException('远端 manifest.json 格式损坏'),
    );
    if (decoded is! Map) {
      throw const WebDavSyncException('远端 manifest.json 结构无效');
    }
    return SyncSanitizer.coerceStringKeyMap(decoded);
  }

  /// 条件发布远端清单；HTTP 412 表示快照失效，调用方必须重读合并。
  Future<void> uploadManifest(
    WebDavSyncConfig config,
    WebDavSyncManifest manifest, {
    required WebDavManifestSnapshot expected,
  }) async {
    expected.requireWritable();
    final previous = expected._revision;
    final uri = resolveRelativeUri(
      config,
      previous == null ? manifestFileName : previous.filename(previous.sequence + 1),
    );
    const exceeded = WebDavSyncException('同步清单超过 4 MiB 安全上限');
    final content = expected._appendOnly
        ? WebDavManifestRevision.encode(manifest, previous, previous?.rootId ?? _randomToken())
        : manifest.toJson();
    final body = encodeSyncJson(
      content,
      compress: false,
      maxDecodedBytes: maxManifestBytes,
      decodedTooLarge: exceeded,
      maxBytes: maxManifestBytes,
      tooLarge: exceeded,
    );
    final res = await _sendWithAuth(
      config: config,
      method: 'PUT',
      uri: uri,
      headers: <String, String>{
        HttpHeaders.contentTypeHeader: 'application/json; charset=utf-8',
        if (expected.exists && !expected._appendOnly) 'If-Match': expected.etag! else 'If-None-Match': '*',
      },
      body: body,
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw _buildHttpException('更新远端 manifest.json 失败', res.statusCode);
    }
    if (expected._appendOnly) {
      // 未确认服务器保存了本次完整快照前，不前进本机同步水位。
      final saved = await _sendWithAuth(config: config, method: 'GET', uri: uri);
      if (saved.statusCode != 200 || !_sameBytes(saved.bodyBytes, body)) {
        throw const WebDavSyncException('服务器未能回读本次分版清单，已停止同步');
      }
      if (previous != null) {
        final root = await _sendWithAuth(
          config: config,
          method: 'GET',
          uri: resolveRelativeUri(config, manifestFileName),
        );
        if (root.statusCode != 200) throw const WebDavSyncException('同步目录已被移除，已停止同步');
        WebDavManifestRevision.parse(_decodeManifest(root), 0, expectedRoot: previous.rootId);
      }
      _lastRead = (
        rootId: content['rootId'] as String,
        sequence: content['sequence'] as int,
        digest: content['sha256'] as String,
      );
    }
  }

  /// 下载并解压校验单个远端切片分片（`.json.gz`）。
  Future<DownloadedSliceShard> downloadSliceShard(WebDavSyncConfig config, WebDavSliceWatermark watermark) async {
    _validateShardPath(watermark);
    final uri = resolveRelativeUri(config, watermark.shardPath);
    final res = await _sendWithAuth(config: config, method: 'GET', uri: uri);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw _buildHttpException('下载同步切片 `${watermark.sliceId}` 失败', res.statusCode);
    }
    if (res.bodyBytes.isEmpty) {
      throw WebDavSyncException('远端切片 `${watermark.sliceId}` 内容为空');
    }

    final List<int> jsonBytes;
    if (res.bodyBytes.length >= 2 && res.bodyBytes[0] == 0x1f && res.bodyBytes[1] == 0x8b) {
      try {
        final output = _BoundedShardSink();
        final decoder = gzip.decoder.startChunkedConversion(output);
        const chunkSize = 16 * 1024;
        for (var start = 0; start < res.bodyBytes.length; start += chunkSize) {
          final end = (start + chunkSize).clamp(0, res.bodyBytes.length);
          decoder.add(Uint8List.sublistView(res.bodyBytes, start, end));
        }
        decoder.close();
        jsonBytes = output.takeBytes();
      } on WebDavSyncException {
        rethrow;
      } catch (_) {
        throw WebDavSyncException('远端切片 ${watermark.sliceId} 解压失败');
      }
    } else {
      jsonBytes = res.bodyBytes;
    }

    final decoded = decodeSyncJson(
      jsonBytes,
      invalidJson: WebDavSyncException('远端切片 `${watermark.sliceId}` JSON 解析失败'),
    );
    if (decoded is! Map) {
      throw WebDavSyncException('远端切片 `${watermark.sliceId}` 结构无效');
    }

    final root = SyncSanitizer.coerceStringKeyMap(decoded);
    final rawData = root['data'];
    if (rawData is! Map) {
      throw WebDavSyncException('远端切片 `${watermark.sliceId}` 缺少 data 载荷');
    }

    if (root['sliceId'] != watermark.sliceId ||
        root['schemaVersion'] != watermark.schemaVersion ||
        root['sourceDeviceId'] != watermark.deviceId) {
      throw const WebDavSyncException('远端切片身份与清单不一致，已终止合并');
    }
    final sliceId = watermark.sliceId;
    final schemaVersion = watermark.schemaVersion;
    final data = Map<String, Object?>.unmodifiable(SyncSanitizer.coerceStringKeyMap(rawData));
    final actualSha = SyncSanitizer.computeSliceDataSha256(sliceId: sliceId, schemaVersion: schemaVersion, data: data);
    if (watermark.sha256.isNotEmpty && actualSha != watermark.sha256) {
      throw WebDavSyncException('远端切片 `$sliceId` SHA-256 校验失败，已终止合并');
    }

    final payload = SyncSlicePayload(
      sliceId: sliceId,
      schemaVersion: schemaVersion,
      exportedAtMs: (root['exportedAtMs'] as num?)?.toInt() ?? watermark.updatedAtMs,
      sourceDeviceId: (root['sourceDeviceId'] ?? watermark.deviceId).toString(),
      data: data,
    );
    return DownloadedSliceShard(watermark: watermark, payload: payload);
  }

  /// 压缩并上传本机单个切片分片（`slices/<sliceId>_<deviceId>_<sha256>.json.gz`）。
  Future<void> uploadSliceShard({
    required WebDavSyncConfig config,
    required WebDavSliceWatermark watermark,
    required SyncSlicePayload payload,
  }) async {
    _validateShardPath(watermark);
    final uri = resolveRelativeUri(config, watermark.shardPath);
    final envelope = <String, Object?>{...payload.toJson(), 'sha256': watermark.sha256};
    final gzBytes = encodeSyncJson(
      envelope,
      compress: true,
      maxDecodedBytes: maxDecodedShardBytes,
      decodedTooLarge: const WebDavSyncException('同步分片解压后超过 128 MiB 安全上限'),
      maxBytes: maxShardBytes,
      tooLarge: const WebDavSyncException('同步分片超过 32 MiB 安全上限'),
    );
    final res = await _sendWithAuth(
      config: config,
      method: 'PUT',
      uri: uri,
      headers: const <String, String>{HttpHeaders.contentTypeHeader: 'application/gzip', 'If-None-Match': '*'},
      body: gzBytes,
    );
    if (res.statusCode == 412 || res.statusCode == 405) {
      // 内容寻址分片不可覆盖；拒绝重复创建时，仅允许复用身份和哈希均一致的远端内容。
      try {
        await downloadSliceShard(config, watermark);
        return;
      } on WebDavSyncException catch (error) {
        if (res.statusCode == 412) rethrow;
        throw WebDavSyncException(
          '服务器拒绝上传同步数据，且无法确认已有数据完整。请检查同步目录写入权限（HTTP 405）。${error.statusCode == null ? ' 已有数据校验失败。' : ''}',
          statusCode: 405,
        );
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw _buildHttpException('上传同步数据失败', res.statusCode);
    }
  }

  Future<http.Response> _sendWithAuth({
    required WebDavSyncConfig config,
    required String method,
    required Uri uri,
    Map<String, String> headers = const <String, String>{},
    List<int>? body,
  }) async {
    final pool = _effectivePool;
    final rootUri = _requireBaseUri(config);
    final username = config.username.trim();
    final password = config.password;
    final ownsClient = _clientFactory != null;
    final client = ownsClient
        ? _clientFactory(config)
        : pool.acquireClient(rootUri: rootUri, username: username, password: password);

    try {
      final authenticated = username.isNotEmpty || password.isNotEmpty;
      var challenge = authenticated
          ? pool.readDigestChallenge(rootUri: rootUri, username: username, password: password)
          : null;
      var current = uri;
      for (var hop = 0; ; hop++) {
        // 目录规范化会改变请求路径，必须按本跳实际地址生成 Digest。
        String? digest(String? value) => WebDavDigestAuth.buildAuthorizationHeader(
          wwwAuthenticateHeader: value,
          method: method,
          uri: current,
          username: username,
          password: password,
        );
        Future<http.Response> send(String? auth) => _executeSingleRequest(
          client: client,
          method: method,
          uri: current,
          headers: headers,
          authHeader: auth,
          body: body,
        );

        var response = await send(
          authenticated ? digest(challenge) ?? _buildBasicAuthHeader(username, password) : null,
        );
        if (response.statusCode == 401 && authenticated) {
          final incoming = _readCaseInsensitiveHeader(response.headers, 'www-authenticate');
          final retry = digest(incoming);
          if (incoming != null && retry != null) {
            challenge = incoming;
            pool.rememberDigestChallenge(rootUri: rootUri, username: username, password: password, challenge: incoming);
            response = await send(retry);
          }
        }

        // HEAD 只补查原文件的强标记，任何跳转都不能给原正文提供版本凭证。
        if (method == 'HEAD' || !_isRedirect(response.statusCode)) return response;
        final location = _readCaseInsensitiveHeader(response.headers, 'location')?.trim();
        if (location == null || location.isEmpty) return response;
        if (hop >= WebDavGatewayConfig.maxRedirects) throw WebDavSyncException('WebDAV 重定向次数过多（$method）');
        current = _resolveRedirect(current, method, location, response.statusCode);
      }
    } on WebDavSyncException {
      rethrow;
    } catch (error) {
      throw WebDavSyncException(NetworkErrorSanitizer.toUserMessage(error, prefix: 'WebDAV 请求失败'));
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }

  Future<http.Response> _executeSingleRequest({
    required http.Client client,
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required String? authHeader,
    required List<int>? body,
  }) async {
    final req = http.Request(method, uri)
      ..followRedirects = false
      ..headers[HttpHeaders.acceptEncodingHeader] = 'identity'
      ..headers[HttpHeaders.cacheControlHeader] = 'no-cache, no-transform'
      ..headers[HttpHeaders.userAgentHeader] = WebDavGatewayConfig.defaultUserAgent;
    req.headers.addAll(headers);
    if (authHeader != null && authHeader.isNotEmpty) {
      req.headers[HttpHeaders.authorizationHeader] = authHeader;
    }
    if (body != null) {
      req.bodyBytes = body;
    }

    final streamed = await client.send(req).timeout(_requestTimeout);
    final isShard = method == 'GET' && uri.path.endsWith('.json.gz');
    return _readBoundedResponse(
      streamed,
      isShard ? maxShardBytes : maxManifestBytes,
      isShard ? '同步分片超过 32 MiB 安全上限' : '同步响应超过 4 MiB 安全上限',
    );
  }

  /// 只允许同源目录规范化末尾的一个斜杠。文件请求不得换路径，错误提示不回显跳转地址。
  static Uri _resolveRedirect(Uri current, String method, String location, int status) {
    Never reject(String reason) => throw WebDavSyncException('已拒绝 WebDAV 重定向（$method · HTTP $status）：$reason');
    if (RegExp(r'[\x00-\x1f\x7f\\]|(?:^|/)(?:\.|%2e){1,2}(?:/|$)', caseSensitive: false).hasMatch(location)) {
      reject('目标路径不规范');
    }
    try {
      final next = current.resolve(location);
      if (next.scheme != current.scheme) {
        reject(
          next.scheme == 'https' && next.host == current.host
              ? '服务器要求 HTTPS，请将服务器地址开头的 http:// 改为 https:// 再测试'
              : '连接协议或服务器已改变，请核对服务地址',
        );
      }
      if (next.host != current.host || next.port != current.port) reject('服务器或端口已改变，请核对服务地址');
      if (next.authority.contains('@') ||
          next.hasQuery ||
          next.hasFragment ||
          !next.pathSegments.every(WebDavSyncConfig.isSafePathSegment)) {
        reject('目标包含额外参数或无效路径');
      }
      if (next.path != current.path) {
        final directory = method == 'MKCOL' || method == 'PROPFIND';
        final alternate = current.path.endsWith('/')
            ? current.path.substring(0, current.path.length - 1)
            : '${current.path}/';
        if (!directory || status == 303 || next.path != alternate) reject('目标路径已改变，请核对 WebDAV 根目录');
      }
      return next;
    } on FormatException {
      reject('无法解析服务器返回的地址');
    }
  }

  /// 限制声明长度、实际累计长度和整个正文接收时间。
  Future<http.Response> _readBoundedResponse(http.StreamedResponse streamed, int limit, String message) async {
    if ((streamed.contentLength ?? 0) > limit) {
      await streamed.stream.listen((_) {}).cancel();
      throw WebDavSyncException(message);
    }
    final bytes = BytesBuilder(copy: false);
    final result = Completer<Uint8List>();
    late final StreamSubscription<List<int>> subscription;
    void reject(Object error, [StackTrace? stack]) {
      if (result.isCompleted) {
        return;
      }
      result.completeError(error, stack);
      // 已确定失败，不让连接取消过程阻塞错误返回。
      unawaited(subscription.cancel().catchError((Object _) {}));
    }

    final timer = Timer(_requestTimeout, () => reject(const WebDavSyncException('WebDAV 响应读取超时')));
    try {
      subscription = streamed.stream.listen(
        (chunk) {
          if (result.isCompleted) {
            return;
          }
          if (chunk.length > limit - bytes.length) {
            reject(WebDavSyncException(message));
            return;
          }
          bytes.add(chunk);
        },
        onError: (Object error, StackTrace stack) => reject(error, stack),
        onDone: () {
          if (!result.isCompleted) {
            result.complete(bytes.takeBytes());
          }
        },
        cancelOnError: true,
      );
      return http.Response.bytes(
        await result.future,
        streamed.statusCode,
        headers: streamed.headers,
        request: streamed.request,
        isRedirect: streamed.isRedirect,
        persistentConnection: streamed.persistentConnection,
        reasonPhrase: streamed.reasonPhrase,
      );
    } finally {
      timer.cancel();
    }
  }

  static Uri _requireBaseUri(WebDavSyncConfig config) {
    final uri = config.validatedBaseUri;
    if (uri == null) {
      throw const WebDavSyncException('请输入有效且不含内嵌认证或查询的 WebDAV 地址');
    }
    return uri;
  }

  static List<String> _requireRemoteSegments(WebDavSyncConfig config) {
    final segments = config.validatedRemoteSegments;
    if (segments == null) {
      throw const WebDavSyncException('同步目录包含无效路径片段');
    }
    return segments;
  }

  static List<String> _validatedPathSegments(String path) {
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    if (!segments.every(WebDavSyncConfig.isSafePathSegment)) {
      throw const WebDavSyncException('同步目录包含无效路径片段');
    }
    return segments;
  }

  static String _buildBasicAuthHeader(String username, String password) {
    final token = base64Encode(utf8.encode('$username:$password'));
    return 'Basic $token';
  }

  static bool _isRedirect(int statusCode) =>
      statusCode == 301 || statusCode == 302 || statusCode == 303 || statusCode == 307 || statusCode == 308;

  static String? _readCaseInsensitiveHeader(Map<String, String> headers, String targetName) {
    final lower = targetName.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) {
        return entry.value;
      }
    }
    return null;
  }

  static WebDavSyncException _buildHttpException(String prefix, int status) {
    if (status == 401 || status == 403) {
      return WebDavSyncException('$prefix（HTTP $status：账号或应用密码认证失败）', statusCode: status);
    }
    if (status == 405) {
      return WebDavSyncException('$prefix：服务器不允许此操作，请检查 WebDAV 地址及同步目录写入权限（HTTP 405）', statusCode: status);
    }
    if (status == 501) {
      return WebDavSyncException('$prefix：WebDAV 服务未实现该操作，请检查同步目录是否支持条件覆盖写入（HTTP 501）', statusCode: status);
    }
    return WebDavSyncException('$prefix（HTTP $status）', statusCode: status);
  }

  // 仅接受当前分片版本路径或既有 v2 固定路径，不访问同步目录之外的资源。
  static void _validateShardPath(WebDavSliceWatermark watermark) {
    final legacy =
        '$slicesDirectoryName/${_sanitizePathSegment(watermark.sliceId)}_${_sanitizePathSegment(watermark.deviceId)}.json.gz';
    final versioned = buildShardRelativePath(
      sliceId: watermark.sliceId,
      deviceId: watermark.deviceId,
      sha256: watermark.sha256,
    );
    if (watermark.shardPath != legacy && watermark.shardPath != versioned) {
      throw const WebDavSyncException('远端切片路径与清单身份不一致');
    }
  }

  static String _sanitizePathSegment(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return cleaned.isEmpty ? 'unknown' : cleaned;
  }
}

/// 限制解压器累计输出，不分配超过上限的正文缓冲区。
final class _BoundedShardSink implements Sink<List<int>> {
  final BytesBuilder _bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (chunk.length > WebDavSyncTransport.maxDecodedShardBytes - _bytes.length) {
      throw const WebDavSyncException('同步分片解压后超过 128 MiB 安全上限');
    }
    _bytes.add(chunk);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _bytes.takeBytes();
}
