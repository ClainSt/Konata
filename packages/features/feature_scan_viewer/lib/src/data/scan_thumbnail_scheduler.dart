import 'dart:async';
import 'dart:collection';
import 'dart:developer' as developer;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'scan_header_probe.dart';
import 'scan_image_identity.dart';
import 'scan_stream_resources.dart';

/// 单个扫图微缩图加载任务的取消凭证。
final class ScanThumbnailTicket {
  ScanThumbnailTicket._(this._onCancel);

  final void Function() _onCancel;
  bool _cancelled = false;

  /// 当前取消凭证是否已被触发。
  bool get isCancelled => _cancelled;

  /// 请求取消该微缩图加载任务（队列中立即移出，下载中立即中止流并关闭网关）。
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _onCancel();
  }
}

final class _QueuedScanJob {
  _QueuedScanJob({
    required this.id,
    required this.workId,
    required this.workTitle,
    required this.variant,
    required this.source,
    required this.maxSide,
    required this.completer,
  });

  final int id;
  final String workId;
  final String? workTitle;
  final MediaVariant variant;
  final MediaSourceView source;
  final int maxSide;
  final Completer<Uint8List> completer;
  bool cancelled = false;
  bool preempted = false;
  int runEpoch = 0;
  ScanImageStream? activeRead;
}

/// 扫图微缩图三级按源并发调度器与自然宽高比索引中心（严格零原图落盘）。
///
/// 核心调度纪律：
/// 1. 优先零开销命中 `photos/<作品>/scans/<hash>.webp`，并从帧头瞬时还原自然宽高比；
/// 2. 命中失效时按源协议三级隔离调度：
///    - 本地磁盘（[MediaSourceKind.local]）并发上限默认 `4`（LIFO）；
///    - 局域网共享（[MediaSourceKind.smb]）并发上限默认 `2`（LIFO）；
///    - 远程网络（[MediaSourceKind.webdav]）严格串行 `concurrency = 1` + LIFO 栈；
/// 3. 支持引用计数式 [pauseRemote] / [resumeRemote]，让前景灯箱独占远端通道；
/// 4. 划走、切换分组或释放页面触发取消时，立即从队列移出并切断在途流连接。
final class ScanThumbnailScheduler {
  /// 创建扫图微缩图并发调度器。
  ScanThumbnailScheduler({
    required this._photosStorage,
    MediaSourceGatewayFactoryPort? gatewayFactory,
    ScanSourceStreamOpener? streamOpener,
    this._diagnosticLog,
    this.localMaxConcurrency = 4,
    this.smbMaxConcurrency = 2,
    this.maxSourceBytes = 30 * 1024 * 1024,
    this.defaultMaxSide = 360,
  }) : _gatewayFactory = gatewayFactory ?? MediaSourceGatewayFactory(),
       _customStreamOpener = streamOpener;

  final PhotosStorage _photosStorage;
  final MediaSourceGatewayFactoryPort _gatewayFactory;
  final ScanSourceStreamOpener? _customStreamOpener;
  final DiagnosticLogPort? _diagnosticLog;

  /// 本地磁盘源最大并发数（默认 4）。
  final int localMaxConcurrency;

  /// 局域网共享源最大并发数（默认 2）。
  final int smbMaxConcurrency;

  /// 单张扫图微缩图生成期间的最大流式读取上限（默认 30 MiB）。
  final int maxSourceBytes;

  /// 缩略图长边最大像素尺寸（默认 360px）。
  final int defaultMaxSide;

  // 读取磁盘缩略图时尚未进入协议队列，也要响应切换分卷和离开页面。
  final _checkingCache = <_QueuedScanJob>{};
  bool _cancellingAll = false;

  int _nextJobId = 0;

  // 本地并发 LIFO 栈。
  final List<_QueuedScanJob> _localPending = <_QueuedScanJob>[];
  final Set<_QueuedScanJob> _localActive = <_QueuedScanJob>{};

  // 局域网共享并发上限 2 的 LIFO 栈。
  final ListQueue<_QueuedScanJob> _smbPendingLifo = ListQueue<_QueuedScanJob>();
  final Set<_QueuedScanJob> _smbActive = <_QueuedScanJob>{};

  // 远程单通道串行 LIFO 栈（后进入可视区的卡片优先拉取）。
  final ListQueue<_QueuedScanJob> _webdavPendingLifo =
      ListQueue<_QueuedScanJob>();
  _QueuedScanJob? _webdavActive;

