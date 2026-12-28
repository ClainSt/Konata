import 'package:konata_contracts/konata_contracts.dart';

import '../sources/source_access_error.dart';
import '../sources/webdav_source_gateway.dart';
import 'scan_throttle_policy.dart';
import 'source_folder_rules.dart';
import 'video_copies.dart';

/// 核对目录时发现的差异。仅供用户排查，不能直接作为移除或改绑依据。
enum SourceVideoIssue {
  notListed,
  newFilesInFolder,
  sizeChanged,
  directoryUnavailable,
  unlistedReadable,
  pathUnavailable,
  readUnconfirmed,
}

/// 只读核对报告。目录未返回大小时仍可验证路径。
final class SourceVideoReport {
  const SourceVideoReport({required this.total, required this.issues, required this.pathOnly, this.verifiedCopies = 0});

  final int total;
  final Map<String, SourceVideoIssue> issues;
  final int pathOnly;
  final int verifiedCopies;
}

/// 本轮列举与已入库的路径严重不符，不能作为清理或更新基线的依据。
final class SourceListingLoss implements Exception {
  const SourceListingLoss(this.expected, this.missing, this.unit);

  final int expected;
  final int missing;
  final String unit;

  /// 小规模缺项仍按文件复核，避免对大批缺项发起逐目录请求。
  static void check(int expected, int missing, String unit) {
    if (isLarge(expected, missing)) throw SourceListingLoss(expected, missing, unit);
  }

  static bool isLarge(int expected, int missing) =>
      (missing >= 10 && missing * 2 >= expected) || (missing >= 50 && missing * 5 >= expected);

  @override
  String toString() => '媒体源清单异常，原有 $expected 个$unit中有 $missing 个未返回。已暂停本次操作，保留媒体库和观看进度。';
}

/// 从视频路径提取每层直属目录，按路径比对，新增同数量的其他目录不能抵消缺项。
final class SourceHealthBaseline {
  SourceHealthBaseline(Iterable<String> videoPaths, {this.copies = const {}}) {
    for (final raw in videoPaths) {
      final path = raw.replaceAll('\\', '/');
      final slash = path.lastIndexOf('/');
      var dir = slash < 0 ? '' : path.substring(0, slash);
      if ((_files[dir] ??= {}).add(path)) _videoCount++;
      while (dir.isNotEmpty) {
        final sep = dir.lastIndexOf('/');
        final parent = sep < 0 ? '' : dir.substring(0, sep);
        final children = _children[parent] ??= {};
        if (!children.add(dir)) break;
        if (children.length > _maxChildren) {
          _maxChildren = children.length;
          _sampleDirectory = parent;
        }
        dir = parent;
      }
    }
    // 视频平铺在一个文件夹时，父目录可能永远只有这一项。直接检查存放视频的那一层。
    if (_maxChildren < 10) {
      var largest = _maxChildren;
      for (final entry in _files.entries) {
        if (entry.value.length > largest) {
          largest = entry.value.length;
          _sampleDirectory = entry.key;
        }
      }
    }
  }

  final IndexedVideoCopies copies;
  var _maxChildren = 0;
  var _videoCount = 0;
  var _sampleDirectory = '';
  final _children = <String, Set<String>>{};
  final _files = <String, Set<String>>{};

  /// 在扫描器调度下级目录之前核对当前清单。
  void checkListing(String directory, List<RemoteEntry> entries) {
    for (final isDir in [true, false]) {
      final known = (isDir ? _children : _files)[directory];
      if (known == null) continue;
      // 即使当前目录全部缺失也未达到全库阈值时，留到汇总阶段一次性核对。
      final threshold = isDir ? _maxChildren : _videoCount;
      if (!SourceListingLoss.isLarge(threshold, known.length)) continue;
      final live = {
        for (final e in entries)
          if (e.isDirectory == isDir) e.relativePath.replaceAll('\\', '/'),
      };
      // 按扫描范围衡量影响。单部作品换版可使该目录的文件名全部变化，不能阻断整个大库。
      // 同目录换版可能保留全部集数。交由分集复核后再判断是否暂停。
      if (!isDir &&
          entries.where((e) => !e.isDirectory && KonataMediaExtensions.isVideoFile(e.name)).length >= known.length) {
        continue;
      }
      final missing = known.where((path) => !live.contains(path)).length;
      if (SourceListingLoss.isLarge(threshold, missing)) {
        throw SourceListingLoss(known.length, missing, isDir ? '目录' : '视频');
      }
    }
  }

  /// 大型目录在批量追更前只查一次，避免对同一截断清单连续重试。
  Future<void> checkBeforeSync(MediaSourceGateway gateway) async {
    final dir = _sampleDirectory;
    if ((_children[dir]?.length ?? 0) < 10 && (_files[dir]?.length ?? 0) < 10) return;
    checkListing(dir, await gateway.listDirectory(dir));
  }

