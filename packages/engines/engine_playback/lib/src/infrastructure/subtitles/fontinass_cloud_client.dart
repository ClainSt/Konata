import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import '../../domain/playback/ass_semantic_verifier.dart';
import '../playback_storage_paths.dart';

part 'fontinass_session_cache.dart';

/// 未授权 Origin 访问云端子集化服务时抛出的安全异常。
class CloudSubsetUnauthorizedException implements Exception {
  /// 创建未授权异常。
  const CloudSubsetUnauthorizedException(this.origin);

  /// 被拦截的未授权 Origin。
  final CloudSubsetOrigin origin;

  @override
  String toString() => 'CloudSubsetUnauthorizedException: 未授权访问云端子集化源 $origin';
}

/// 云端子集化响应触发跨源或任意 HTTP 重定向时抛出的拦截异常。
class CloudSubsetRedirectBlockedException implements Exception {
  /// 创建重定向拦截异常。
  const CloudSubsetRedirectBlockedException({required this.statusCode, this.location});

  /// 被拦截的 HTTP 3xx 状态码。
  final int statusCode;

  /// 响应头中的跳转目标地址。
  final String? location;

  @override
  String toString() => 'CloudSubsetRedirectBlockedException: 严禁跟随云端子集化重定向 ($statusCode -> $location)';
}

/// 云端子集化响应未通过逐事件语义同构或字形魔数校验时抛出的安全异常。
class CloudSubsetSemanticRejectedException implements Exception {
  /// 创建语义校验拒绝异常。
  const CloudSubsetSemanticRejectedException(this.reason);

  /// 语义或字形检验失败原因。
  final String reason;

  @override
  String toString() => 'CloudSubsetSemanticRejectedException: $reason';
}

/// 云端子集化请求因撤权或按域取消而中止时抛出的异常。
class CloudSubsetCancelledException implements Exception {
  /// 创建取消异常。
  const CloudSubsetCancelledException([this.reason = '云端子集化任务已撤权或取消']);

  /// 取消原因描述。
  final String reason;

  @override
  String toString() => 'CloudSubsetCancelledException: $reason';
}

/// 逐 Origin（`scheme + host + port`）云端子集化授权管理器（支持本地持久化落盘防重启丢失）。
class CloudSubsetAuthorizationStore {
  /// 创建逐 Origin 授权仓储；可选注入异步持久化读写回调与变更通知。
  CloudSubsetAuthorizationStore({this.onLoad, this.onPersist, this.onHydrated}) {
    if (onLoad != null) {
      _hydrationFuture = _hydrateFromStorage();
    }
  }

  /// 从持久化存储加载已授权 Origin 列表的回调。
  final Future<List<String>> Function()? onLoad;

  /// 将最新已授权 Origin 列表落盘的回调。
  final Future<void> Function(List<String> originKeys)? onPersist;

  /// 持久化白名单恢复完成后的通知回调。
  final void Function()? onHydrated;
  final Set<CloudSubsetOrigin> _authorizedOrigins = {};
  final Set<CloudSubsetOrigin> _revokedBeforeHydration = {};
  Future<void>? _hydrationFuture;
  Future<void> _persistChain = Future<void>.value();

  /// 当前已授权的规范化 Origin 键只读列表（按字典序排列）。
  List<String> get authorizedOriginKeys {
    final keys = _authorizedOrigins.map((o) => o.key).toList()..sort();
    return List<String>.unmodifiable(keys);
  }

  /// 等待初始本地持久化白名单恢复完成（未配置持久化时立即返回）。
  Future<void> ensureHydrated() async {
    await (_hydrationFuture ?? Future<void>.value());
  }

  /// 等待最近一次授权变更落盘完成（便于测试验证重启持久性）。
  Future<void> flushPendingPersistence() => _persistChain;

  Future<void> _hydrateFromStorage() async {
    final loader = onLoad;
    if (loader == null) return;
    try {
      final stored = await loader();
      var addedAny = false;
      for (final raw in stored) {
        final uri = Uri.tryParse(raw.trim());
        if (uri == null || !uri.hasScheme || uri.host.isEmpty) continue;
        final origin = CloudSubsetOrigin.fromUri(uri);
        if (_revokedBeforeHydration.contains(origin)) continue;
        if (_authorizedOrigins.add(origin)) {
          addedAny = true;
        }
      }
      if (addedAny) {
        onHydrated?.call();
      }
    } on Object catch (error) {
      // 无插件或存储受限环境下保持空授权集合，严禁默认放行未授权源。
      developer.log('可恢复异常已记录', name: 'konata.fontinass_cloud_client', error: error);
    }
  }

