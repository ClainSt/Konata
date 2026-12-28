import 'dart:async';
import 'dart:collection';
import 'dart:developer' as developer;

import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import '../sources/source_access_error.dart';
import 'directory_scan_snapshot.dart';
import 'scan_throttle_policy.dart';
import 'source_folder_rules.dart';
import 'subtitle_matcher.dart';
import 'video_copies.dart';

part 'directory_scanner_models.dart';
part 'directory_scanner_retries.dart';

/// 统一异步只读目录扫描器（支持分协议自适应并发、云盘防风控起搏与显式编号免读元数据文件）。
class DirectoryScanner {
  /// 创建目录扫描器实例；可选注入自定义 [profile] 与精细集号解析回调 [subtitleEpisodeParser]。
  const DirectoryScanner({
    this.profile,
    this.subtitleEpisodeParser,
    this.isSupplementaryDirectory = SourcePathRules.isSupplementarySegment,
    this.extractExplicitTmdbId = SourcePathRules.extractExplicitTmdbId,
  });

  /// 可选显式扫描并发与起搏档案（为空时按网关协议自动匹配）。
  final DirectoryScanProfile? profile;

  /// 可选精细文件名集号解析回调（为空时使用内置轻量提取兜底）。
  final SubtitleEpisodeProbeParser? subtitleEpisodeParser;

  /// 附属目录分类决定快照能否跳过目录树的完整列举。
  final bool Function(String name) isSupplementaryDirectory;

  /// 已含明确 TMDB 编号的路径不需要再下载元数据文件。
  final int? Function(String name) extractExplicitTmdbId;

  static const Set<String> _ignoredDirNames = <String>{
    '@eadir',
    '\$recycle.bin',
    'system volume information',
    'fonts',
    'font',
    '.git',
    '.@__thumb',
    '#recycle',
    '@recycle',
    '#snapshot',
    '@transcode',
    '__macosx',
    'lost+found',
    'thumbs',
    'auxdata',
    'backup',
    'clipinf',
    'jar',
    'meta',
    'playlist',
    'certificate',
  };

  static const Duration _yieldSlice = Duration(milliseconds: 8);

  static const List<Duration> _transientRetryDelays = <Duration>[
    Duration(milliseconds: 500),
    Duration(milliseconds: 1500),
  ];

  static final RegExp _explicitBangumiMarker = RegExp(
    r'[\[{]\s*(?:bgm|bangumi)(?:id)?\s*[-=:_]\s*\d+\s*[\]}]',
    caseSensitive: false,
  );

  static const Set<String> _videoExts = KonataMediaExtensions.video;
  static const Set<String> _subtitleExts = KonataMediaExtensions.subtitle;
  static const Set<String> _audioExts = KonataMediaExtensions.scannableAudio;
  static const Set<String> _scanImageExts = KonataMediaExtensions.scanImage;

  static final RegExp _cdDirRegex = RegExp(
    r'(?:^|[\s._\-\[\]()])(?:cd|cds|ost|soundtrack|music|radio|drama|disc\s*\d+)(?=$|[\s._\-\[\]()0-9])',
    caseSensitive: false,
  );

  static final RegExp _scanDirRegex = RegExp(
    r'(?:^|[\s._\-\[\]()])(?:scans?|booklets?|bk|artwork|gallery|illustrations?)(?=$|[\s._\-\[\]()0-9])',
    caseSensitive: false,
  );

  static final RegExp _trimSlashesPattern = RegExp(r'^/+|/+$');

  static const int _checkpointFlushInterval = 128;
  static const Duration _checkpointMinimumInterval = Duration(seconds: 5);