  // 远程通道引用计数暂停锁（用于灯箱浏览原图期间避让背景微缩图）。
  int _remotePauseCount = 0;

  // 已解析的自然宽高比内存索引。
  final _ratios = ScanAspectRatios();
  final _probing = <ScanImageIdentity, Completer<void>>{};
  int _probeGeneration = 0;

  /// 自然宽高比修订版本号（供等高瀑布流平滑更新已发现比例）。
  final ValueNotifier<int> aspectRatioRevision = ValueNotifier<int>(0);

  bool _disposed = false;

  /// 当前远程微缩图拉取通道是否处于暂停避让状态。
  bool get isRemotePaused => _remotePauseCount > 0;

  /// 当前处于活跃传输中的本地流数量（严格 `<= localMaxConcurrency`）。
  int get activeLocalCount => _localActive.length;

  /// 当前正在排队等待的本地任务数量。
  int get pendingLocalCount => _localPending.length;

  /// 当前处于活跃传输中的远程网络流数量（严格 `<= 1`）。
  int get activeWebDavCount => _webdavActive == null ? 0 : 1;

  /// 当前处于活跃传输中的局域网共享流数量（严格 `<= smbMaxConcurrency`）。
  int get activeSmbCount => _smbActive.length;

  /// 当前处于活跃传输中的全部远程流总数。
  int get activeRemoteCount => activeWebDavCount + activeSmbCount;

  /// 当前正在排队等待的全部远程任务总数。
  int get pendingRemoteCount =>
      _webdavPendingLifo.length + _smbPendingLifo.length;

  /// 查询指定扫图变体已缓存的自然宽高比（未知时返回 `null`）。
  double? cachedAspectRatio(String variantId, {ScanImageIdentity? image}) =>
      _ratios.lookup(variantId, image);

  /// 写入单张扫图测得的自然宽高比，数值发生实质变化时推进修订号。
  void recordAspectRatio(
    String variantId,
    double ratio, {
    ScanImageIdentity? image,
  }) {
    if (!_disposed && _ratios.store(variantId, image, ratio)) {
      aspectRatioRevision.value++;
    }
  }

  /// 暂停后台远程微缩图调度，让前景灯箱独占远端通道。
  ///
  /// 传入 `abortActive: true` 时抢占中止已在途的远程缩略图流并退回队列，
  /// 灯箱关闭调用 [resumeRemote] 后按 LIFO 顺序续传。
  void pauseRemote({bool abortActive = false}) {
    _remotePauseCount++;
    if (!abortActive) return;

    final activeWebdav = _webdavActive;
    if (activeWebdav != null) {
      _webdavActive = null;
      _preemptAndRequeue(activeWebdav, _webdavPendingLifo);
    }
    for (final activeSmb in _smbActive.toList(growable: false)) {
      _smbActive.remove(activeSmb);
      _preemptAndRequeue(activeSmb, _smbPendingLifo);
    }
  }

  void _preemptAndRequeue(
    _QueuedScanJob job,
    ListQueue<_QueuedScanJob> pendingQueue,
  ) {
    if (job.cancelled || _disposed) return;
    job.preempted = true;
    job.runEpoch++;
    unawaited(job.activeRead?.cancel());
    job.activeRead = null;
    if (!pendingQueue.contains(job)) {
      pendingQueue.addLast(job);
    }
  }

  /// 恢复后台远程微缩图调度并立即驱动待排队任务。
  void resumeRemote() {
    if (_remotePauseCount > 0) {
      _remotePauseCount--;
    }
    if (_remotePauseCount == 0 && !_disposed) {
      _pumpWebDav();
      _pumpSmb();
    }
  }

  /// 仅读取本地已落盘的 `.webp` 微缩图缓存（绝不触发网络请求或原图解码）。
  Future<Uint8List?> readCachedThumbnailOnly({
    required String workId,
    String? workTitle,
    required MediaVariant variant,
    MediaSourceView? source,
  }) async {
    if (_disposed) return null;
    final cached = await _readUsableCachedThumbnail(
      workId: workId,
      workTitle: workTitle,
      variant: variant,
      source: source,
    );
    if (_disposed || cached == null) return null;
    recordAspectRatio(
      variant.id,
      cached.ratio,
      image: scanImageIdentity(variant, source),
    );
    return cached.bytes;
  }

  // 仅在解码器实际报告损坏后计算摘要。后续读到新内容仍可直接复用。
  final _damagedThumbnails = <ScanImageIdentity, int>{};

