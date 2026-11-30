import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:konata_contracts/konata_contracts.dart';

/// 仅消费系统授权树的只读网关。大文件不落地，原生范围读取按有界块传输。
final class AndroidDocumentTreeGateway
    implements MediaSourceGateway, FileValidatorProbeGateway {
  AndroidDocumentTreeGateway._(
    this._session,
    this._channel,
    this._diagnosticLog,
  );

  static const _defaultChannel = MethodChannel('konata/document_tree');
  static const _chunkBytes = 512 * 1024;
  final int _session;
  final MethodChannel _channel;
  final DiagnosticLogPort? _diagnosticLog;
  bool _closed = false;

  static Future<AndroidDocumentTreeGateway> open(
    Uri tree, {
    MethodChannel channel = _defaultChannel,
    DiagnosticLogPort? diagnosticLog,
  }) async {
    final id = await _invoke<int>(channel, 'openRoot', {
      'tree': tree.toString(),
    });
    return AndroidDocumentTreeGateway._(id, channel, diagnosticLog);
  }

  static Future<T> _invoke<T>(
    MethodChannel channel,
    String method,
    Map<String, Object?> args,
  ) async {
    try {
      final value = await channel.invokeMethod<T>(method, args);
      if (value == null && null is! T) {
        throw StateError('目录服务未返回结果');
      }
      return value as T;
    } on PlatformException catch (error) {
      throw SourceAccessException(
        switch (error.code) {
          'permission' => SourceAccessProblemKind.permission,
          'path' => SourceAccessProblemKind.path,
          _ => SourceAccessProblemKind.unknown,
        },
        error.code == 'permission'
            ? '目录授权已失效，请重新选择本地目录'
            : error.code == 'path'
            ? '文件或目录不存在'
            : '本地目录读取失败',
        error,
      );
    }
  }

  Future<T> _call<T>(String method, [Map<String, Object?> args = const {}]) {
    if (_closed) throw StateError('目录会话已关闭');
    return _invoke<T>(_channel, method, {'session': _session, ...args});
  }

  static String _path(String path) {
    final pieces = path.replaceAll('\\', '/').split('/');
    if (pieces.any((p) => p == '..' || p == '.')) {
      throw ArgumentError('非法相对路径');
    }
    return pieces.where((p) => p.isNotEmpty).join('/');
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    final parent = _path(relativePath);
    final rows = await _call<List<Object?>>('list', {'path': parent});
    final entries = <RemoteEntry>[];
    for (final raw in rows) {
      final row = Map<Object?, Object?>.from(raw! as Map);
      final name = row['name']! as String;
      final modified = row['modified'] as int?;
      entries.add(
        RemoteEntry(
          name: name,
          relativePath: parent.isEmpty ? name : '$parent/$name',
          isDirectory: row['directory']! as bool,
          size: row['size'] as int? ?? 0,
          modifiedAt: modified != null && modified > 0
              ? DateTime.fromMillisecondsSinceEpoch(modified, isUtc: true)
              : null,
        ),
      );
    }
    entries.sort(
      (a, b) => a.isDirectory != b.isDirectory
          ? (a.isDirectory ? -1 : 1)
          : a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    return entries;
  }

  @override
  Future<({int? length, String? validator})> probeFileMetadata(
    String relativePath,
  ) async {
    final row = await _call<Map<Object?, Object?>?>('stat', {
      'path': _path(relativePath),
    });
    final modified = row?['modified'] as int?;
    return (
      length: row?['size'] as int?,
      validator: modified != null && modified > 0
          ? 'mtime:${modified * 1000}'
          : null,
    );
  }

  @override
  Future<int?> probeFileLength(String relativePath) async =>
      (await probeFileMetadata(relativePath)).length;

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async {
    if (_closed) throw StateError('目录会话已关闭');
    if (start < 0 || (endInclusive != null && endInclusive < start)) {
      throw ArgumentError('非法字节范围');
    }
    final path = _path(relativePath);
    // 仅在真正订阅时打开描述符，取消订阅也会释放。
    return _read(path, start, endInclusive);
  }

  Stream<List<int>> _read(String path, int start, int? end) async* {
    // 已借出的惰性流可能在预取取消阶段才订阅；撤销会话后不得再打开句柄。
    if (_closed) return;
    int? handle;
    var readFailed = false;
    try {
      final opened = await _call<Map<Object?, Object?>>('openFile', {
        'path': path,
      });
      handle = opened['handle']! as int;
      if (_closed) return;
      final length = opened['size']! as int;
      final limit = end == null ? length : (end + 1).clamp(0, length);
      var offset = start;
      while (!_closed && offset < limit) {
        final count = (limit - offset).clamp(1, _chunkBytes);
        final bytes = await _call<Uint8List>('readFile', {
          'handle': handle,
          'offset': offset,
          'count': count,
        });
        if (_closed) return;
        if (bytes.isEmpty || bytes.length > count) {
          throw StateError('本地文件读取范围异常');
        }
        offset += bytes.length;
        yield bytes;
      }
    } catch (_) {
      readFailed = true;
      // 会话已撤销的在途原生请求不再交付数据；活跃会话的真实故障仍向上游传播。
      if (!_closed) rethrow;
    } finally {
      if (!_closed && handle != null) {
        try {
          await _call<void>('closeFile', {'handle': handle});
        } catch (error) {
          // 原生异常可能包含系统路径或授权内容，仅记录故障分类。
          try {
            _diagnosticLog?.logEvent(
              subsystem: DiagnosticSubsystem.source,
              code: 'DOCUMENT_TREE_FILE_RELEASE_FAILED',
              message: '授权目录文件句柄释放失败',
              severity: DiagnosticSeverity.warn,
              source: 'AndroidDocumentTreeGateway',
              context: {
                'errorType': error.runtimeType.toString(),
                if (error is SourceAccessException) 'kind': error.kind.name,
                'readFailed': readFailed,
              },
            );
          } catch (_) {
            // 诊断记录失败不能覆盖主故障。
          }
          // 读取成功时仍需报告释放故障；读取失败时保留原异常和堆栈。
          if (!readFailed && !_closed) rethrow;
        }
      }
    }
  }

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async {
    if (maxBytes <= 0) return '';
    final length = await probeFileLength(relativePath);
    if (length == null) return null;
    if (length == 0) return '';
    final stream = await openByteRange(
      relativePath,
      start: 0,
      endInclusive: maxBytes - 1,
    );
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      bytes.add(chunk);
    }
    return utf8.decode(bytes.takeBytes(), allowMalformed: true);
  }

  @override
  Future<String?> testConnection() async {
    try {
      await listDirectory('');
      return null;
    } on SourceAccessException catch (error) {
      return error.message;
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _invoke<void>(_channel, 'closeRoot', {'session': _session});
  }
}