  /// 异步递归扫描媒体源根目录或用户勾选的 [scanRoots]，返回包含外挂字幕归属的文件清单。
  /// 单部作品散放在来源根目录时，[directFilesOnly] 只读取直属文件和同层字幕子目录，隔离整树缓存。
  Future<DirectoryScanResult> scan(
    MediaSourceGateway gateway, {
    List<String> scanRoots = const <String>[],
    bool Function(String relativePath)? shouldIgnore,
    bool detectLocalCovers = false,
    bool directFilesOnly = false,
    DirectoryScanProgressCallback? onProgress,
    DirectoryFolderVisitedCallback? onFolderVisited,
    void Function(String directory, List<RemoteEntry> entries)? onListing,
    bool Function()? isCancelled,
    DirectoryScanProfile? profileOverride,
    String sourceId = '',
    DirectoryScanSnapshot? previousSnapshot,
    bool enableSnapshotReuse = true,
    bool enableCheckpointResume = true,
    DirectoryScanCheckpointCallback? onCheckpoint,
    DateTime? clockNow,
    SubtitleEpisodeProbeParser? subtitleEpisodeParserOverride,
  }) async {
    final effectiveNow = (clockNow ?? DateTime.now()).toUtc();
    final effectiveProfile = profileOverride ?? profile ?? DirectoryScanProfile.forGateway(gateway);
    final controller = AdaptiveScanController(effectiveProfile);
    // 云盘逐层深入遍历，减少短期目录缓存过期和广度遍历导致的驱逐。
    final depthFirst = gateway is CloudDriveGateway;
    final normalizedRoots = normalizeScanRoots(scanRoots);
    final trackSnapshot = sourceId.isNotEmpty && !directFilesOnly;
    final queue = ListQueue<String>();
    final visitedDirs = <String>{};
    final inFlightDirs = <String>{};
    // 扫图和专辑常在同一目录成批出现。只保留最近目录的判断，快照重放和汇总也走相同规则。
    String? classifiedFolder;
    var acceptsAudio = false;
    var acceptsImages = false;
    AssetKind? classifyAssetKind(String folder, String ext) {
      if (_videoExts.contains(ext)) return AssetKind.video;
      if (ext == '.cue') return AssetKind.cdAlbum;
      final audio = _audioExts.contains(ext);
      final image = _scanImageExts.contains(ext);
      if (!audio && !image) return null;
      if (folder != classifiedFolder) {
        final segments = folder.split('/');
        final package = SourcePathRules.isAudioOrScanPath(folder);
        acceptsAudio = package || segments.any(_cdDirRegex.hasMatch);
        acceptsImages = package || segments.any(_scanDirRegex.hasMatch);
        classifiedFolder = folder;
      }
      if (audio && acceptsAudio) return AssetKind.cdAlbum;
      if (image && acceptsImages) return AssetKind.scanGallery;
      return null;
    }

    final rawFiles = <(RemoteEntry, AssetKind)>[];
    final subtitlesByFolder = <String, List<RemoteEntry>>{};
    final nfoByFolder = <String, String>{};
    final localCoverByFolder = <String, String>{};
    final localCoverRankByFolder = <String, int>{};
    final folderVideoCounts = <String, int>{};
    final snapshotNodes = <String, DirectoryScanSnapshotNode>{};
    final validatorsByDir = <String, String>{};
    final staticSuppDirFlags = <String, bool>{};
    var scannedDirectories = 0;
    var reusedDirectories = 0;
    var liveCompletedSinceCheckpoint = 0;
    var resumedFromCheckpoint = false;
    var cancelled = false;
    var inFlight = 0;
    Object? fatalError;
    StackTrace? fatalStackTrace;
    Future<void>? checkpointWrite;
    final checkpointClock = Stopwatch()..start();
    var startedAt = effectiveNow;
    var lastFullScanAt = effectiveNow;
    final done = Completer<void>();

    void ingestSnapshotNode(DirectoryScanSnapshotNode node, {required bool countAsReused}) {
      final dirPath = node.relativePath;
      if (shouldIgnore?.call(dirPath) ?? false) return;
      snapshotNodes[dirPath] = node;
      if (node.cacheValidator != null && node.cacheValidator!.isNotEmpty) {
        validatorsByDir[dirPath] = node.cacheValidator!;
      }
      scannedDirectories++;
      if (countAsReused) {
        reusedDirectories++;
      }
      var dirVideoCount = 0;
      for (final entry in node.fileEntries) {
        if (shouldIgnore?.call(entry.relativePath) ?? false) continue;
        final lowerName = entry.name.toLowerCase();
        final ext = p.posix.extension(lowerName);
        if (_subtitleExts.contains(ext)) {
          subtitlesByFolder.putIfAbsent(dirPath, () => <RemoteEntry>[]).add(entry);
          continue;
        }
        final kind = classifyAssetKind(dirPath, ext);
        if (kind != null) {
          rawFiles.add((entry, kind));
          if (kind == AssetKind.video) {
            dirVideoCount++;
          }
        }
      }
      if (node.nfoText != null && node.nfoText!.trim().isNotEmpty) {
        nfoByFolder[dirPath] = node.nfoText!;
      }
      if (detectLocalCovers && node.localCoverPath != null && node.localCoverPath!.isNotEmpty) {
        localCoverByFolder[dirPath] = node.localCoverPath!;
      }
      folderVideoCounts[dirPath] = dirVideoCount;
      onFolderVisited?.call(dirPath, dirVideoCount, true);
      onProgress?.call(dirPath, scannedDirectories, rawFiles.length);
    }

    bool inferIsStaticSupplementaryPath(String dirPath) {
      if (dirPath.isEmpty) return false;
      var inStatic = false;
      for (final seg in dirPath.split('/')) {
        if (seg.isEmpty) continue;
        inStatic = DirectoryScanSnapshot.isStaticSupplementaryChildDir(
          seg,
          parentIsStaticSupplementary: inStatic,
          isSupplementary: isSupplementaryDirectory,
        );
      }
      return inStatic;
    }

    DirectoryScanSnapshot buildSnapshot({required bool isComplete}) {
      final pending = <String>[];
      final pendingSeen = <String>{};
      if (!isComplete) {
        for (final dir in inFlightDirs) {
          if (!snapshotNodes.containsKey(dir) && pendingSeen.add(dir)) {
            pending.add(dir);
          }
        }
        for (final dir in queue) {
          if (!snapshotNodes.containsKey(dir) && pendingSeen.add(dir)) {
            pending.add(dir);
          }
        }
      }
      final pendingValidators = <String, String>{
        for (final dir in pending)
          if (validatorsByDir[dir] case final v? when v.isNotEmpty) dir: v,
      };
      return DirectoryScanSnapshot(
        sourceId: sourceId,
        scanRoots: normalizedRoots,
        detectLocalCovers: detectLocalCovers,
        startedAt: startedAt,
        lastFullScanAt: lastFullScanAt,
        isComplete: isComplete,
        nodes: Map<String, DirectoryScanSnapshotNode>.unmodifiable(snapshotNodes),
        pendingQueue: List<String>.unmodifiable(pending),
        pendingValidators: Map<String, String>.unmodifiable(pendingValidators),
      );
    }

    Future<void> saveSnapshot(DirectoryScanSnapshot snapshot) async {
      try {
        await onCheckpoint?.call(snapshot);
      } catch (error, stackTrace) {
        developer.log('保存目录扫描快照失败', name: 'konata.directory_scanner', error: error, stackTrace: stackTrace);
      }
    }

    void scheduleCheckpointFlush() {
      if (onCheckpoint == null ||
          !trackSnapshot ||
          checkpointWrite != null ||
          liveCompletedSinceCheckpoint < _checkpointFlushInterval ||
          checkpointClock.elapsed < _checkpointMinimumInterval) {
        return;
      }
      final checkpoint = buildSnapshot(isComplete: false);
      if (checkpoint.pendingQueue.isEmpty) return;
      liveCompletedSinceCheckpoint = 0;
      checkpointClock.reset();
      checkpointWrite = saveSnapshot(checkpoint).whenComplete(() {
        checkpointWrite = null;
      });
    }

    final reusableCompleteSnapshot =
        trackSnapshot &&
            enableSnapshotReuse &&
            previousSnapshot != null &&
            previousSnapshot.sourceId == sourceId &&
            previousSnapshot.isComplete &&
            previousSnapshot.isFresh(now: effectiveNow)
        ? previousSnapshot
        : null;
    if (reusableCompleteSnapshot != null) {
      lastFullScanAt = reusableCompleteSnapshot.lastFullScanAt;
    }

    if (trackSnapshot &&
        enableCheckpointResume &&
        previousSnapshot != null &&
        previousSnapshot.sourceId == sourceId &&
        previousSnapshot.canResumeCheckpoint(
          normalizedRoots: normalizedRoots,
          requireLocalCovers: detectLocalCovers,
          now: effectiveNow,
        )) {
      resumedFromCheckpoint = true;
      startedAt = previousSnapshot.startedAt;
      lastFullScanAt = previousSnapshot.lastFullScanAt;
      validatorsByDir.addAll(previousSnapshot.pendingValidators);
      for (final node in previousSnapshot.nodes.values) {
        if (visitedDirs.add(node.relativePath)) {
          ingestSnapshotNode(node, countAsReused: true);
        }
      }
      for (final pendingDir in previousSnapshot.pendingQueue) {
        final normPending = _normalizeDirectory(pendingDir);
        if (!visitedDirs.contains(normPending)) {
          staticSuppDirFlags[normPending] = inferIsStaticSupplementaryPath(normPending);
          queue.addLast(normPending);
        }
      }
    } else {
      for (final root in normalizedRoots) {
        staticSuppDirFlags[root] = false;
        queue.addLast(root);
      }
    }

    void maybeFinish() {
      if (done.isCompleted) return;
      if (inFlight == 0 && (cancelled || fatalError != null || queue.isEmpty)) {
        done.complete();
      }
    }

    Future<void> visitDirectory(String normalizedCurrent) async {
      try {
        if (isCancelled?.call() ?? false) {
          cancelled = true;
          return;
        }
        scannedDirectories++;
        folderVideoCounts.putIfAbsent(normalizedCurrent, () => 0);
        onFolderVisited?.call(normalizedCurrent, 0, false);
        onProgress?.call(normalizedCurrent, scannedDirectories, rawFiles.length);

        final entries = await _listWithAdaptiveRetry(
          gateway,
          normalizedCurrent,
          controller: controller,
          isCancelled: isCancelled,
        );
        if (isCancelled?.call() ?? false) {
          cancelled = true;
          return;
        }

        onListing?.call(normalizedCurrent, entries);
        var dirVideoCount = 0;
        RemoteEntry? preferredNfo;
        var preferredNfoRank = 0;
        final skipNfoDownload = _pathHasExplicitExternalId(normalizedCurrent);
        final parentIsStaticSupp = staticSuppDirFlags[normalizedCurrent] ?? false;
        final children = <RemoteEntry>[];
        final childDirs = <String>[];
        final nodeFileEntries = <RemoteEntry>[];
        var hasNonSupplementarySubdir = false;

        final subtitlesOnly = directFilesOnly && !normalizedRoots.contains(normalizedCurrent);
        for (final entry in entries) {
          if (shouldIgnore?.call(entry.relativePath) ?? false) continue;
          if (entry.isDirectory) {
            if (directFilesOnly &&
                (subtitlesOnly ||
                    !SourcePathRules.isSubtitleSubdirName(entry.name) ||
                    SourcePathRules.parentDirOf(entry.relativePath) != normalizedCurrent)) {
              continue;
            }
            if (_shouldSkipDirectory(entry.name)) continue;
            if (trackSnapshot) {
              children.add(entry);
            } else {
              final child = _normalizeDirectory(entry.relativePath);
              if (child.isNotEmpty && !visitedDirs.contains(child)) {
                if (depthFirst) {
                  queue.addFirst(child);
                } else {
                  queue.addLast(child);
                }
              }
            }
            continue;
          }

          final lowerName = entry.name.toLowerCase();
          final ext = p.posix.extension(lowerName);
          if (directFilesOnly &&
              (SourcePathRules.parentDirOf(entry.relativePath) != normalizedCurrent ||
                  (subtitlesOnly && !_subtitleExts.contains(ext)))) {
            continue;
          }
          if (ext == '.nfo') {
            if (!skipNfoDownload && !nfoByFolder.containsKey(normalizedCurrent)) {
              final rank = _nfoPriority(lowerName);
              if (rank > preferredNfoRank) {
                preferredNfoRank = rank;
                preferredNfo = entry;
              }
            }
            continue;
          }

          if (_subtitleExts.contains(ext)) {
            subtitlesByFolder.putIfAbsent(normalizedCurrent, () => <RemoteEntry>[]).add(entry);
            if (trackSnapshot) nodeFileEntries.add(entry);
            continue;
          }

          if (detectLocalCovers) {
            final coverRank = _localCoverPriority(lowerName, ext);
            if (coverRank > 0) {
              final prevRank = localCoverRankByFolder[normalizedCurrent] ?? 0;
              if (coverRank > prevRank) {
                localCoverRankByFolder[normalizedCurrent] = coverRank;
                localCoverByFolder[normalizedCurrent] = entry.relativePath.trim().replaceAll('\\', '/');
              }
            }
          }

          final kind = classifyAssetKind(normalizedCurrent, ext);
          if (kind != null) {
            rawFiles.add((entry, kind));
            if (trackSnapshot) nodeFileEntries.add(entry);
            if (kind == AssetKind.video) {
              dirVideoCount++;
            }
          }
        }

        if (preferredNfo != null && !nfoByFolder.containsKey(normalizedCurrent) && !(isCancelled?.call() ?? false)) {
          final nfoText = await _readNfoWithAdaptiveRetry(
            gateway,
            preferredNfo.relativePath,
            controller: controller,
            isCancelled: isCancelled,
          );
          if (nfoText != null && nfoText.trim().isNotEmpty) {
            nfoByFolder[normalizedCurrent] = nfoText;
          }
        }

        if (isCancelled?.call() ?? false) {
          cancelled = true;
          return;
        }
        if (trackSnapshot) {
          for (final entry in children) {
            final normChild = _normalizeDirectory(entry.relativePath);
            if (normChild.isEmpty) continue;
            childDirs.add(normChild);
            final childIsStaticSupp = DirectoryScanSnapshot.isStaticSupplementaryChildDir(
              entry.name,
              parentIsStaticSupplementary: parentIsStaticSupp,
              isSupplementary: isSupplementaryDirectory,
            );
            staticSuppDirFlags[normChild] = childIsStaticSupp;
            if (!childIsStaticSupp) {
              hasNonSupplementarySubdir = true;
            }
            final childValidator = _snapshotValidator(entry, isArchive: childIsStaticSupp);
            if (childValidator != null && childValidator.isNotEmpty) {
              validatorsByDir[normChild] = childValidator;
            }
            if (reusableCompleteSnapshot != null &&
                reusableCompleteSnapshot.canReuseSubtree(
                  normChild,
                  expectedValidator: childValidator,
                  allowArchiveReuse: childIsStaticSupp,
                  requireLocalCovers: detectLocalCovers,
                )) {
              final cachedNodes = reusableCompleteSnapshot.collectSubtreeNodes(normChild);
              for (final cachedNode in cachedNodes) {
                if (visitedDirs.add(cachedNode.relativePath)) {
                  ingestSnapshotNode(cachedNode, countAsReused: true);
                }
              }
            } else if (!visitedDirs.contains(normChild)) {
              if (depthFirst) {
                queue.addFirst(normChild);
              } else {
                queue.addLast(normChild);
              }
            }
          }
          snapshotNodes[normalizedCurrent] = DirectoryScanSnapshotNode(
            relativePath: normalizedCurrent,
            cacheValidator: validatorsByDir[normalizedCurrent],
            childDirs: List<String>.unmodifiable(childDirs),
            hasNonSupplementarySubdir: hasNonSupplementarySubdir,
            fileEntries: List<RemoteEntry>.unmodifiable(nodeFileEntries),
            nfoText: nfoByFolder[normalizedCurrent],
            localCoverPath: localCoverByFolder[normalizedCurrent],
          );
          inFlightDirs.remove(normalizedCurrent);
          liveCompletedSinceCheckpoint++;
          scheduleCheckpointFlush();
        }

        folderVideoCounts[normalizedCurrent] = dirVideoCount;
        onFolderVisited?.call(normalizedCurrent, dirVideoCount, true);
        onProgress?.call(normalizedCurrent, scannedDirectories, rawFiles.length);
      } catch (error, stackTrace) {
        if (isCancelled?.call() ?? false) {
          cancelled = true;
        } else {
          fatalError ??= error;
          fatalStackTrace ??= stackTrace;
        }
      }
    }

    void pump() {
      if (done.isCompleted) return;
      if (isCancelled?.call() ?? false) {
        cancelled = true;
      }
      while (!cancelled && fatalError == null && queue.isNotEmpty && inFlight < controller.currentConcurrency) {
        final rawDir = queue.removeFirst();
        final normalizedCurrent = _normalizeDirectory(rawDir);
        if (shouldIgnore?.call(normalizedCurrent) ?? false) continue;
        if (!visitedDirs.add(normalizedCurrent)) {
          continue;
        }
        if (trackSnapshot) inFlightDirs.add(normalizedCurrent);
        inFlight++;
        unawaited(
          visitDirectory(normalizedCurrent).whenComplete(() {
            inFlight--;
            pump();
          }),
        );
      }
      maybeFinish();
    }

    pump();
    await done.future;
    await checkpointWrite;

    Future<DirectoryScanSnapshot?> savePartial() async {
      if (!trackSnapshot || snapshotNodes.isEmpty) return null;
      final partial = buildSnapshot(isComplete: false);
      if (partial.pendingQueue.isEmpty) return null;
      await saveSnapshot(partial);
      return partial;
    }

    if (fatalError != null) {
      await savePartial();
      Error.throwWithStackTrace(fatalError!, fatalStackTrace!);
    }

    if (cancelled || (isCancelled?.call() ?? false)) {
      return DirectoryScanResult(
        files: const <ScannedFileEntry>[],
        nfoByFolder: nfoByFolder,
        scannedDirectories: scannedDirectories,
        folderVideoCounts: Map<String, int>.unmodifiable(folderVideoCounts),
        cancelled: true,
        reusedDirectories: reusedDirectories,
        rateLimitHits: controller.rateLimitHits,
        resumedFromCheckpoint: resumedFromCheckpoint,
        snapshot: await savePartial(),
      );
    }

    final finalSnapshot = trackSnapshot ? buildSnapshot(isComplete: true) : null;
    if (finalSnapshot != null) await saveSnapshot(finalSnapshot);

    // 并发枚举完成顺序可能因网络耗时不同交错，按规范相对路径稳定排序，保证下游归组确定性。
    rawFiles.sort((a, b) => a.$1.relativePath.compareTo(b.$1.relativePath));

    final effectiveEpisodeParser = subtitleEpisodeParserOverride ?? subtitleEpisodeParser;
    final subtitlesByLogicalDir = <String, List<PreparedSubtitle>>{};
    for (final entry in subtitlesByFolder.entries) {
      final logicalDir = SourcePathRules.logicalParentDirOfSubtitleDir(entry.key);
      subtitlesByLogicalDir
          .putIfAbsent(logicalDir, () => <PreparedSubtitle>[])
          .addAll(
            SubtitleMatcher.prepare(entry.value.map((s) => s.relativePath), episodeParser: effectiveEpisodeParser),
          );
    }

    // 汇总阶段为纯计算：按时间片主动让出事件循环，大目录扫描收尾时不阻塞主线程。
    final subtitleIndexes = <String, SubtitleBatchMatcher>{};
    final slice = Stopwatch()..start();
    final outputs = <ScannedFileEntry>[];
    for (final (entry, kind) in rawFiles) {
      if (slice.elapsed >= _yieldSlice) {
        await Future<void>.delayed(Duration.zero);
        slice.reset();
      }
      // 复用枚举时的类型，只有可能带字幕的视频需要解析父路径。
      MatchedSubtitleSet? subtitleMatch;
      if (kind == AssetKind.video && subtitlesByLogicalDir.isNotEmpty) {
        final folder = _parentPosixDir(entry.relativePath);
        final subtitles = subtitlesByLogicalDir[folder];
        if (subtitles != null && subtitles.isNotEmpty) {
          // 小目录直接比对，避免为少量字幕分配和排序索引。
          if (subtitles.length < 32) {
            subtitleMatch = SubtitleMatcher.matchPrepared(
              videoRelativePath: entry.relativePath,
              subtitles: subtitles,
              episodeParser: effectiveEpisodeParser,
            );
          } else {
            final index = subtitleIndexes[folder] ??= SubtitleBatchMatcher(
              folder,
              subtitles,
              episodeParser: effectiveEpisodeParser,
            );
            subtitleMatch = index.match(entry.relativePath);
          }
        }
      }

      outputs.add(
        ScannedFileEntry(
          relativePath: entry.relativePath,
          fileName: entry.name,
          fileSize: entry.size,
          assetKind: kind,
          remoteFileId: entry.remoteFileId,
          externalSubtitles: subtitleMatch?.subtitlePaths ?? const <String>[],
          subtitleGroupHint: subtitleMatch?.subtitleGroupHint,
        ),
      );
    }

    final copies = VideoCopies.find(
      outputs.where((f) => f.assetKind == AssetKind.video),
      path: (f) => f.relativePath,
      size: (f) => f.fileSize,
    );
    if (copies.isNotEmpty) {
      outputs.removeWhere(copies.contains);
      for (final copy in copies) {
        final parent = _parentPosixDir(copy.relativePath);
        folderVideoCounts.update(parent, (n) => n > 0 ? n - 1 : 0, ifAbsent: () => 0);
      }
    }
    return DirectoryScanResult(
      files: outputs,
      ignoredCopies: copies,
      listedSubtitles: {
        for (final folder in subtitlesByFolder.values)
          for (final entry in folder) entry.relativePath,
      },
      nfoByFolder: nfoByFolder,
      localCoverByFolder: Map<String, String>.unmodifiable(localCoverByFolder),
      scannedDirectories: scannedDirectories,
      folderVideoCounts: Map<String, int>.unmodifiable(folderVideoCounts),
      reusedDirectories: reusedDirectories,
      rateLimitHits: controller.rateLimitHits,
      resumedFromCheckpoint: resumedFromCheckpoint,
      snapshot: finalSnapshot,
    );
  }