  void _schedulePersist() {
    final persister = onPersist;
    if (persister == null) return;
    final snapshot = authorizedOriginKeys;
    _persistChain = _persistChain.then((_) async {
      try {
        await persister(snapshot);
      } on Object catch (error) {
        // 持久化失败不影响内存态本次撤权/授权立即生效。
        developer.log('可恢复异常已记录', name: 'konata.fontinass_cloud_client', error: error);
      }
    });
  }

  /// 显式授权指定服务地址对应的 `(scheme, host, port)` Origin 并异步落盘。
  CloudSubsetOrigin grant(Uri endpointUri) {
    final origin = CloudSubsetOrigin.fromUri(endpointUri);
    _revokedBeforeHydration.remove(origin);
    _authorizedOrigins.add(origin);
    _schedulePersist();
    return origin;
  }

  /// 撤销指定服务地址对应 Origin 的授权并异步落盘。
  void revoke(Uri endpointUri) {
    final origin = CloudSubsetOrigin.fromUri(endpointUri);
    _revokedBeforeHydration.add(origin);
    _authorizedOrigins.remove(origin);
    _schedulePersist();
  }

  /// 清空全部云端授权记录并异步落盘。
  void clear() {
    _revokedBeforeHydration.addAll(_authorizedOrigins);
    _authorizedOrigins.clear();
    _schedulePersist();
  }

  /// 判断目标请求地址的 `(scheme, host, port)` Origin 是否已获得显式授权。
  bool isAuthorized(Uri endpointUri) {
    final origin = CloudSubsetOrigin.fromUri(endpointUri);
    return _authorizedOrigins.contains(origin);
  }
}

/// 云端子集化单次请求的可取消令牌（与上游按域令牌桥接，支持中途立即关闭底层连接）。
class CloudSubsetCancellationHandle {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  /// 是否已触发取消。
  bool get isCancelled => _cancelled;

  /// 注册底层连接中止回调；若当前已取消则立即同步执行。
  void addCancelListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  /// 触发取消并即时通知所有在途连接中止。
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final snapshot = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final fn in snapshot) {
      try {
        fn();
      } catch (error) {
        developer.log('可恢复异常已记录', name: 'konata.fontinass_cloud_client', error: error);
      }
    }
  }
}

/// 未指定等待时间的临时网关错误，仅允许自动任务短暂退避一次。
final class CloudSubsetUnavailableException extends HttpException {
  CloudSubsetUnavailableException(int status) : super('子集化服务暂时不可用（HTTP $status）');
}

/// 通过云端子集化核验的结果。
class CloudSubsetResult {
  /// 创建云端子集化结果。
  const CloudSubsetResult({
    required this.subsettedAssContent,
    required this.cachedFilePath,
    required this.origin,
    required this.sourceSha1,
    required this.verification,
    this.fromLocalCache = false,
  });

  /// 通过逐事件语义校验的子集化 ASS 正文。
  final String subsettedAssContent;

  /// 本地缓存路径，缓存写入失败时为空字符串。
  final String cachedFilePath;

  /// 实际执行子集化的已授权 Origin。
  final CloudSubsetOrigin origin;

  /// 原始字幕内容 SHA-1 摘要。
  final String sourceSha1;

  /// 语义同构与字体魔数校验报告。
  final AssSemanticVerificationResult verification;

  /// 本次是否直接命中本地已验证缓存。
  final bool fromLocalCache;
}

/// FontInAss 可选云端字幕字体子集化纯净客户端。
///
/// 严格执行四项安全红线：
/// 1. 授权绑定 `(scheme, host, port)` Origin，未授权源直接拒绝；
/// 2. 强制 `followRedirects = false`，遇任何 `301/302/303/307/308` 立即拦截，严禁跨源转发字幕正文；
/// 3. 省略 `X-Filename` 保护隐私，附带 `X-Font-Name-Mode: alias` 与 `X-Fonts-Check: 0`；
/// 4. 响应正文必须先通过 `AssSemanticVerifier` 逐事件语义与零退化检验，再经 `.part -> rename` 原子入库。
class FontInAssCloudClient {
  /// 官方默认 FontInAss 云端字幕字体子集化服务端点地址。
  static const String defaultEndpointUrl = defaultFontSubsetEndpoint;

