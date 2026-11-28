import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// 只阻断指定合成媒体的后续字节，不改变客户端缓存和解码参数。
final class PlaybackAuditNetworkStall {
  PlaybackAuditNetworkStall._(this.path, this.fileSize, this.cutoff);

  final String path;
  final int fileSize;
  final int cutoff;
  final _release = Completer<void>();
  int blockedRequests = 0;

  bool get isReleased => _release.isCompleted;

  void resume() {
    if (!isReleased) _release.complete();
  }
}

/// 限定合成媒体文件的只读回环服务，真实经过 WebDAV 网关与 libmpv。
class PlaybackAuditWebDav {
  PlaybackAuditWebDav._(this._server, this._files);
  final HttpServer _server;
  final Map<String, List<int>> _files;
  final Set<String> methods = {};
  int rangeRequests = 0;
  PlaybackAuditNetworkStall? _stall;

  Uri get rootUri => Uri.parse('http://127.0.0.1:${_server.port}/dav/');

  static Future<PlaybackAuditWebDav> start(
    String fixture, {
    bool includeVideo = false,
  }) async {
    final files = <String, List<int>>{};
    for (final entry in Directory('$fixture/CD').listSync(followLinks: false)) {
      if (entry is File &&
          RegExp(
            r'^0[1-4]\.(flac|lrc)$',
          ).hasMatch(entry.uri.pathSegments.last)) {
        files['/dav/CD/${entry.uri.pathSegments.last}'] = await entry
            .readAsBytes();
      }
    }
    if (includeVideo) {
      for (final name in ['01.mkv', '01.sc.ass']) {
        final file = File('$fixture/$name');
        if (file.existsSync()) files['/dav/$name'] = await file.readAsBytes();
      }
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fixtureServer = PlaybackAuditWebDav._(server, files);
    server.listen((request) => unawaited(fixtureServer._serve(request)));
    return fixtureServer;
  }

  /// 生成 60 秒 96kHz 双声道 PCM，预留可实播的首段，再阻塞后续网络。
  PlaybackAuditNetworkStall installNetworkStall() {
    if (_stall != null) throw StateError('测试停顿已存在');
    const rate = 96000;
    const seconds = 60;
    const frameBytes = 4;
    final data = Uint8List(44 + rate * seconds * frameBytes);
    final header = ByteData.sublistView(data, 0, 44);
    void tag(int offset, String value) {
      data.setRange(offset, offset + value.length, value.codeUnits);
    }

    tag(0, 'RIFF');
    header.setUint32(4, data.length - 8, Endian.little);
    tag(8, 'WAVE');
    tag(12, 'fmt ');
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, 2, Endian.little);
    header.setUint32(24, rate, Endian.little);
    header.setUint32(28, rate * frameBytes, Endian.little);
    header.setUint16(32, frameBytes, Endian.little);
    header.setUint16(34, 16, Endian.little);
    tag(36, 'data');
    header.setUint32(40, data.length - 44, Endian.little);
    final samples = ByteData(rate * frameBytes);
    for (var frame = 0; frame < rate; frame++) {
      // 低电平双声道合成信号，保持原有播放安全链。
      samples.setInt16(
        frame * frameBytes,
        (320 * math.sin(2 * math.pi * 997 * frame / rate)).round(),
        Endian.little,
      );
      samples.setInt16(
        frame * frameBytes + 2,
        (320 * math.sin(2 * math.pi * 1703 * frame / rate)).round(),
        Endian.little,
      );
    }
    for (var second = 0; second < seconds; second++) {
      final offset = 44 + second * samples.lengthInBytes;
      data.setRange(
        offset,
        offset + samples.lengthInBytes,
        samples.buffer.asUint8List(),
      );
    }
    const path = '/dav/CD/05.wav';
    _files[path] = data;
    return _stall = PlaybackAuditNetworkStall._(
      path,
      data.length,
      2 * 1024 * 1024,
    );
  }

  /// 在停顿恢复后的同一物理文件上建立三段 CUE 索引。
  int installCueSheet() {
    if (_stall?.isReleased != true) throw StateError('停顿夹具尚未恢复');
    final data = utf8.encode(
      'TITLE "Audit"\n'
      'FILE "05.wav" WAVE\n'
      '  TRACK 01 AUDIO\n'
      '    TITLE "01"\n'
      '    INDEX 01 00:00:00\n'
      '  TRACK 02 AUDIO\n'
      '    TITLE "02"\n'
      '    INDEX 01 00:05:00\n'
      '  TRACK 03 AUDIO\n'
      '    TITLE "03"\n'
      '    INDEX 01 00:10:00\n',
    );
    _files['/dav/CD/05.cue'] = data;
    return data.length;
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    try {
      methods.add(request.method);
      final path = request.uri.path;
      if (request.method == 'PROPFIND') {
        await request.drain<void>();
        final children = switch (path) {
          '/dav/' => [
            '/dav/CD/',
            ..._files.keys.where((key) => !key.startsWith('/dav/CD/')),
          ],
          '/dav/CD/' =>
            _files.keys.where((key) => key.startsWith('/dav/CD/')).toList(),
          _ => <String>[],
        };
        response.statusCode = 207;
        response.headers.contentType = ContentType(
          'application',
          'xml',
          charset: 'utf-8',
        );
        response.write(
          '<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">',
        );
        for (final child in children) {
          final directory = child.endsWith('/');
          response.write(
            '<D:response><D:href>$child</D:href><D:propstat><D:prop>'
            '<D:resourcetype>${directory ? '<D:collection/>' : ''}</D:resourcetype>'
            '<D:getcontentlength>${_files[child]?.length ?? 0}</D:getcontentlength>'
            '<D:getetag>"fixture-v1"</D:getetag>'
            '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>',
          );
        }
        response.write('</D:multistatus>');
        await response.close();
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = 405;
        await response.close();
        return;
      }
      final data = _files[path];
      if (data == null) {
        response.statusCode = 404;
        await response.close();
        return;
      }
      response.headers.set(HttpHeaders.etagHeader, '"fixture-v1"');
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      var start = 0;
      var end = data.length - 1;
      final rawRange = request.headers.value(HttpHeaders.rangeHeader);
      if (rawRange != null) {
        final range = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(rawRange);
        if (range == null) {
          response.statusCode = 416;
          await response.close();
          return;
        }
        start = int.parse(range.group(1)!);
        end = (int.tryParse(range.group(2)!) ?? end).clamp(0, end);
        if (start > end) {
          response.statusCode = 416;
          await response.close();
          return;
        }
        rangeRequests++;
        response.statusCode = 206;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${data.length}',
        );
      }
      response.contentLength = end - start + 1;
      if (request.method == 'GET') {
        final stall = _stall;
        if (stall != null &&
            path == stall.path &&
            !stall.isReleased &&
            end >= stall.cutoff) {
          if (start < stall.cutoff) {
            response.add(data.sublist(start, stall.cutoff));
          }
          stall.blockedRequests++;
          await response.flush();
          await stall._release.future;
          response.add(data.sublist(math.max(start, stall.cutoff), end + 1));
        } else {
          response.add(data.sublist(start, end + 1));
        }
      }
      await response.close();
    } on Object {
      // 播放器主动取消预取可能关闭下游连接，服务端不重试或写入文件。
      try {
        await response.close();
      } on Object {
        // 已经关闭的连接无需重复处理。
      }
    }
  }

  Future<void> close() async {
    _stall?.resume();
    await _server.close(force: true);
  }
}
