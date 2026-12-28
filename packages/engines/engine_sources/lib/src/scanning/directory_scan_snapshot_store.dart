import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'directory_scan_snapshot.dart';

/// 将目录扫描快照保存在当前应用缓存目录，按媒体源、账号和扫描范围隔离。
class DirectoryScanSnapshotStore {
  /// 使用当前应用的平台存储根目录端口。
  const DirectoryScanSnapshotStore({required this._storageRoot});

  final StorageRootPort _storageRoot;
  static final GZipCodec _snapshotCompression = GZipCodec(level: 1);

  /// 源地址或账号变化时作废旧快照，且不在快照中保存连接信息。
  static String keyFor(MediaSourceView source, List<String> normalizedRoots, {List<String> ignoredPaths = const []}) {
    final identity = jsonEncode(<Object?>[
      source.id.value,
      source.location,
      source.username,
      normalizedRoots,
      if (ignoredPaths.isNotEmpty) ignoredPaths,
    ]);
    return sha256.convert(utf8.encode(identity)).toString();
  }

  Future<File> _snapshotFile(String key) async {
    final cacheRoot = await _storageRoot.resolveCacheRootPath();
    final directory = Directory(p.join(cacheRoot, StoragePathNames.scanSnapshotsSubdir));
    if (!directory.existsSync()) {
      await directory.create(recursive: true);
    }
    return File(p.join(directory.path, '$key.json.gz'));
  }

  /// 断点与待复核清单只写工作文件。损坏时依次尝试本代、上代健康快照。
  Future<DirectoryScanSnapshot?> load(String key) async {
    try {
      return await _loadAvailable(key);
    } on FileSystemException catch (error) {
      developer.log('无法访问快照目录，重新列举媒体源', name: 'konata.directory_scan_snapshot_store', error: error);
      return null;
    }
  }

  Future<DirectoryScanSnapshot?> _loadAvailable(String key) async {
    final file = await _snapshotFile(key);
    final pending = File('${file.path}.pending');
    if (pending.existsSync() && (!file.existsSync() || !pending.lastModifiedSync().isBefore(file.lastModifiedSync()))) {
      final value = await _read(pending, key);
      if (value != null) return value;
    }
    return await _read(file, key) ?? await _read(File('${file.path}.previous'), key);
  }

  /// 熔断时撤销本次工作断点，下一轮从健康基线重新核对。
  Future<void> discardPending(String key) async {
    final pending = File('${(await _snapshotFile(key)).path}.pending');
    if (pending.existsSync()) await pending.delete();
  }

  static DirectoryScanSnapshot? _decode(File file, String key) {
    final decoded = jsonDecode(utf8.decode(gzip.decode(file.readAsBytesSync())));
    final snapshot = decoded is Map<String, Object?> ? DirectoryScanSnapshot.fromJson(decoded) : null;
    return snapshot?.sourceId == key ? snapshot : null;
  }

  static Future<DirectoryScanSnapshot?> _read(File file, String key) async {
    try {
      if (!file.existsSync()) return null;
      return await Isolate.run(() => _decode(file, key));
    } catch (error, stackTrace) {
      developer.log(
        '无法读取目录扫描快照，将重新列举目录',
        name: 'konata.directory_scan_snapshot_store',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  /// 在后台编码后使用同卷临时文件发布，写入失败时保留旧快照。
  Future<void> save(DirectoryScanSnapshot snapshot, {bool healthy = true}) async {
    final key = snapshot.sourceId;
    final primary = await _snapshotFile(key);
    final publish = healthy && snapshot.isComplete;
    final file = publish ? primary : File('${primary.path}.pending');
    final part = File('${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.part');
    try {
      await Isolate.run(() {
        final jsonBytes = utf8.encode(jsonEncode(snapshot.toJson()));
        part.writeAsBytesSync(_snapshotCompression.encode(jsonBytes), flush: true);
      });
      if (publish && file.existsSync()) {
        // 旧版断点及已损坏文件不能挤掉可用的上一代。
        final old = await Isolate.run(() {
          try {
            return _decode(file, key)?.isComplete == true;
          } catch (_) {
            return false;
          }
        });
        if (old) {
          final copy = await file.copy('${part.path}.previous');
          await AtomicFileWriter.replaceFile(copy, File('${file.path}.previous'));
        }
      }
      await AtomicFileWriter.replaceFile(part, file);
      if (publish) await discardPending(snapshot.sourceId);
    } finally {
      try {
        if (part.existsSync()) await part.delete();
        final copy = File('${part.path}.previous');
        if (copy.existsSync()) await copy.delete();
      } on FileSystemException catch (error) {
        developer.log('清理目录扫描快照暂存文件失败', name: 'konata.directory_scan_snapshot_store', error: error);
      }
    }
  }
}