  /// 创建 FontInAss 云端子集化客户端。
  FontInAssCloudClient({
    required this.authorizationStore,
    StorageRootPort? storageRoot,
    this.requestTimeout = const Duration(seconds: 20),
    this.maxResponseBytes = 48 * 1024 * 1024,
  }) : _storageRoot = storageRoot ?? const PortableStorageRootService();

  /// 逐 Origin 授权仓库。
  final CloudSubsetAuthorizationStore authorizationStore;

  final StorageRootPort _storageRoot;

  /// 单次请求超时上限。
  final Duration requestTimeout;

  /// 云端返回子集化字幕体积上限（48 MiB，含内嵌 UUE 字体）。
  final int maxResponseBytes;

  _SubsetSessionCache? _session;
  Future<void>? _closing;
  Future<_SubsetSessionCache> _openSession() async {
    final cache = _session ??= _SubsetSessionCache(_storageRoot);
    try {
      await cache.directory;
      return cache;
    } on FileSystemException {
      if (_session == cache) _session = null;
      rethrow;
    }
  }

  /// 提前回收上次异常退出的缓存。正常播放也会按需初始化。
  Future<void> initializeSessionCache() async {
    try {
      await _openSession();
    } on FileSystemException catch (error) {
      developer.log('暂时无法初始化字幕缓存', name: 'konata.fontinass_cloud_client', error: error);
    }
  }

  /// 使旧请求立即失效并等待本次缓存清理。再次播放会创建独立的新会话。
  Future<void> disposeSessionCache() {
    final cache = _session;
    if (cache == null) return _closing ?? Future.value();
    _session = null;
    return _closing = Future.wait<void>([?_closing, cache.dispose()]).then((_) {});
  }