  /// 清单连续缺报时验证原路径，读取成功和无法判断都不能作为移除依据。
  static Future<SourceVideoIssue> probeUnlistedFile(ByteRangeReadableGateway reader, String path) async {
    if (path.isEmpty || path.startsWith('/') || path.split('/').contains('..')) {
      return SourceVideoIssue.readUnconfirmed;
    }
    try {
      final bytes = await reader.openByteRange(path, start: 0, endInclusive: 0);
      await for (final part in bytes.timeout(const Duration(seconds: 10))) {
        if (part.isNotEmpty) return SourceVideoIssue.unlistedReadable;
      }
    } catch (error) {
      if (SourceAccessErrorClassifier.isRateLimitError(error)) rethrow;
      // 只认请求本身的状态码，不能由路径或网关的通用错误文字推断文件缺失。
      if (error is WebDavRangeStatusException &&
          !error.redirected &&
          (error.statusCode == 404 || error.statusCode == 410)) {
        return SourceVideoIssue.pathUnavailable;
      }
    }
    return SourceVideoIssue.readUnconfirmed;
  }

  /// 全量核对优先检测代表性目录。复查只访问差异所在目录，仍用完整索引辨别同目录的其他集与副本。
  static Future<SourceVideoReport?> verifyVideos(
    MediaSourceGateway gateway,
    MediaSourceKind kind,
    Map<String, int> indexed, {
    IndexedVideoCopies copies = const {},
    Set<String>? onlyPaths,
    required bool Function() isCancelled,
    required void Function(int checked, int total) onProgress,
  }) async {
    if (indexed.keys.any((path) => path.contains('\\'))) {
      indexed = {for (final e in indexed.entries) e.key.replaceAll('\\', '/'): e.value};
    }
    final baseline = SourceHealthBaseline(indexed.keys);
    final selected = onlyPaths?.map((path) => path.replaceAll('\\', '/')).toSet();
    if (selected != null && !selected.every(indexed.containsKey)) {
      throw StateError('视频索引已变更，请重新核对全部视频');
    }
    final dirs = selected == null
        ? {if (indexed.isNotEmpty) baseline._sampleDirectory, ...baseline._files.keys}
        : selected.map(SourcePathRules.parentDirOf).toSet();
    final issues = <String, SourceVideoIssue>{};
    final pacing = DirectoryScanProfile.forSourceKind(kind).warmPacing;
    var checked = 0;
    var pathOnly = 0;
    var verifiedCopies = 0;
    var missing = 0;
    onProgress(0, dirs.length);

    Future<Map<String, int>?> read(String dir) async {
      if (pacing > Duration.zero) await Future<void>.delayed(pacing);
      if (isCancelled()) return null;
      try {
        final rows = await gateway.listDirectory(dir).timeout(const Duration(seconds: 30));
        baseline.checkListing(dir, rows);
        return {
          for (final row in rows)
            if (!row.isDirectory && KonataMediaExtensions.isVideoFile(row.name))
              row.relativePath.replaceAll('\\', '/'): row.size,
        };
      } on SourceListingLoss {
        rethrow;
      } catch (error) {
        if (SourceAccessErrorClassifier.classify(error, kind).kind == SourceAccessProblemKind.path) return null;
        rethrow;
      }
    }

    bool changed(String path, int? size) => size != null && size > 0 && indexed[path]! > 0 && indexed[path] != size;

    for (final dir in dirs) {
      if (isCancelled()) return null;
      final known = baseline._files[dir] ?? const <String>{};
      final targets = selected == null ? known : known.where(selected.contains);
      final first = await read(dir);
      if (isCancelled()) return null;
      final retry = first == null || targets.any((path) => !first.containsKey(path) || changed(path, first[path]));
      final second = retry ? await read(dir) : first;
      if (isCancelled()) return null;
      if (second == null && first == null && dir == baseline._sampleDirectory && baseline._children.containsKey(dir)) {
        throw const SourceAccessException(SourceAccessProblemKind.path, '无法读取代表性目录');
      }
      // 已有集的复制文件不是另一集换版的证据。
      var hasNew = false;
      if (retry &&
          second != null &&
          second.length >= known.length &&
          second.keys.any((path) => !known.contains(path))) {
        final copies = VideoCopies.find(second.keys, path: (path) => path, size: (path) => second[path]!);
        hasNew =
            second.length - copies.length >= known.length &&
            second.keys.any((path) => !known.contains(path) && !copies.contains(path));
      }
      // 两次读到同一份已绑定副本，且原件两次均未返回，才计作可替代。
      final covered = <String>{};
      if (retry && first != null && second != null && copies.isNotEmpty) {
        for (final f in second.entries) {
          final item = copies[f.key];
          if (item != null &&
              item.size > 0 &&
              item.size == indexed[item.original] &&
              item.size == f.value &&
              first[f.key] == item.size &&
              !first.containsKey(item.original) &&
              !second.containsKey(item.original)) {
            covered.add(item.original);
          }
        }
      }
      for (final path in targets) {
        final size = second?[path];
        if (covered.contains(path)) {
          verifiedCopies++;
        } else if (size == null) {
          if (first == null || second == null || first.containsKey(path)) {
            issues[path] = SourceVideoIssue.directoryUnavailable;
          } else if (hasNew) {
            issues[path] = SourceVideoIssue.newFilesInFolder;
          } else {
            issues[path] = SourceVideoIssue.notListed;
          }
          if (issues[path] != SourceVideoIssue.newFilesInFolder) missing++;
        } else if (changed(path, size)) {
          issues[path] = SourceVideoIssue.sizeChanged;
        } else if (size <= 0 || indexed[path]! <= 0) {
          pathOnly++;
        }
      }
      SourceListingLoss.check(indexed.length, missing, '视频');
      onProgress(++checked, dirs.length);
    }
    if (isCancelled()) return null;
    // 先完成目录熔断检查，再串行抽查少量疑似缺项，避免源端异常时形成请求风暴。
    if (kind == MediaSourceKind.webdav && gateway is ByteRangeReadableGateway) {
      final pending = issues.keys.where((p) => issues[p] == SourceVideoIssue.notListed).take(12).toList();
      for (final path in pending) {
        if (isCancelled()) return null;
        issues[path] = await probeUnlistedFile(gateway as ByteRangeReadableGateway, path);
      }
    }
    if (isCancelled()) return null;
    return SourceVideoReport(
      total: selected?.length ?? indexed.length,
      issues: Map.unmodifiable(issues),
      pathOnly: pathOnly,
      verifiedCopies: verifiedCopies,
    );
  }