  /// 标记通过文件头校验但无法解码的缩略图，不删除同路径后来写入的有效缓存。
  void rejectThumbnail({
    required MediaVariant variant,
    required MediaSourceView? source,
    required Uint8List bytes,
  }) {
    if (_disposed || bytes.isEmpty) return;
    final image = scanImageIdentity(variant, source);
    _damagedThumbnails.remove(image);
    _damagedThumbnails[image] = Object.hashAll(bytes);
    if (_damagedThumbnails.length > 128) {
      _damagedThumbnails.remove(_damagedThumbnails.keys.first);
    }
  }

  // 缓存是可再生派生数据，不能让损坏缓存阻断原图的正常读取。
  Future<({Uint8List bytes, double ratio})?> _readUsableCachedThumbnail({
    required String workId,
    String? workTitle,
    required MediaVariant variant,
    MediaSourceView? source,
  }) async {
    try {
      if (source != null && variant.sourceId != source.id.value) return null;
      final cached = await _photosStorage.readScanThumbnail(
        workId: workId,
        title: workTitle,
        variantId: variant.id,
        relativePath: variant.relativePath,
        fileSize: variant.fileSize,
        source: source,
        remoteFileId: variant.remoteFileId,
      );
      if (cached == null || cached.isEmpty) return null;
      if (_damagedThumbnails.isNotEmpty) {
        final image = scanImageIdentity(variant, source);
        final damaged = _damagedThumbnails[image];
        if (damaged != null) {
          if (Object.hashAll(cached) == damaged) return null;
          _damagedThumbnails.remove(image);
        }
      }
      final ratio = ImageHeaderParser.parseAspectRatio(cached);
      final validContainer =
          cached.length >= 16 &&
          String.fromCharCodes(cached.sublist(0, 4)) == 'RIFF' &&
          String.fromCharCodes(cached.sublist(8, 12)) == 'WEBP' &&
          ByteData.sublistView(cached).getUint32(4, Endian.little) ==
              cached.length - 8;
      if (!validContainer || ratio == null) {
        _logWarn(
          code: 'SCAN_THUMB_CACHE_INVALID',
          message: '扫图微缩图缓存无效，将重新生成',
          error: StateError('微缩图缓存容器或尺寸无效'),
        );
        return null;
      }
      return (bytes: cached, ratio: ratio);
    } catch (error, stackTrace) {
      _logWarn(
        code: 'SCAN_THUMB_CACHE_READ_FAIL',
        message: '读取扫图微缩图缓存出现可恢复异常',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  /// 零远程请求预热一批扫图的自然宽高比：
  /// - 优先读取已落盘 `.webp` 前 32 字节帧头；
  /// - 仅对未缓存的本地磁盘源，在隔离线程中只读文件前 64 KB 解析帧头；
  /// - 对未缓存的远程源严禁发送任何探测包。
  Future<void> prewarmCachedAndLocalAspectRatios({
    required String workId,
    String? workTitle,
    required List<MediaVariant> variants,
    required Map<String, MediaSourceView> sourcesById,
  }) async {
    if (_disposed || variants.isEmpty) return;
    final group = Completer<void>();
    final waiting = <Future<void>>{};
    final targets = <ScanHeaderTarget>[];
    for (final page in variants) {
      final source = sourcesById[page.sourceId];
      if (source != null && source.id.value != page.sourceId) continue;
      final image = scanImageIdentity(page, source);
      if (_ratios.lookup(page.id, image) != null) continue;
      final pending = _probing[image];
      if (pending != null) {
        if (pending != group) waiting.add(pending.future);
        continue;
      }
      _probing[image] = group;
      targets.add((image: image, source: source));
    }
    if (targets.isNotEmpty) {
      final generation = _probeGeneration;
      bool current() => !_disposed && generation == _probeGeneration;
      try {
        final directory = await _photosStorage.resolveSubfolderDirectory(
          workId,
          PhotoSubfolder.scans,
          title: workTitle,
        );
        // 分批限制长画册的后台读取量。切页时不再安排下一批。
        const batchSize = 512;
        for (
          var start = 0;
          start < targets.length && current();
          start += batchSize
        ) {
          final batch = targets.length <= batchSize
              ? targets
              : targets.sublist(
                  start,
                  math.min(start + batchSize, targets.length),
                );
          final ratios = await probeScanHeaders(directory.path, batch);
          if (!current()) break;
          var updated = false;
          for (final entry in ratios.entries) {
            final key = entry.key;
            // 原图已先到达时保留原始尺寸。
            if (_ratios.lookup(key.id, key) == null) {
              updated = _ratios.store(key.id, key, entry.value) || updated;
            }
          }
          if (updated) aspectRatioRevision.value++;
        }
      } catch (error, trace) {
        _logWarn(
          code: 'SCAN_LOCAL_HEADER_PROBE_FAIL',
          message: '批量预热扫图宽高比失败',
          error: error,
          stackTrace: trace,
        );
      } finally {
        for (final target in targets) {
          if (_probing[target.image] == group) {
            _probing.remove(target.image);
          }
        }
        group.complete();
      }
    }
    if (waiting.isNotEmpty) await Future.wait(waiting);
  }

  /// 提交一次扫图微缩图加载任务，返回结果期约与可即时切断连接的取消凭证。
  ({Future<Uint8List> future, ScanThumbnailTicket ticket}) schedule({
    required String workId,
    String? workTitle,
    required MediaVariant variant,
    required MediaSourceView? source,
    int? maxSide,
  }) {
    final completer = Completer<Uint8List>();
    if (_disposed || source == null || source.id.value != variant.sourceId) {
      completer.complete(Uint8List(0));
      return (future: completer.future, ticket: ScanThumbnailTicket._(() {}));
    }

    final job = _QueuedScanJob(
      id: ++_nextJobId,
      workId: workId,
      workTitle: workTitle,
      variant: variant,
      source: source,
      maxSide: maxSide ?? defaultMaxSide,
      completer: completer,
    );

    final ticket = ScanThumbnailTicket._(() => _cancelJob(job));
    _checkingCache.add(job);
    unawaited(_startOrEnqueue(job));
    return (future: completer.future, ticket: ticket);
  }

  Future<void> _startOrEnqueue(_QueuedScanJob job) async {
    if (job.cancelled || _disposed) {
      if (!job.completer.isCompleted) {
        job.completer.complete(Uint8List(0));
      }
      return;
    }

    // 优先命中本地落盘微缩图缓存（零网络请求）。
    final cached = await _readUsableCachedThumbnail(
      workId: job.workId,
      workTitle: job.workTitle,
      variant: job.variant,
      source: job.source,
    );
    _checkingCache.remove(job);
    if (job.cancelled || _disposed) {
      if (!job.completer.isCompleted) {
        job.completer.complete(Uint8List(0));
      }
      return;
    }
    if (cached != null) {
      recordAspectRatio(
        job.variant.id,
        cached.ratio,
        image: scanImageIdentity(job.variant, job.source),
      );
      if (!job.completer.isCompleted) job.completer.complete(cached.bytes);
      return;
    }

    switch (job.source.kind) {
      case MediaSourceKind.local:
        _localPending.add(job);
        _pumpLocal();
      case MediaSourceKind.smb:
        _smbPendingLifo.addLast(job);
        _pumpSmb();
      case MediaSourceKind.cloudDrive:
      case MediaSourceKind.webdav:
        _webdavPendingLifo.addLast(job);
        _pumpWebDav();
    }
  }

  void _pumpLocal() {
    while (!_disposed &&
        _localActive.length < localMaxConcurrency &&
        _localPending.isNotEmpty) {
      final next = _localPending.removeLast();
      if (next.cancelled) {
        if (!next.completer.isCompleted) {
          next.completer.complete(Uint8List(0));
        }
        continue;
      }
      _localActive.add(next);
      final epoch = ++next.runEpoch;
      unawaited(
        _runJob(next, epoch).whenComplete(() {
          if (epoch == next.runEpoch) {
            _localActive.remove(next);
            _pumpLocal();
          }
        }),
      );
    }
  }

  void _pumpSmb() {
    while (!_disposed &&
        !isRemotePaused &&
        _smbActive.length < smbMaxConcurrency &&
        _smbPendingLifo.isNotEmpty) {
      final next = _smbPendingLifo.removeLast();
      if (next.cancelled) {
        if (!next.completer.isCompleted) {
          next.completer.complete(Uint8List(0));
        }
        continue;
      }
      _smbActive.add(next);
      next.preempted = false;
      final epoch = ++next.runEpoch;
      unawaited(
        _runJob(next, epoch).whenComplete(() {
          if (epoch == next.runEpoch) {
            _smbActive.remove(next);
            _pumpSmb();
          }
        }),
      );
    }
  }

  void _pumpWebDav() {
    while (!_disposed &&
        !isRemotePaused &&
        _webdavActive == null &&
        _webdavPendingLifo.isNotEmpty) {
      final next = _webdavPendingLifo.removeLast();
      if (next.cancelled) {
        if (!next.completer.isCompleted) {
          next.completer.complete(Uint8List(0));
        }
        continue;
      }
      _webdavActive = next;
      next.preempted = false;
      final epoch = ++next.runEpoch;
      unawaited(
        _runJob(next, epoch).whenComplete(() {
          if (epoch == next.runEpoch && identical(_webdavActive, next)) {
            _webdavActive = null;
            _pumpWebDav();
          }
        }),
      );
    }
  }

  static bool _isJobStale(_QueuedScanJob job, int epoch) =>
      job.preempted || epoch != job.runEpoch;

  static Future<Uint8List> _encodeWebpInIsolate(
    Uint8List rgba,
    int width,
    int height,
  ) => Isolate.run(
    () =>
        CompactWebpEncoder.encodeRgba(rgba: rgba, width: width, height: height),
  );

  /// 从灯箱已取得的原图生成小尺寸内存预览，不调度媒体流、不写磁盘。
  static Future<Uint8List?> createFilmstripPreview(Uint8List rawBytes) async {
    if (rawBytes.isEmpty) return null;
    try {
      final decoded = await _decodeDownsampledRgba(rawBytes, 160);
      if (decoded == null) return null;
      final bytes = await _encodeWebpInIsolate(
        decoded.rgba,
        decoded.width,
        decoded.height,
      );
      return bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  Future<void> _runJob(_QueuedScanJob job, int epoch) async {
    if (job.cancelled || _disposed) {
      if (!job.completer.isCompleted) job.completer.complete(Uint8List(0));
      return;
    }
    if (_isJobStale(job, epoch)) return;

    try {
      // 二次查重：若同文件刚由前一请求写入磁盘则直接复用。
      final secondCheck = await _readUsableCachedThumbnail(
        workId: job.workId,
        workTitle: job.workTitle,
        variant: job.variant,
        source: job.source,
      );
      if (_isJobStale(job, epoch)) return;
      if (job.cancelled || _disposed) {
        if (!job.completer.isCompleted) job.completer.complete(Uint8List(0));
        return;
      }
      if (secondCheck != null) {
        recordAspectRatio(
          job.variant.id,
          secondCheck.ratio,
          image: scanImageIdentity(job.variant, job.source),
        );
        if (!job.completer.isCompleted) {
          job.completer.complete(secondCheck.bytes);
        }
        return;
      }

      final reader = ScanImageStream(
        gatewayFactory: _gatewayFactory,
        source: job.source,
        variant: job.variant,
        maxBytes: maxSourceBytes,
        opener: _customStreamOpener,
        onCleanupError: (error, trace) => _logWarn(
          code: 'SCAN_THUMB_CLOSE_FAIL',
          message: '关闭扫图微缩图流失败',
          error: error,
          stackTrace: trace,
        ),
      );
      job.activeRead = reader;
      final rawBytes = await reader.future;
      if (_isJobStale(job, epoch)) return;
      job.activeRead = null;
      if (job.cancelled || _disposed || rawBytes == null || rawBytes.isEmpty) {
        if (!job.completer.isCompleted) job.completer.complete(Uint8List(0));
        return;
      }

      // 按长边上限硬件降采样解码为像素，并记录原图自然宽高比。
      final decoded = await _decodeDownsampledRgba(rawBytes, job.maxSide);
      if (_isJobStale(job, epoch)) return;
      if (job.cancelled || _disposed || decoded == null) {
        if (!job.completer.isCompleted) job.completer.complete(Uint8List(0));
        return;
      }

      if (decoded.srcWidth > 0 && decoded.srcHeight > 0) {
        recordAspectRatio(
          job.variant.id,
          decoded.srcWidth / decoded.srcHeight,
          image: scanImageIdentity(job.variant, job.source),
        );
      }

      // 后台隔离线程压缩为紧凑微缩图（静态方法隔离，防止捕获不可序列化闭包）。
      final webpBytes = await _encodeWebpInIsolate(
        decoded.rgba,
        decoded.width,
        decoded.height,
      );

      if (_isJobStale(job, epoch)) return;
      if (job.cancelled || _disposed) {
        if (!job.completer.isCompleted) job.completer.complete(Uint8List(0));
        return;
      }

      // 落盘失败不应丢弃已成功生成的微缩图。
      try {
        await _photosStorage.writeScanThumbnail(
          workId: job.workId,
          title: job.workTitle,
          variantId: job.variant.id,
          relativePath: job.variant.relativePath,
          fileSize: job.variant.fileSize,
          source: job.source,
          remoteFileId: job.variant.remoteFileId,
          webpBytes: webpBytes,
        );
      } catch (error, stackTrace) {
        _logWarn(
          code: 'SCAN_THUMB_CACHE_WRITE_FAIL',
          message: '微缩图已生成，缓存写入失败',
          error: error,
          stackTrace: stackTrace,
        );
      }
      if (!_isJobStale(job, epoch) && !job.completer.isCompleted) {
        job.completer.complete(webpBytes);
      }
    } catch (error, stackTrace) {
      _logWarn(
        code: 'SCAN_THUMB_BUILD_FAIL',
        message: '生成扫图微缩图任务失败',
        error: error,
        stackTrace: stackTrace,
      );
      if (!_isJobStale(job, epoch) && !job.completer.isCompleted) {
        job.completer.complete(Uint8List(0));
      }
    } finally {
      if (!_isJobStale(job, epoch)) job.activeRead = null;
    }
  }

  static Future<
    ({Uint8List rgba, int width, int height, int srcWidth, int srcHeight})?
  >
  _decodeDownsampledRgba(Uint8List rawBytes, int maxSide) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.FrameInfo? frame;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(rawBytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final srcW = descriptor.width;
      final srcH = descriptor.height;
      if (srcW <= 0 || srcH <= 0) return null;

      int? targetWidth;
      int? targetHeight;
      if (math.max(srcW, srcH) > maxSide) {
        if (srcW >= srcH) {
          targetWidth = maxSide;
        } else {
          targetHeight = maxSide;
        }
      }

      codec = await descriptor.instantiateCodec(
        targetWidth: targetWidth,
        targetHeight: targetHeight,
      );
      frame = await codec.getNextFrame();
      final byteData = await frame.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (byteData == null) return null;
      final outW = frame.image.width;
      final outH = frame.image.height;
      return (
        rgba: byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        ),
        width: outW,
        height: outH,
        srcWidth: srcW,
        srcHeight: srcH,
      );
    } catch (_) {
      return null;
    } finally {
      frame?.image.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  void _cancelJob(_QueuedScanJob job) {
    if (job.cancelled) return;
    job.cancelled = true;
    job.runEpoch++;
    _localPending.remove(job);
    _smbPendingLifo.remove(job);
    _webdavPendingLifo.remove(job);
    _localActive.remove(job);
    _smbActive.remove(job);
    if (identical(_webdavActive, job)) {
      _webdavActive = null;
    }
    _checkingCache.remove(job);
    unawaited(job.activeRead?.cancel());
    job.activeRead = null;
    if (!job.completer.isCompleted) {
      job.completer.complete(Uint8List(0));
    }
    if (!_disposed && !_cancellingAll) {
      _pumpLocal();
      _pumpSmb();
      _pumpWebDav();
    }
  }

  /// 立即清空所有排队中的任务并强制终止所有活跃流（供切页、切换分卷或退出页面调用）。
  void cancelAll() {
    _probeGeneration++;
    _probing.clear();
    _cancellingAll = true;
    try {
      final jobs = <_QueuedScanJob>[
        ..._checkingCache,
        ..._localPending,
        ..._smbPendingLifo,
        ..._webdavPendingLifo,
        ..._localActive,
        ..._smbActive,
        ?_webdavActive,
      ];
      _localPending.clear();
      _smbPendingLifo.clear();
      _webdavPendingLifo.clear();
      for (final job in jobs) {
        _cancelJob(job);
      }
    } finally {
      _cancellingAll = false;
    }
  }

  /// 释放调度器并中止一切任务。
  void dispose() {
    _disposed = true;
    cancelAll();
    _damagedThumbnails.clear();
    _ratios.clear();
    aspectRatioRevision.dispose();
  }

  void _logWarn({
    required String code,
    required String message,
    required Object error,
    StackTrace? stackTrace,
  }) {
    final log = _diagnosticLog;
    if (log != null) {
      log.logError(
        subsystem: DiagnosticSubsystem.storage,
        code: code,
        message: message,
        error: error,
        stackTrace: stackTrace,
        severity: DiagnosticSeverity.warn,
        source: 'feature_scan_viewer:scan_thumbnail_scheduler.dart',
      );
      return;
    }
    developer.log(
      message,
      name: 'konata.scan_thumbnail_scheduler',
      error: error,
      stackTrace: stackTrace,
    );
  }
}