  bool _pathHasExplicitExternalId(String normalizedFolderPath) {
    if (normalizedFolderPath.isEmpty) return false;
    for (final segment in normalizedFolderPath.split('/')) {
      if (segment.isEmpty) continue;
      if (extractExplicitTmdbId(segment) != null || _explicitBangumiMarker.hasMatch(segment)) {
        return true;
      }
    }
    return false;
  }

  static int _nfoPriority(String lowerFileName) {
    if (lowerFileName == 'tvshow.nfo' || lowerFileName == 'movie.nfo') {
      return 3;
    }
    if (lowerFileName == 'season.nfo') return 1;
    return 2;
  }

  /// 规范化勾选目录，并剔除被祖先目录覆盖的重复子目录。
  static List<String> normalizeScanRoots(List<String> scanRoots) {
    final cleaned = <String>{
      for (final raw in scanRoots) raw.replaceAll('\\', '/').replaceAll(_trimSlashesPattern, ''),
    }.toList()..sort();

    if (cleaned.isEmpty || cleaned.contains('')) {
      return <String>[''];
    }

    final deduped = <String>[];
    for (final candidate in cleaned) {
      final covered = deduped.any((parent) => candidate == parent || candidate.startsWith('$parent/'));
      if (!covered) {
        deduped.add(candidate);
      }
    }
    return deduped;
  }

