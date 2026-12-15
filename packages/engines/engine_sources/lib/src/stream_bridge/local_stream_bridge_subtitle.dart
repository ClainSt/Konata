part of 'local_stream_bridge.dart';

/// 每个播放网桥独立限流，避免一次命中大量语言文件时耗尽远程连接。
final class _SubtitleTransfers {
  static const _limit = 6;
  int _active = 0;
  final _waiting = Queue<Completer<void>>();
  final _inflight =
      <(String, String, String, String), Future<MaterializedSubtitleRecord?>>{};

  Future<MaterializedSubtitleRecord?> schedule(
    (String, String, String, String) key,
    Future<MaterializedSubtitleRecord?> Function() task,
  ) => _inflight.putIfAbsent(
    key,
    () => _run(task).whenComplete(() {
      unawaited(_inflight.remove(key));
    }),
  );

  Future<MaterializedSubtitleRecord?> _run(
    Future<MaterializedSubtitleRecord?> Function() task,
  ) async {
    if (_active >= _limit) {
      final ready = Completer<void>();
      _waiting.add(ready);
      await ready.future;
    } else {
      _active++;
    }
    try {
      return await task();
    } on FileSystemException {
      // 单个文件消失或缓存失效不影响其余字幕。
      return null;
    } finally {
      if (_waiting.isEmpty) {
        _active--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }
}

extension _LocalStreamBridgeSubtitleImpl on LocalStreamBridge {
  static String _subtitlePathBucket(String sourceId, String canonicalRelPath) {
    return sha1
        .convert(utf8.encode('$sourceId\x00$canonicalRelPath'))
        .toString()
        .substring(0, 16);
  }

  static String _subtitleVersionBucket(String validator) {
    if (validator.isEmpty) return 'v_default';
    final digest = sha1.convert(utf8.encode(validator)).toString();
    return 'v_${digest.substring(0, 12)}';
  }

  Future<Directory> _ensureWorkSubtitleStageDir(String workId) async {
    final dirHash = sha1
        .convert(utf8.encode(workId))
        .toString()
        .substring(0, 12);
    final tempRoot = await _storageRoot.ensureTempDirPath();
    final targetDir = Directory(
      p.join(tempRoot, StoragePathNames.subtitleStageSubdir, dirHash),
    );
    if (!targetDir.existsSync()) {
      await targetDir.create(recursive: true);
    }
    return targetDir;
  }

  Future<bool> _isValidCachedSubtitleFile(File file) async {
    if (!file.existsSync()) return false;
    final len = await file.length();
    return len > 0 && len <= StreamBridgeConfig.maxSubtitleMaterializeBytes;
  }

  Future<String> _computeFileSha1(File file) async {
    final digestSink = _SingleDigestSink();
    final input = sha1.startChunkedConversion(digestSink);
    await for (final chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return digestSink.digest?.toString() ?? '';
  }

  Future<List<String>> _resolveExistingCachedSubtitlesImpl({
    required String workId,
    required List<String> subtitleRelativePaths,
    String? sourceId,
    Map<String, String>? validatorsByPath,
  }) async {
    if (subtitleRelativePaths.isEmpty) return const <String>[];
    final targetDir = await _ensureWorkSubtitleStageDir(workId);
    final resolvedSourceId = (sourceId == null || sourceId.isEmpty)
        ? workId
        : sourceId;
    final hits = <String>[];
    for (final relPath in subtitleRelativePaths) {
      final canonical = LocalStreamBridge.canonicalizeSubtitleRelativePath(
        relPath,
      );
      final baseName = p.posix.basename(canonical);
      if (!SubtitleMatcher.isSubtitleFile(baseName)) continue;

      final pathBucketDir = Directory(
        p.join(
          targetDir.path,
          _subtitlePathBucket(resolvedSourceId, canonical),
        ),
      );
      if (!pathBucketDir.existsSync()) continue;

      final explicitValidator = validatorsByPath?[relPath]?.trim();
      if (explicitValidator != null && explicitValidator.isNotEmpty) {
        final destFile = File(
          p.join(
            pathBucketDir.path,
            _subtitleVersionBucket(explicitValidator),
            baseName,
          ),
        );
        if (await _isValidCachedSubtitleFile(destFile)) {
          hits.add(destFile.path);
        }
        continue;
      }

      // 未显式提供源版本验证器时，仅在当前隔离桶内检索最新有效文件。
      File? newestCandidate;
      DateTime? newestMtime;
      await for (final entity in pathBucketDir.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final candidate = File(p.join(entity.path, baseName));
        if (!await _isValidCachedSubtitleFile(candidate)) continue;
        final stat = candidate.statSync();
        if (newestMtime == null || stat.modified.isAfter(newestMtime)) {
          newestMtime = stat.modified;
          newestCandidate = candidate;
        }
      }
      if (newestCandidate != null) {
        hits.add(newestCandidate.path);
      }
    }
    return hits;
  }

  Future<List<MaterializedSubtitleRecord>>
  _materializeRemoteSubtitleRecordsImpl({
    required ByteRangeReadableGateway gateway,
    required String workId,
    required List<String> subtitleRelativePaths,
    String? sourceId,
    Map<String, String>? validatorsByPath,
  }) async {
    if (subtitleRelativePaths.isEmpty) {
      return const <MaterializedSubtitleRecord>[];
    }
    final targetDir = await _ensureWorkSubtitleStageDir(workId);
    final resolvedSourceId = (sourceId == null || sourceId.isEmpty)
        ? workId
        : sourceId;

    final results = await Future.wait(
      subtitleRelativePaths.map((relPath) {
        final explicit = validatorsByPath?[relPath]?.trim() ?? '';
        return _subtitleTransfers.schedule(
          (workId, resolvedSourceId, relPath, explicit),
          () => _loadSubtitleFile(
            relPath: relPath,
            explicitValidator: explicit,
            targetDir: targetDir,
            gateway: gateway,
            resolvedSourceId: resolvedSourceId,
          ),
        );
      }),
    );
    return results.whereType<MaterializedSubtitleRecord>().toList(
      growable: false,
    );
  }

  Future<MaterializedSubtitleRecord?> _loadSubtitleFile({
    required String relPath,
    required String explicitValidator,
    required Directory targetDir,
    required ByteRangeReadableGateway gateway,
    required String resolvedSourceId,
  }) async {
    final canonical = LocalStreamBridge.canonicalizeSubtitleRelativePath(
      relPath,
    );
    final baseName = p.posix.basename(canonical);
    if (!SubtitleMatcher.isSubtitleFile(baseName)) return null;
    int? probedLen;
    String? probedValidator;
    try {
      if (gateway is FileValidatorProbeGateway) {
        final meta = await gateway.probeFileMetadata(relPath);
        probedLen = meta.length;
        probedValidator = meta.validator?.trim();
      } else {
        probedLen = await gateway.probeFileLength(relPath);
      }
      if (probedLen != null &&
          probedLen > StreamBridgeConfig.maxSubtitleMaterializeBytes) {
        return null;
      }
    } on Object catch (error) {
      developer.log(
        '探测字幕元信息失败，继续直接拉取',
        name: 'konata.local_stream_bridge',
        error: error,
      );
    }

    // 单文件探测比预读目录更新。仅有长度时不能认定同大小字幕内容相同。
    final effectiveValidator = (probedValidator?.isNotEmpty ?? false)
        ? probedValidator!
        : explicitValidator;
    final cacheKey = LocalStreamBridge.buildSubtitleCacheKey(
      sourceId: resolvedSourceId,
      relativePath: canonical,
      validator: effectiveValidator,
    );
    final pathBucket = _subtitlePathBucket(resolvedSourceId, canonical);
    final versionBucket = _subtitleVersionBucket(effectiveValidator);
    final versionDir = Directory(
      p.join(targetDir.path, pathBucket, versionBucket),
    );
    final destFile = File(p.join(versionDir.path, baseName));

    // 命中同键且字节完整的已落盘缓存直接计算校验和返回，零重复下载。
    if (effectiveValidator.isNotEmpty && destFile.existsSync()) {
      final existingLen = await destFile.length();
      final lenMatches =
          probedLen == null || probedLen <= 0 || existingLen == probedLen;
      if (existingLen > 0 &&
          existingLen <= StreamBridgeConfig.maxSubtitleMaterializeBytes &&
          lenMatches) {
        final digest = await _computeFileSha1(destFile);
        return MaterializedSubtitleRecord(
          relativePath: relPath,
          localFilePath: destFile.path,
          sourceSha1: digest,
          byteLength: existingLen,
          cacheKey: cacheKey,
          validator: effectiveValidator,
        );
      }
    }

    await versionDir.create(recursive: true);
    final partFile = File(
      p.join(versionDir.path, '.part.${_newSessionToken()}'),
    );
    final digestSink = _SingleDigestSink();
    final sha1Input = sha1.startChunkedConversion(digestSink);
    var writtenBytes = 0;
    var failed = false;
    String? streamValidator;
    try {
      final sink = partFile.openWrite();
      // 文件流可能在远程首块数据抵达前就无法创建，立即接住异步错误。
      final closed = sink.done.then<void>(
        (_) {},
        onError: (Object _) {
          failed = true;
        },
      );
      try {
        final Stream<List<int>> stream;
        if (gateway is ValidatedByteRangeGateway) {
          final validated = await gateway.openValidatedByteRange(
            relPath,
            start: 0,
          );
          streamValidator = validated.strongValidator?.trim();
          stream = validated.stream;
        } else {
          stream = await gateway.openByteRange(relPath, start: 0);
        }
        await for (final chunk in stream.timeout(
          StreamBridgeConfig.socketIdleTimeout,
        )) {
          if (chunk.isEmpty) continue;
          writtenBytes += chunk.length;
          if (failed ||
              writtenBytes > StreamBridgeConfig.maxSubtitleMaterializeBytes) {
            failed = true;
            break;
          }
          sink.add(chunk);
          sha1Input.add(chunk);
        }
        if (!failed) await sink.flush();
      } finally {
        await sink.close();
        await closed;
      }
    } on Object {
      failed = true;
    } finally {
      sha1Input.close();
    }
    final lengthValid =
        writtenBytes > 0 &&
        writtenBytes <= StreamBridgeConfig.maxSubtitleMaterializeBytes &&
        (probedLen == null || probedLen <= 0 || writtenBytes == probedLen);
    final srcDigest = digestSink.digest;
    if (failed || !lengthValid || srcDigest == null) {
      if (partFile.existsSync()) {
        await partFile.delete().catchError((_) => partFile);
      }
      return null;
    }

    var finalValidator = effectiveValidator;
    var finalCacheKey = cacheKey;
    var finalDestFile = destFile;
    // 真实响应带回的新版本优先。缺少版本号时按内容分开保存，避免覆盖正在使用的字幕。
    if (streamValidator != null && streamValidator.isNotEmpty) {
      finalValidator = streamValidator;
    } else if (effectiveValidator.isEmpty) {
      finalValidator = 'sha1:$srcDigest';
    }
    if (finalValidator != effectiveValidator) {
      finalCacheKey = LocalStreamBridge.buildSubtitleCacheKey(
        sourceId: resolvedSourceId,
        relativePath: canonical,
        validator: finalValidator,
      );
      final upgradedDir = Directory(
        p.join(
          targetDir.path,
          pathBucket,
          _subtitleVersionBucket(finalValidator),
        ),
      );
      finalDestFile = File(p.join(upgradedDir.path, baseName));
    }

    try {
      if (finalValidator != effectiveValidator) {
        await finalDestFile.parent.create(recursive: true);
      }
      await AtomicFileWriter.replaceFile(
        partFile,
        finalDestFile,
        expectedLength: writtenBytes,
      );
    } on Object {
      if (partFile.existsSync()) {
        await partFile.delete().catchError((_) => partFile);
      }
      return null;
    }

    return MaterializedSubtitleRecord(
      relativePath: relPath,
      localFilePath: finalDestFile.path,
      sourceSha1: srcDigest.toString(),
      byteLength: writtenBytes,
      cacheKey: finalCacheKey,
      validator: finalValidator,
    );
  }
}