  /// 只读检查代表性目录和视频的首尾区间，不下载整片。
  Future<String> probe(MediaSourceGateway gateway) async {
    if (_files.isEmpty) return '连接成功，尚无已入库视频可抽检';
    final dir = _sampleDirectory;
    final entries = await gateway.listDirectory(dir);
    checkListing(dir, entries);
    final compareFolders = (_children[dir]?.length ?? 0) >= (_files[dir]?.length ?? 0);
    final known = (compareFolders ? _children : _files)[dir] ?? const <String>{};
    final matched = entries
        .where((e) => e.isDirectory == compareFolders)
        .map((e) => e.relativePath.replaceAll('\\', '/'))
        .where(known.contains)
        .toSet();
    final alternatives = <String, String>{};
    void collectCopies(List<RemoteEntry> rows) {
      for (final entry in rows) {
        if (entry.isDirectory) continue;
        final path = entry.relativePath.replaceAll('\\', '/');
        final item = copies[path];
        if (item != null && item.size > 0 && entry.size == item.size) alternatives[item.original] = path;
      }
    }

    if (!compareFolders && matched.length != known.length && copies.isNotEmpty) {
      collectCopies(entries);
    }
    final covered = alternatives.keys.where((key) => known.contains(key) && !matched.contains(key)).length;
    final summary =
        '已知${compareFolders ? '目录' : '视频'} ${matched.length + covered}/${known.length}${covered > 0 ? '（含 $covered 份同集副本）' : ''}';
    if (matched.length + covered != known.length) throw StateError('$summary，清单不完整，请检查媒体源');
    if (gateway is! ByteRangeReadableGateway) return '$summary，当前协议不支持分段抽检';
    final reader = gateway as ByteRangeReadableGateway;
    final folder = _files.entries.firstWhere(
      (entry) => dir.isEmpty || entry.key == dir || entry.key.startsWith('$dir/'),
    );
    final primary = folder.value.first;
    if (copies.isNotEmpty && (compareFolders || folder.key != dir) && copies.values.any((c) => c.original == primary)) {
      final contents = folder.key == dir ? entries : await gateway.listDirectory(folder.key);
      if (!contents.any((e) => e.relativePath.replaceAll('\\', '/') == primary)) collectCopies(contents);
    }
    final path = matched.contains(primary) ? primary : alternatives[primary] ?? primary;
    final size = await reader.probeFileLength(path);
    if (size == null || size <= 0) throw StateError('$summary，抽检视频长度不可用');
    final bytes = size.clamp(1, 4096);
    for (final start in {0, size - bytes}) {
      final stream = await reader.openByteRange(path, start: start, endInclusive: start + bytes - 1);
      var received = 0;
      await for (final chunk in stream) {
        received += chunk.length;
        if (received >= bytes) break;
      }
      if (received != bytes) throw StateError('$summary，抽检视频分段读取不完整');
    }
    return '$summary，${path == primary ? '视频' : '同集副本'}首尾抽检通过';
  }
}