  /// 只读取本次运行中已授权且通过核验的缓存，任何情况下均不发起网络请求。
  Future<CloudSubsetResult?> readCachedSubset({required Uri endpointUri, required String originalAssContent}) async {
    try {
      if (!authorizationStore.isAuthorized(endpointUri)) return null;
      final cache = await _openSession();
      if (!cache.hasEntries) return null;
      final (source, fingerprint, _) = await _SubsetWorker.source(originalAssContent);
      if (cache != _session || !authorizationStore.isAuthorized(endpointUri)) return null;
      final file = await cache.fileFor(endpointUri, fingerprint);
      final hit = await _read(cache, file, endpointUri, source);
      return cache == _session && authorizationStore.isAuthorized(endpointUri) ? hit : null;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  Future<CloudSubsetResult?> _read(_SubsetSessionCache cache, File file, Uri endpoint, String sha) async {
    final cached = await cache.read(file, maxResponseBytes);
    if (cached == null || cache != _session || !cached.verification.isValid) return null;
    return CloudSubsetResult(
      subsettedAssContent: cached.text,
      cachedFilePath: file.path,
      origin: CloudSubsetOrigin.fromUri(endpoint),
      sourceSha1: sha,
      verification: cached.verification,
      fromLocalCache: true,
    );
  }

  /// 执行一次受 Origin 授权、禁重定向与逐事件语义校验保护的云端子集化请求。
  Future<CloudSubsetResult> requestSubset({
    required Uri endpointUri,
    required String originalAssContent,
    bool requireEmbeddedFonts = false,
    CloudSubsetCancellationHandle? cancellation,
    bool Function()? isTaskAlive,
  }) async {
    final origin = CloudSubsetOrigin.fromUri(endpointUri);
    if (!authorizationStore.isAuthorized(endpointUri)) {
      throw CloudSubsetUnauthorizedException(origin);
    }
    _throwIfAborted(cancellation, isTaskAlive, endpointUri);

    final cache = await _openSession();
    bool alive() => cache == _session && (isTaskAlive?.call() ?? true);
    void check() => _throwIfAborted(cancellation, alive, endpointUri);
    final (srcSha1, fingerprint, srcBytes) = await _SubsetWorker.source(originalAssContent);
    check();
    File? cacheFile = await cache.fileFor(endpointUri, fingerprint);
    final cached = await _read(cache, cacheFile, endpointUri, srcSha1);
    check();
    if (cached != null && (!requireEmbeddedFonts || cached.verification.verifiedEmbeddedFontCount > 0)) return cached;

    final httpClient = HttpClient()..connectionTimeout = requestTimeout;
    // 请求从连接到收完正文共用同一时限，避免零星到达的数据一直延长等待。
    var expired = false;
    final deadline = Timer(requestTimeout, () {
      expired = true;
      httpClient.close(force: true);
    });
    var abortedBySignal = false;
    void abortHttp() {
      abortedBySignal = true;
      httpClient.close(force: true);
    }

    cancellation?.addCancelListener(abortHttp);

    try {
      final req = await httpClient.postUrl(endpointUri).timeout(requestTimeout);
      check();
      // 严禁任何自动跟随重定向，防止用户字幕正文被 307/308 转发至未授权第三方源。
      req.followRedirects = false;
      req.maxRedirects = 0;
      req.headers.contentType = ContentType.binary;
      req.headers.set('X-Font-Name-Mode', 'alias');
      req.headers.set('X-Fonts-Check', '0');
      // 显式省略 X-Filename，避免泄露用户本地文件名隐私。
      req.headers.removeAll('X-Filename');
      req.contentLength = srcBytes.length;
      req.add(srcBytes);

      final resp = await req.close().timeout(requestTimeout);
      check();

      final status = resp.statusCode;
      if (status >= 300 && status < 400) {
        throw CloudSubsetRedirectBlockedException(
          statusCode: status,
          location: resp.headers.value(HttpHeaders.locationHeader),
        );
      }

      if ((status == 502 || status == 503 || status == 504) && resp.headers[HttpHeaders.retryAfterHeader] == null) {
        throw CloudSubsetUnavailableException(status);
      }
      if (status < 200 || status >= 300) {
        throw HttpException('云端子集化服务返回异常状态码: HTTP $status', uri: endpointUri);
      }

      final chunks = <Uint8List>[];
      var length = 0;
      await for (final chunk in resp.timeout(requestTimeout)) {
        check();
        length += chunk.length;
        if (length > maxResponseBytes) {
          throw const FormatException('云端子集化响应体积超出安全上限');
        }
        chunks.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
      }

      deadline.cancel();
      if (expired) throw TimeoutException('子集化请求超时', requestTimeout);
      check();
      final body = await _SubsetWorker.response(originalAssContent, chunks, length);
      check();
      if (!body.verification.isValid) {
        throw CloudSubsetSemanticRejectedException(body.verification.failureReason ?? '未知语义失配');
      }
      // 服务找不到所需字体时可能原样回显。播放请求不能将回显当成子集占用整个会话缓存。
      if (requireEmbeddedFonts && body.verification.verifiedEmbeddedFontCount == 0) {
        throw const CloudSubsetSemanticRejectedException('子集化结果没有内嵌字体');
      }

      try {
        await cache.write(cacheFile, body, check);
      } on FileSystemException catch (error) {
        // 已通过完整校验的正文仍可用于本次播放，不因缓存磁盘写入失败丢弃。
        developer.log('子集缓存写入失败，本次仅在内存使用', name: 'konata.fontinass_cloud_client', error: error);
        cacheFile = null;
      }
      check();
      return CloudSubsetResult(
        subsettedAssContent: body.text,
        cachedFilePath: cacheFile?.path ?? '',
        origin: origin,
        sourceSha1: srcSha1,
        verification: body.verification,
        fromLocalCache: false,
      );
    } on CloudSubsetCancelledException {
      rethrow;
    } on CloudSubsetRedirectBlockedException {
      rethrow;
    } on CloudSubsetSemanticRejectedException {
      rethrow;
    } on CloudSubsetUnauthorizedException {
      rethrow;
    } catch (e) {
      if (abortedBySignal ||
          (cancellation?.isCancelled ?? false) ||
          !alive() ||
          !authorizationStore.isAuthorized(endpointUri)) {
        throw const CloudSubsetCancelledException();
      }
      if (expired) throw TimeoutException('子集化请求超时', requestTimeout);
      rethrow;
    } finally {
      deadline.cancel();
      httpClient.close(force: true);
    }
  }

  void _throwIfAborted(CloudSubsetCancellationHandle? cancellation, bool Function()? isTaskAlive, Uri endpointUri) {
    if (cancellation?.isCancelled ?? false) {
      throw const CloudSubsetCancelledException('云端子集化任务已主动取消');
    }
    if (isTaskAlive != null && !isTaskAlive()) {
      throw const CloudSubsetCancelledException('云端子集化分域任务令牌已失效');
    }
    if (!authorizationStore.isAuthorized(endpointUri)) {
      throw const CloudSubsetCancelledException('目标 Origin 授权已在中途撤销');
    }
  }
}