  static String _normalizeDirectory(String path) =>
      path.trim().replaceAll('\\', '/').replaceAll(_trimSlashesPattern, '');

  static String? _snapshotValidator(RemoteEntry entry, {required bool isArchive}) {
    final etag = entry.etag?.trim();
    final modified = entry.modifiedAt?.microsecondsSinceEpoch;
    if (etag != null && etag.isNotEmpty && !etag.startsWith('W/')) {
      return 'etag:$etag;mtime:$modified';
    }
    return isArchive && modified != null ? 'mtime:$modified' : null;
  }

  bool _shouldSkipDirectory(String name) {
    final lower = name.trim().toLowerCase();
    if (lower.isEmpty || lower.startsWith('.')) return true;
    return _ignoredDirNames.contains(lower);
  }

  static int _localCoverPriority(String lowerFileName, String ext) {
    if (ext != '.jpg' && ext != '.jpeg' && ext != '.png' && ext != '.webp') {
      return 0;
    }
    final stem = p.posix.basenameWithoutExtension(lowerFileName);
    return switch (stem) {
      'poster' => 3,
      'cover' => 2,
      'folder' => 1,
      _ => 0,
    };
  }

  String _parentPosixDir(String relativePath) {
    final parent = p.posix.dirname(relativePath);
    return parent == '.' ? '' : parent;
  }
}
