import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_sources/engine_sources.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

class _InMemoryByteGateway implements ByteRangeReadableGateway {
  _InMemoryByteGateway(this.files);

  final Map<String, Uint8List> files;
  bool closed = false;

  @override
  Future<int?> probeFileLength(String relativePath) async {
    return files[relativePath]?.length;
  }

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async {
    final data = files[relativePath];
    if (data == null) {
      throw PathNotFoundException(relativePath, const OSError('Not Found'));
    }
    final safeStart = start.clamp(0, data.length);
    final safeEnd = endInclusive == null
        ? data.length
        : (endInclusive + 1).clamp(safeStart, data.length);
    return Stream<List<int>>.value(data.sublist(safeStart, safeEnd));
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

class _SuspendedByteGateway implements ByteRangeReadableGateway {
  final started = Completer<void>();
  final canceled = Completer<void>();
  final bool emitFirst;
  bool closed = false;
  _SuspendedByteGateway({required this.emitFirst});

  @override
  Future<int?> probeFileLength(String relativePath) async => 2 * 1024 * 1024;

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async {
    late StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onListen: () {
        if (emitFirst) controller.add(Uint8List(128));
        started.complete();
      },
      onCancel: () {
        expect(closed, isFalse, reason: '必须先取消读取才能关闭网关');
        canceled.complete();
        unawaited(controller.close());
      },
    );
    return controller.stream;
  }

  @override
  Future<void> close() async {
    expect(canceled.isCompleted, isTrue);
    closed = true;
  }
}

class _RecordingByteGateway extends _InMemoryByteGateway {
  _RecordingByteGateway(super.files);
  final List<(int, int?)> ranges = <(int, int?)>[];

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) {
    ranges.add((start, endInclusive));
    return super.openByteRange(
      relativePath,
      start: start,
      endInclusive: endInclusive,
    );
  }
}

class _ValidatedResumeGateway implements ValidatedByteRangeGateway {
  _ValidatedResumeGateway(this.data, {required this.etag});

  final Uint8List data;
  String etag;
  bool dropMidwayOnce = false;
  bool forceWrongStartOnResume = false;
  int calls = 0;

  @override
  Future<int?> probeFileLength(String relativePath) async => data.length;

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async {
    final res = await openValidatedByteRange(
      relativePath,
      start: start,
      endInclusive: endInclusive,
    );
    return res.stream;
  }

  @override
  Future<ValidatedByteRangeStream> openValidatedByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
    String? expectedStrongValidator,
  }) async {
    calls += 1;
    final actualStart = forceWrongStartOnResume && calls > 1 ? 0 : start;
    final end = (endInclusive ?? data.length - 1).clamp(start, data.length - 1);
    if (dropMidwayOnce && calls == 1) {
      final mid = start + ((end - start + 1) ~/ 2);
      return ValidatedByteRangeStream(
        stream: Stream<List<int>>.value(data.sublist(start, mid)),
        start: actualStart,
        endInclusive: end,
        totalLength: data.length,
        strongValidator: etag,
        isPartialContent: true,
      );
    }
    return ValidatedByteRangeStream(
      stream: Stream<List<int>>.value(data.sublist(start, end + 1)),
      start: actualStart,
      endInclusive: end,
      totalLength: data.length,
      strongValidator: etag,
      isPartialContent: true,
    );
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('LocalStreamBridge HTTP 206 流网桥、Digest 认证与外挂字幕匹配测试', () {
    late Directory tempRoot;
    late LocalStreamBridge bridge;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('konata_bridge_test_');
      bridge = LocalStreamBridge(
        storageRoot: PortableStorageRootService(
          overrideRootPath: tempRoot.path,
        ),
      );
    });

    tearDown(() async {
      await bridge.close();
      if (tempRoot.existsSync()) {
        await tempRoot.delete(recursive: true);
      }
    });

    for (final emitFirst in [false, true]) {
      final stage = emitFirst ? '传输中' : '首包等待中';
      test('注销会话先取消$stage的字节流', () async {
        final gateway = _SuspendedByteGateway(emitFirst: emitFirst);
        final reg = await bridge.registerSession(
          gateway: gateway,
          relativePath: 'test.mkv',
          fileName: 'test.mkv',
          knownLength: 2 * 1024 * 1024,
          ownsGateway: true,
        );
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final req = await client.getUrl(reg.url);
        final pending = req.close();
        await gateway.started.future;
        if (emitFirst) {
          final res = await pending;
          final first = Completer<void>();
          final ended = Completer<void>();
          final sub = res.listen(
            (_) {
              if (!first.isCompleted) first.complete();
            },
            onError: (Object _) {
              if (!ended.isCompleted) ended.complete();
            },
            onDone: () {
              if (!ended.isCompleted) ended.complete();
            },
          );
          await first.future;
          await bridge.unregisterSession(reg.token);
          await ended.future;
          await sub.cancel();
        } else {
          await bridge.unregisterSession(reg.token);
          final res = await pending;
          expect(res.statusCode, HttpStatus.notFound);
          await res.drain<void>();
        }
        expect(gateway.closed, isTrue);
        expect(bridge.activeSessionCount, 0);
      });
    }

    test('回环流网桥支持完整 200 OK、206 精确字节区间、ETag/If-Range 校验与 416 越界防护', () async {
      final videoPayload = Uint8List.fromList(
        List<int>.generate(1024, (i) => i % 251),
      );
      final gateway = _InMemoryByteGateway(<String, Uint8List>{
        'Anime/01.mkv': videoPayload,
      });
      final session = await bridge.registerSession(
        gateway: gateway,
        relativePath: 'Anime/01.mkv',
        fileName: '01.mkv',
        knownLength: videoPayload.length,
        ownsGateway: true,
      );

      expect(session.url.host, '127.0.0.1');
      expect(bridge.port, greaterThan(0));
      expect(bridge.activeSessionCount, 1);

      final client = HttpClient();
      try {
        // 1. 合法区间请求返回 206 Partial Content 与强 ETag。
        final req206 = await client.getUrl(session.url);
        req206.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
        final res206 = await req206.close();
        final body206 = await res206.fold<List<int>>(
          <int>[],
          (buf, chunk) => buf..addAll(chunk),
        );
        expect(res206.statusCode, HttpStatus.partialContent);
        expect(
          res206.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 100-199/1024',
        );
        expect(res206.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
        final etag = res206.headers.value(HttpHeaders.etagHeader);
        expect(etag, isNotNull);
        expect(body206.length, 100);
        expect(body206, equals(videoPayload.sublist(100, 200)));

        // 2. 携带匹配强 ETag 的 If-Range 返回 206。
        final reqIfRangeHit = await client.getUrl(session.url);
        reqIfRangeHit.headers.set(HttpHeaders.rangeHeader, 'bytes=0-15');
        reqIfRangeHit.headers.set(HttpHeaders.ifRangeHeader, etag!);
        final resIfRangeHit = await reqIfRangeHit.close();
        final bodyHit = await resIfRangeHit.fold<List<int>>(
          <int>[],
          (buf, chunk) => buf..addAll(chunk),
        );
        expect(resIfRangeHit.statusCode, HttpStatus.partialContent);
        expect(bodyHit, equals(videoPayload.sublist(0, 16)));

        // 3. 携带不匹配或弱验证器 If-Range 回退为 200 全量流。
        final reqIfRangeMiss = await client.getUrl(session.url);
        reqIfRangeMiss.headers.set(HttpHeaders.rangeHeader, 'bytes=0-15');
        reqIfRangeMiss.headers.set(HttpHeaders.ifRangeHeader, 'W/$etag');
        final resIfRangeMiss = await reqIfRangeMiss.close();
        final bodyMiss = await resIfRangeMiss.fold<List<int>>(
          <int>[],
          (buf, chunk) => buf..addAll(chunk),
        );
        expect(resIfRangeMiss.statusCode, HttpStatus.ok);
        expect(bodyMiss, equals(videoPayload));

        // 4. 无 Range 请求头返回 200 完整流。
        final req200 = await client.getUrl(session.url);
        final res200 = await req200.close();
        final body200 = await res200.fold<List<int>>(
          <int>[],
          (buf, chunk) => buf..addAll(chunk),
        );
        expect(res200.statusCode, HttpStatus.ok);
        expect(body200, equals(videoPayload));

        // 5. 越界区间返回 416。
        final req416 = await client.getUrl(session.url);
        req416.headers.set(HttpHeaders.rangeHeader, 'bytes=5000-6000');
        final res416 = await req416.close();
        await res416.drain<void>();
        expect(res416.statusCode, HttpStatus.requestedRangeNotSatisfiable);
      } finally {
        client.close();
      }

      await bridge.unregisterSession(session.token);
      expect(gateway.closed, isTrue);
      expect(bridge.activeSessionCount, 0);
    });

    test('支持虚拟 CUE 与 M3U8 专辑会话（含 UTF-8 BOM）与本地影子 CUE 落盘', () async {
      final track1 = Uint8List.fromList(
        List<int>.generate(512, (i) => i % 256),
      );
      final track2 = Uint8List.fromList(
        List<int>.generate(256, (i) => (i + 7) % 256),
      );
      final gateway = _InMemoryByteGateway(<String, Uint8List>{
        'Music/CD1/disc.flac': track1,
        'Music/CD1/bonus.flac': track2,
      });

      final cueReg = await bridge.registerCueAlbumSession(
        gateway: gateway,
        normalizedCueText: 'TITLE "测试专辑"\nFILE "disc.flac" WAVE\n',
        audioEntries: const <VirtualAlbumAudioEntry>[
          VirtualAlbumAudioEntry(
            entryFileName: 'disc.flac',
            relativePath: 'Music/CD1/disc.flac',
            knownLength: 512,
          ),
        ],
        ownsGateway: false,
      );
      expect(bridge.activeSessionCount, 1);

      final m3uReg = await bridge.registerPlaylistM3u8Session(
        gateway: gateway,
        audioEntries: const <VirtualAlbumAudioEntry>[
          VirtualAlbumAudioEntry(
            entryFileName: 'disc.flac',
            relativePath: 'Music/CD1/disc.flac',
            knownLength: 512,
            title: '第一首',
            performer: '测试歌手',
            durationSeconds: 180,
          ),
          VirtualAlbumAudioEntry(
            entryFileName: 'bonus.flac',
            relativePath: 'Music/CD1/bonus.flac',
            knownLength: 256,
          ),
        ],
        ownsGateway: true,
      );
      expect(bridge.activeSessionCount, 2);

      final client = HttpClient();
      try {
        final cueReq = await client.getUrl(cueReg.manifestUrl);
        final cueRes = await cueReq.close();
        final cueBytes = await cueRes.fold<List<int>>(
          <int>[],
          (b, c) => b..addAll(c),
        );
        expect(cueRes.statusCode, HttpStatus.ok);
        expect(cueBytes.sublist(0, 3), equals(const <int>[0xEF, 0xBB, 0xBF]));
        expect(utf8.decode(cueBytes.sublist(3)), contains('测试专辑'));

        final audioReq = await client.getUrl(cueReg.primaryAudioUrl);
        audioReq.headers.set(HttpHeaders.rangeHeader, 'bytes=10-19');
        final audioRes = await audioReq.close();
        final audioSlice = await audioRes.fold<List<int>>(
          <int>[],
          (b, c) => b..addAll(c),
        );
        expect(audioRes.statusCode, HttpStatus.partialContent);
        expect(audioSlice, equals(track1.sublist(10, 20)));

        final m3uReq = await client.getUrl(m3uReg.manifestUrl);
        final m3uRes = await m3uReq.close();
        final m3uBody = await utf8.decoder.bind(m3uRes).join();
        expect(m3uRes.statusCode, HttpStatus.ok);
        expect(m3uBody, startsWith('#EXTM3U'));
        expect(m3uBody, contains('#EXTINF:180,测试歌手 - 第一首'));
      } finally {
        client.close();
      }

      final shadowPath = await bridge.writeLocalShadowCue(
        seedKey: 'album_seed_1',
        normalizedCueText: 'TITLE "影子清单"\n',
      );
      final shadowBytes = File(shadowPath).readAsBytesSync();
      expect(shadowBytes.sublist(0, 3), equals(const <int>[0xEF, 0xBB, 0xBF]));
      expect(utf8.decode(shadowBytes.sublist(3)), contains('影子清单'));

      bridge.touchAlbumSession(cueReg.albumToken);
      await bridge.unregisterAlbumSession(cueReg.albumToken);
      expect(gateway.closed, isFalse);
      await bridge.unregisterAlbumSession(m3uReg.albumToken);
      expect(gateway.closed, isTrue);
    });

    test('支持元信息预热、故障诊断追踪与空闲会话回收', () async {
      final payload = Uint8List.fromList(
        List<int>.generate(2048, (i) => i % 251),
      );
      final gw = _InMemoryByteGateway(<String, Uint8List>{
        'Anime/ep01.mkv': payload,
      });
      final session = await bridge.registerSession(
        gateway: gw,
        relativePath: 'Anime/ep01.mkv',
        fileName: 'ep01.mkv',
        knownLength: payload.length,
        ownsGateway: true,
      );

      final prewarmed = await bridge.prewarmSessionMetadata(
        session.token,
        headBytes: 512,
        tailBytes: 256,
      );
      expect(prewarmed, isTrue);

      final missingGw = _InMemoryByteGateway(const <String, Uint8List>{});
      final missingSession = await bridge.registerSession(
        gateway: missingGw,
        relativePath: 'Anime/missing.mkv',
        fileName: 'missing.mkv',
      );
      final client = HttpClient();
      try {
        final req = await client.getUrl(missingSession.url);
        final res = await req.close();
        await res.drain<void>();
        expect(res.statusCode, HttpStatus.notFound);
      } finally {
        client.close();
      }
      expect(
        bridge.lastErrorKind(token: missingSession.token),
        SourceAccessProblemKind.path,
      );
      expect(
        bridge.describeLastError(relativePath: 'Anime/missing.mkv'),
        contains('Anime/missing.mkv'),
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));
      final pruned = await bridge.pruneIdleSessions(
        maxIdle: Duration.zero,
        now: DateTime.now().add(const Duration(minutes: 1)),
      );
      expect(pruned, 2);
      expect(bridge.activeSessionCount, 0);
      expect(gw.closed, isTrue);
    });

    test('远程分块窗口有界且完整热块缓存可复用，不再发送全文件 Range', () async {
      const mib = 1024 * 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(6 * mib, (i) => i % 251),
      );
      final gw = _RecordingByteGateway(<String, Uint8List>{
        'Anime/01.mkv': payload,
      });
      final reader = RemoteWindowReader(
        gateway: gw,
        relativePath: 'Anime/01.mkv',
        totalLength: payload.length,
      );
      final first = await reader
          .read(start: 0, endInclusive: payload.length - 1)
          .expand((chunk) => chunk)
          .toList();
      expect(first, payload);
      expect(gw.ranges, <(int, int?)>[
        (0, mib - 1),
        (mib, 5 * mib - 1),
        (5 * mib, 6 * mib - 1),
      ]);
      expect(reader.cachedBytes, payload.length);

      final before = gw.ranges.length;
      final repeat = await reader
          .read(start: 0, endInclusive: 1023)
          .expand((chunk) => chunk)
          .toList();
      expect(repeat, payload.sublist(0, 1024));
      final seek = await reader
          .read(start: 2 * mib, endInclusive: 2 * mib + 255)
          .expand((chunk) => chunk)
          .toList();
      expect(seek, payload.sublist(2 * mib, 2 * mib + 256));
      expect(gw.ranges.length, before);
    });

    test('大媒体跨首尾边界只保留元数据区，头尾热读不再相互驱逐', () async {
      const mib = 1024 * 1024;
      final payload = Uint8List(24 * mib);
      payload[17] = 31;
      payload[2 * mib - 1] = 79;
      payload[22 * mib] = 123;
      payload[payload.length - 1] = 211;
      final gw = _RecordingByteGateway({'large.mkv': payload});
      final reader = RemoteWindowReader(
        gateway: gw,
        relativePath: 'large.mkv',
        totalLength: payload.length,
      );
      Future<int> readLength(int start, int end) async {
        var length = 0;
        await for (final chunk in reader.read(
          start: start,
          endInclusive: end,
        )) {
          length += chunk.length;
        }
        return length;
      }

      expect(await readLength(0, 5 * mib - 1), 5 * mib);
      expect(reader.cachedBytes, 2 * mib);
      expect(await readLength(20 * mib, 24 * mib - 1), 4 * mib);
      expect(reader.cachedBytes, 4 * mib);
      final requestCount = gw.ranges.length;
      Future<int> byteAt(int offset) async =>
          (await reader.read(start: offset, endInclusive: offset).single)
              .single;
      expect(await byteAt(17), 31);
      expect(await byteAt(2 * mib - 1), 79);
      expect(await byteAt(22 * mib), 123);
      expect(await byteAt(payload.length - 1), 211);
      expect(gw.ranges.length, requestCount);
      // 非元数据区仍须向源端精确请求。
      expect(await byteAt(3 * mib), 0);
      expect(gw.ranges.last, (3 * mib, 3 * mib));
      expect(reader.cachedBytes, 4 * mib);
    });

    test('RemoteWindowReader 断流续传核验强 ETag，起点错位时立即熔断', () async {
      final data = Uint8List.fromList(List<int>.generate(1024, (i) => i % 251));
      final okGw = _ValidatedResumeGateway(data, etag: '"v1"')
        ..dropMidwayOnce = true;
      final okReader = RemoteWindowReader(
        gateway: okGw,
        relativePath: 'a.mkv',
        totalLength: data.length,
      );
      final bytes = await okReader
          .read(start: 0, endInclusive: 511)
          .expand((c) => c)
          .toList();
      expect(bytes, equals(data.sublist(0, 512)));
      expect(okGw.calls, 2);

      final badGw = _ValidatedResumeGateway(data, etag: '"v1"')
        ..dropMidwayOnce = true
        ..forceWrongStartOnResume = true;
      final badReader = RemoteWindowReader(
        gateway: badGw,
        relativePath: 'a.mkv',
        totalLength: data.length,
      );
      await expectLater(
        badReader.read(start: 0, endInclusive: 511).drain<void>(),
        throwsA(isA<UpstreamRangeMismatchException>()),
      );
    });

    test('远程分块对局部 Range 严格只取所需字节，不做无关大块读取', () async {
      final gw = _RecordingByteGateway(<String, Uint8List>{
        'Anime/01.flac': Uint8List.fromList(
          List<int>.generate(4096, (i) => i % 251),
        ),
      });
      final reader = RemoteWindowReader(
        gateway: gw,
        relativePath: 'Anime/01.flac',
        totalLength: 4096,
      );
      final bytes = await reader
          .read(start: 100, endInclusive: 199)
          .expand((chunk) => chunk)
          .toList();
      expect(bytes, gw.files['Anime/01.flac']!.sublist(100, 200));
      expect(gw.ranges, <(int, int?)>[(100, 199)]);
    });

    test('远程外挂字幕原子落盘、校验摘要并支持零网络本地缓存命中', () async {
      const assText = '[Script Info]\nTitle: Frieren EP01 CHS\n';
      final gateway = _InMemoryByteGateway(<String, Uint8List>{
        'Frieren/01_chs.ass': Uint8List.fromList(assText.codeUnits),
      });

      final records = await bridge.materializeRemoteSubtitleRecords(
        gateway: gateway,
        workId: 'test_work_sub_1',
        sourceId: 'src_1',
        subtitleRelativePaths: const <String>['Frieren/01_chs.ass'],
      );
      expect(records, hasLength(1));
      final rec = records.first;
      expect(rec.byteLength, assText.length);
      expect(rec.sourceSha1, hasLength(40));
      final subFile = File(rec.localFilePath);
      expect(subFile.existsSync(), isTrue);
      expect(await subFile.readAsString(), assText);

      final cached = await bridge.resolveExistingCachedSubtitles(
        workId: 'test_work_sub_1',
        sourceId: 'src_1',
        subtitleRelativePaths: const <String>['Frieren/01_chs.ass'],
      );
      expect(cached, equals(<String>[rec.localFilePath]));
    });

    test('SubtitleMatcher 剥离语言后缀并支持同目录按集号跨文件名匹配', () {
      expect(
        SubtitleMatcher.stripLanguageSuffixes(
          '[VCB-Studio] Frieren [03]_chs.ass',
        ),
        '[VCB-Studio] Frieren [03]',
      );
      expect(
        SubtitleMatcher.stripLanguageSuffixes('Frieren - 03[SC].ass'),
        'Frieren - 03',
      );
      expect(
        SubtitleMatcher.stripLanguageSuffixes('Frieren - 03.tc.srt'),
        'Frieren - 03',
      );
      expect(
        SubtitleMatcher.stripLanguageSuffixes('Frieren - 03.jpn.ass'),
        'Frieren - 03',
      );

      final matched = SubtitleMatcher.matchForVideo(
        videoRelativePath: 'Frieren/[VCB-Studio] Frieren [03][1080p].mkv',
        allSubtitleRelativePaths: const <String>[
          'Frieren/[SweetSub] Frieren - 03_chs.ass',
          'Frieren/Subs/[VCB-Studio] Frieren [03].SC.srt',
          'Frieren/[SweetSub] Frieren - 04_chs.ass',
        ],
      );

      expect(
        matched.subtitlePaths,
        containsAll(<String>[
          'Frieren/[SweetSub] Frieren - 03_chs.ass',
          'Frieren/Subs/[VCB-Studio] Frieren [03].SC.srt',
        ]),
      );
      expect(
        matched.subtitlePaths,
        isNot(contains('Frieren/[SweetSub] Frieren - 04_chs.ass')),
      );
      expect(matched.subtitleGroupHint, 'SweetSub');
    });

    test('WebDavDigestAuth 对 401 Digest 质询正确计算请求头', () {
      final header = WebDavDigestAuth.buildAuthorizationHeader(
        wwwAuthenticateHeader:
            'Digest realm="Synology WebDAV", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", qop="auth", algorithm=MD5, opaque="5ccc069c403ebaf9f0171e9517f40e41"',
        method: 'PROPFIND',
        uri: Uri.parse('https://nas.local:5006/Anime/'),
        username: 'konata',
        password: 'secret_password',
      );

      expect(header, isNotNull);
      expect(header, startsWith('Digest '));
      expect(header, contains('username="konata"'));
      expect(header, contains('realm="Synology WebDAV"'));
      expect(header, contains('nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093"'));
      expect(header, contains('uri="/Anime/"'));
      expect(header, contains('qop=auth'));
      expect(header, contains('response="'));
    });

    test('WebDavConnectionPool 复用保活客户端与质询并保护凭据不落明文', () async {
      const rawPassword = 'super_secret_webdav_password';
      final keyA = WebDavConnectionPool.buildOriginKey(
        rootUri: Uri.parse('https://NAS.local:5006/Anime'),
        username: 'konata',
        password: rawPassword,
      );
      final keyB = WebDavConnectionPool.buildOriginKey(
        rootUri: Uri.parse('https://nas.local:5006/OtherRoot/'),
        username: 'konata',
        password: rawPassword,
      );
      final keyDiffPwd = WebDavConnectionPool.buildOriginKey(
        rootUri: Uri.parse('https://nas.local:5006/Anime'),
        username: 'konata',
        password: 'another_password',
      );
      expect(keyA, equals(keyB));
      expect(keyA, isNot(equals(keyDiffPwd)));
      expect(keyA, isNot(contains(rawPassword)));

      var createdClients = 0;
      var closedClients = 0;
      var unauthRequests = 0;
      var digestRequests = 0;

      const propfindXml = '''<?xml version="1.0" encoding="utf-8" ?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/Anime/01.mkv</D:href>
    <D:propstat>
      <D:prop><D:getcontentlength>1234</D:getcontentlength></D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
</D:multistatus>''';

      final pool = WebDavConnectionPool(
        clientBuilder: () {
          createdClients += 1;
          return _CountingMockClient(
            onRequest: (request) async {
              final auth =
                  request.headers[HttpHeaders.authorizationHeader] ?? '';
              if (auth.startsWith('Digest ')) {
                digestRequests += 1;
                return http.Response(propfindXml, 207);
              }
              unauthRequests += 1;
              return http.Response(
                '',
                401,
                headers: const <String, String>{
                  'www-authenticate':
                      'Digest realm="Synology", nonce="abc123", qop="auth", algorithm=MD5',
                },
              );
            },
            onClose: () => closedClients += 1,
          );
        },
      );

      final gw1 = WebDavSourceGateway(
        rootUri: Uri.parse('https://nas.local:5006/Anime/'),
        username: 'konata',
        password: rawPassword,
        connectionPool: pool,
      );
      final entries1 = await gw1.listDirectory('');
      expect(entries1, hasLength(1));
      await gw1.close();
      expect(closedClients, equals(0));
      expect(pool.activeHostCount, equals(1));
      expect(unauthRequests, equals(1));
      expect(digestRequests, equals(1));

      final gw2 = WebDavSourceGateway(
        rootUri: Uri.parse('https://nas.local:5006/Anime/'),
        username: 'konata',
        password: rawPassword,
        connectionPool: pool,
      );
      final entries2 = await gw2.listDirectory('');
      expect(entries2, hasLength(1));
      await gw2.close();
      expect(createdClients, equals(1));
      expect(unauthRequests, equals(1));
      expect(digestRequests, equals(2));

      final secureStorage = InMemorySecureStorage();
      final credStore = SourceCredentialStore(storage: secureStorage);
      await credStore.savePassword('src_dav', rawPassword);
      final factory = MediaSourceGatewayFactory(
        credentialStore: credStore,
        webDavPool: pool,
      );
      final src = MediaSourceView(
        id: SourceId('src_dav'),
        kind: MediaSourceKind.webdav,
        label: 'NAS',
        location: 'https://nas.local:5006/Anime/',
        username: 'konata',
      );
      final pooledFromFactory = await factory.create(src);
      await pooledFromFactory.close();
      expect(createdClients, equals(1));

      final overrideFromFactory = await factory.create(
        src,
        passwordOverride: 'temp_pwd',
      );
      expect(pool.activeHostCount, equals(1));
      await overrideFromFactory.close();

      pool.dispose();
      expect(closedClients, equals(1));
    });

    test('WebDavSourceGateway 精确编码特殊字符路径且内网地址强制直连绕过代理', () async {
      Uri? capturedUri;
      final mockClient = MockClient((request) async {
        capturedUri = request.url;
        return http.Response.bytes(
          const <int>[0x66, 0x4C, 0x61, 0x43],
          206,
          headers: const <String, String>{'content-range': 'bytes 0-3/4'},
        );
      });
      final gw = WebDavSourceGateway(
        rootUri: Uri.parse('http://192.168.1.247:29798/dav'),
        httpClient: mockClient,
      );
      final stream = await gw.openByteRange(
        '未添加TMDB ID/加速世界 TV+Movie/[SweetSub&VCB] {tmdb-217512}/ドラマ + CD-1.flac',
        start: 0,
        endInclusive: 3,
      );
      final bytes = await stream.expand((c) => c).toList();
      expect(bytes, equals(const <int>[0x66, 0x4C, 0x61, 0x43]));
      expect(capturedUri, isNotNull);
      final rawUrl = capturedUri.toString();
      expect(rawUrl, contains('TV%2BMovie'));
      expect(rawUrl, contains('SweetSub%26VCB'));
      expect(rawUrl, contains('%20%2B%20CD-1.flac'));
      expect(rawUrl, isNot(contains('%25')));

      expect(
        WebDavGatewayConfig.resolveSmartProxy(
          Uri.parse('http://192.168.1.247:29798/dav'),
        ),
        equals('DIRECT'),
      );
      expect(
        WebDavGatewayConfig.resolveSmartProxy(
          Uri.parse('http://100.88.12.34:5244/dav'),
        ),
        equals('DIRECT'),
      );
      expect(
        WebDavGatewayConfig.resolveSmartProxy(
          Uri.parse('http://127.0.0.1:61325/stream/abc/01.flac'),
        ),
        equals('DIRECT'),
      );
    });

    group('WebDAV 目录清单完整性', () {
      const self =
          '<d:response><d:href>/dav/Show/</d:href>'
          '<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>'
          '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';
      const file =
          '<d:response><d:href>/dav/Show/01.mkv</d:href>'
          '<d:propstat><d:prop><d:getcontentlength>42</d:getcontentlength></d:prop>'
          '<d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
          '<d:propstat><d:prop><d:getetag/></d:prop>'
          '<d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>';
      String listing(String body) =>
          '<d:multistatus xmlns:d="DAV:">$body</d:multistatus>';
      Future<List<RemoteEntry>> read(
        String body, {
        int status = 207,
        String root = '/dav/',
        String directory = 'Show',
      }) async {
        final client = MockClient((request) async {
          expect(request.method, 'PROPFIND');
          return http.Response.bytes(utf8.encode(body), status);
        });
        final gateway = WebDavSourceGateway(
          rootUri: Uri.parse('https://example.invalid$root'),
          httpClient: client,
        );
        try {
          return await gateway.listDirectory(directory);
        } finally {
          await gateway.close();
          client.close();
        }
      }

      test('允许仅含目录自身的空清单、部分可选属性缺失及省略自身的正常文件列表', () async {
        expect(await read(listing(self)), isEmpty);
        for (final body in [file, '$self$file']) {
          final entry = (await read(listing(body))).single;
          expect(entry.relativePath, 'Show/01.mkv');
          expect(entry.size, 42);
          expect(entry.etag, isNull);
        }
      });

      test('解析本目录相对路径和完整地址，文件名仅解码一次', () async {
        for (final path in [
          '01%20%23%252F.mkv',
          './01%20%23%252F.mkv',
          '/dav/Show/01%20%23%252F.mkv',
          'https://example.invalid/dav/Show/01%20%23%252F.mkv',
        ]) {
          final body = file.replaceFirst('/dav/Show/01.mkv', path);
          final result = (await read(listing('$self$body'))).single;
          expect(result.relativePath, 'Show/01 #%2F.mkv');
          expect(result.name, '01 #%2F.mkv');
        }
      });

      test('站点根目录和含空格的多层子目录只保留源内路径', () async {
        for (final (base, dir, encodedParent, expected) in [
          ('/', '', '/', '01.mkv'),
          ('/dav/', '', '/dav/', '01.mkv'),
          (
            '/dav/',
            'Show A/第二季',
            '/dav/Show%20A/%E7%AC%AC%E4%BA%8C%E5%AD%A3/',
            'Show A/第二季/01.mkv',
          ),
        ]) {
          final parent = self.replaceFirst('/dav/Show/', encodedParent);
          final child = file.replaceFirst('/dav/Show/', encodedParent);
          final result = await read(
            listing('$parent$child'),
            root: base,
            directory: dir,
          );
          expect(result.single.relativePath, expected);
        }
      });

      test('同目录下大小写不同的文件保持独立', () async {
        final second = file.replaceFirst('01.mkv', '01.MKV');
        final result = await read(listing('$file$second'));
        expect(
          result.map((v) => v.name),
          unorderedEquals(['01.mkv', '01.MKV']),
        );
      });

      for (final path in [
        '01.mkv',
        '/dav/Show/%30%31.mkv',
        '/dav/Other/02.mkv',
        '/other/Show/02.mkv',
        '../Other/02.mkv',
        'child/02.mkv',
        'child%2F02.mkv',
        'child%5C02.mkv',
      ]) {
        test('拒绝重复或超出当前目录的清单条目 $path', () async {
          final second = file.replaceFirst('/dav/Show/01.mkv', path);
          await expectLater(
            read(listing('$self$file$second')),
            throwsA(isA<SourceAccessException>()),
          );
        });
      }

      test('拒绝重复自身、多地址和资源类型不可读的条目', () async {
        for (final body in [
          '$self$self',
          file.replaceFirst(
            '</d:href>',
            '</d:href><d:href>/dav/Show/02.mkv</d:href>',
          ),
          file
              .replaceFirst('<d:getetag/>', '<d:resourcetype/>')
              .replaceFirst('404 Not Found', '403 Forbidden'),
        ]) {
          await expectLater(
            read(listing(body)),
            throwsA(isA<SourceAccessException>()),
          );
        }
      });

      test('拒绝登录页、空信封和缺少路径的响应', () async {
        for (final body in [
          '<html><body>登录</body></html>',
          listing(''),
          listing('$self<d:response><d:propstat/></d:response>'),
        ]) {
          await expectLater(
            read(body, status: 200),
            throwsA(isA<SourceAccessException>()),
          );
        }
      });

      for (final code in [401, 403, 404, 429, 503]) {
        test('列表中任一条目返回 $code 时拒绝部分清单并保留错误分类', () async {
          final status = '<d:status>HTTP/1.1 $code Error</d:status>';
          for (final failure in [
            status,
            '<d:propstat><d:prop><d:getetag/></d:prop>$status</d:propstat>',
          ]) {
            final body = listing(
              '$self$file<d:response><d:href>/dav/Show/02.mkv</d:href>$failure</d:response>',
            );
            final kind = switch (code) {
              401 => SourceAccessProblemKind.authentication,
              403 => SourceAccessProblemKind.permission,
              429 || 503 => SourceAccessProblemKind.rateLimited,
              _ => SourceAccessProblemKind.unknown,
            };
            await expectLater(
              read(body),
              throwsA(
                predicate<Object>(
                  (error) =>
                      SourceAccessErrorClassifier.classify(
                        error,
                        MediaSourceKind.webdav,
                      ).kind ==
                      kind,
                ),
              ),
            );
          }
        });
      }

      test('自身权限错误不能伪装为空目录', () async {
        final body = listing(self.replaceFirst('200 OK', '403 Forbidden'));
        await expectLater(read(body), throwsA(isA<SourceAccessException>()));
      });
    });

    test('WebDAV 失效缓存直链回源更新并保留Range及凭据隔离', () async {
      final origin = Uri.parse('http://127.0.0.1:39861/dav/synthetic-clip.mkv');
      final cached = Uri.parse(
        'http://127.0.0.1:39862/synthetic-old?signature=fixture-old',
      );
      final renewed = Uri.parse(
        'http://127.0.0.1:39862/synthetic-new?signature=fixture-new',
      );
      const validator = '"synthetic-v1"';
      final authorization =
          'Basic ${base64Encode(utf8.encode('fixture-user:fixture-password'))}';
      final requests = <String>[];
      var originGets = 0;
      var cachedGets = 0;
      final client = MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.followRedirects, isFalse);
        expect(request.headers[HttpHeaders.rangeHeader], 'bytes=1-2');
        expect(request.headers[HttpHeaders.ifRangeHeader], validator);
        if (request.url == origin) {
          expect(
            request.headers[HttpHeaders.authorizationHeader],
            authorization,
          );
          requests.add('origin');
          final target = ++originGets == 1 ? cached : renewed;
          return http.Response(
            '',
            HttpStatus.found,
            headers: {HttpHeaders.locationHeader: target.toString()},
          );
        }
        expect(request.headers[HttpHeaders.authorizationHeader], isNull);
        if (request.url == cached) {
          requests.add('cached');
          if (++cachedGets > 1) {
            throw HttpException('合成的直链传输失败', uri: request.url);
          }
        } else if (request.url == renewed) {
          requests.add('renewed');
        } else {
          fail('合成网关收到未预期地址');
        }
        return http.Response.bytes(
          [51, 52],
          HttpStatus.partialContent,
          headers: const {
            HttpHeaders.contentRangeHeader: 'bytes 1-2/4',
            HttpHeaders.contentLengthHeader: '2',
            HttpHeaders.etagHeader: validator,
          },
        );
      });
      addTearDown(client.close);
      final gateway = WebDavSourceGateway(
        rootUri: origin.resolve('./'),
        username: 'fixture-user',
        password: 'fixture-password',
        httpClient: client,
      );
      addTearDown(gateway.close);

      Future<void> checkRange() async {
        final result = await gateway.openValidatedByteRange(
          'synthetic-clip.mkv',
          start: 1,
          endInclusive: 2,
          expectedStrongValidator: validator,
        );
        expect(result.isPartialContent, isTrue);
        expect(result.start, 1);
        expect(result.endInclusive, 2);
        expect(result.totalLength, 4);
        expect(result.strongValidator, validator);
        expect(await result.stream.expand((chunk) => chunk).toList(), [51, 52]);
      }

      await checkRange();
      expect(requests, ['origin', 'cached']);
      await checkRange();
      expect(requests, [
        'origin',
        'cached',
        'cached',
        'cached',
        'origin',
        'renewed',
      ]);
      await checkRange();
      expect(requests, [
        'origin',
        'cached',
        'cached',
        'cached',
        'origin',
        'renewed',
        'renewed',
      ]);
    });

    test('关闭真实 WebDAV 网关时终止活动流和未监听响应，拒绝新请求', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final release = Completer<void>();
      var requests = 0;
      server.listen((req) async {
        requests++;
        final res = req.response;
        res.statusCode = 206;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-65535/65536');
        res.headers.set(HttpHeaders.etagHeader, '"v1"');
        res.bufferOutput = false;
        res.add(List<int>.filled(1024, 1));
        await res.flush();
        await release.future;
        try {
          await res.close();
        } on Object {
          // 客户端主动注销时套接字可能已关闭。
        }
      });
      final gateway = WebDavSourceGateway(
        rootUri: Uri.parse('http://127.0.0.1:${server.port}/dav/'),
        requestTimeout: const Duration(seconds: 3),
      );
      try {
        final active = await gateway.openByteRange(
          'a.flac',
          start: 0,
          endInclusive: 65535,
        );
        final unopened = await gateway.openByteRange(
          'b.flac',
          start: 0,
          endInclusive: 65535,
        );
        final first = Completer<void>();
        final done = active.forEach((chunk) {
          if (!first.isCompleted) first.complete();
        });
        final checked = expectLater(
          done.timeout(const Duration(seconds: 3)),
          throwsStateError,
        );
        await first.future.timeout(const Duration(seconds: 3));
        await gateway.close().timeout(const Duration(seconds: 3));
        await checked;
        await expectLater(
          unopened.drain<void>().timeout(const Duration(seconds: 3)),
          throwsStateError,
        );
        await expectLater(
          gateway.openByteRange('c.flac', start: 0, endInclusive: 65535),
          throwsStateError,
        );
        expect(requests, 2);
      } finally {
        release.complete();
        await gateway.close();
        await server.close(force: true);
      }
    });
    test('WebDAV 预读遇到明确拒绝时不重复请求同一分片', () async {
      final ranges = <String>[];
      const size = 20 * 1024 * 1024;
      const first = RemoteWindowConfig.firstWindowBytes;
      final gateway = WebDavSourceGateway(
        rootUri: Uri.parse('http://127.0.0.1:29798/dav/'),
        httpClient: MockClient((request) async {
          ranges.add(request.headers['range']!);
          if (ranges.length > 1) return http.Response('', 403);
          return http.Response.bytes(
            Uint8List(first),
            206,
            headers: {
              'content-range': 'bytes 0-${first - 1}/$size',
              'etag': '"same-file"',
            },
          );
        }),
      );
      addTearDown(gateway.close);
      final reader = RemoteWindowReader(
        gateway: gateway,
        relativePath: 'next.mkv',
        totalLength: size,
      );
      var received = 0;
      await expectLater(
        reader
            .read(start: 0, endInclusive: first + 99)
            .forEach((chunk) => received += chunk.length),
        throwsA(isA<TerminalSourceAuthException>()),
      );
      expect(received, first);
      expect(ranges, ['bytes=0-${first - 1}', 'bytes=$first-${first + 99}']);
    });

    test('首个分片总长与媒体记录不一致时不交付字节，也不写入缓存', () async {
      final client = MockClient((request) async {
        expect(request.headers['range'], 'bytes=0-3');
        return http.Response.bytes(
          [1, 2, 3, 4],
          206,
          headers: const {'content-range': 'bytes 0-3/8', 'etag': '"version"'},
        );
      });
      final gateway = WebDavSourceGateway(
        rootUri: Uri.parse('http://127.0.0.1:29798/dav/'),
        httpClient: client,
      );
      addTearDown(gateway.close);
      final reader = RemoteWindowReader(
        gateway: gateway,
        relativePath: 'first.mkv',
        totalLength: 4,
      );
      final bytes = <int>[];
      await expectLater(
        reader.read(start: 0, endInclusive: 3).forEach(bytes.addAll),
        throwsA(isA<UpstreamRangeMismatchException>()),
      );
      expect(bytes, isEmpty);
      expect(reader.cachedBytes, 0);
      expect(reader.lockedStrongValidator, isNull);
    });

    test('真实 HTTP 上游截断后强验证器续传，错误范围或版本变化拒绝拼接', () async {
      final bytes = Uint8List.fromList(List.generate(65536, (i) => i % 251));
      for (final fault in [
        'same',
        'unknown-length',
        'length',
        'offset',
        'etag',
        'missing-etag',
        'missing-on-resume',
        'whole',
      ]) {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final requests = <({int start, String? validator})>[];
        final methods = <String>[];
        server.listen((req) async {
          methods.add(req.method);
          final res = req.response;
          final range = RegExp(
            r'^bytes=(\d+)-(\d+)$',
          ).firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '');
          if (req.method != 'GET' || range == null) {
            res.statusCode = 405;
            await res.close();
            return;
          }
          final start = int.parse(range.group(1)!);
          final end = int.parse(range.group(2)!);
          requests.add((
            start: start,
            validator: req.headers.value(HttpHeaders.ifRangeHeader),
          ));
          final initial = requests.length == 1;
          final actualStart = !initial && fault == 'offset' ? 0 : start;
          res.statusCode = !initial && fault == 'whole' ? 200 : 206;
          final total = switch (fault) {
            'unknown-length' => '*',
            'length' when !initial => '${bytes.length * 2}',
            _ => '${bytes.length}',
          };
          res.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $actualStart-$end/$total',
          );
          if (fault != 'missing-etag' &&
              (initial || fault != 'missing-on-resume')) {
            res.headers.set(
              HttpHeaders.etagHeader,
              !initial && fault == 'etag' ? '"v2"' : '"v1"',
            );
          }
          // 声明完整范围但在首段提前结束，由真实 HTTP 客户端识别截断。
          res.add(bytes.sublist(actualStart, initial ? 32768 : end + 1));
          await res.close();
        });
        final gateway = WebDavSourceGateway(
          rootUri: Uri.parse('http://127.0.0.1:${server.port}/dav/'),
          requestTimeout: const Duration(seconds: 3),
        );
        try {
          final reader = RemoteWindowReader(
            gateway: gateway,
            relativePath: 'test.flac',
            totalLength: bytes.length,
            maxRetries: 2,
          );
          final collected = <int>[];
          final future = reader
              .read(start: 0, endInclusive: bytes.length - 1)
              .forEach(collected.addAll)
              .timeout(const Duration(seconds: 8));
          if (fault == 'same' || fault == 'unknown-length') {
            await future;
            expect(collected, bytes);
            expect(requests.length, 2);
            expect(requests.last.start, 32768);
            expect(requests.last.validator, '"v1"');
            expect(reader.lockedStrongValidator, '"v1"');
          } else {
            await expectLater(
              future,
              throwsA(isA<UpstreamRangeMismatchException>()),
              reason: fault,
            );
            expect(collected, bytes.sublist(0, 32768), reason: fault);
            expect(reader.cachedBytes, 0, reason: fault);
            expect(
              requests.length,
              fault == 'missing-etag' ? 1 : 2,
              reason: fault,
            );
          }
          expect(methods.toSet(), {'GET'});
        } finally {
          await gateway.close();
          await server.close(force: true);
        }
      }
    });
    test('WebDAV 206 必须校验 Content-Range，并正确返回精确切片', () async {
      final gateway = WebDavSourceGateway(
        rootUri: Uri.parse('http://localhost:29798/dav/'),
        httpClient: MockClient((request) async {
          expect(request.headers['range'], 'bytes=10-14');
          return http.Response.bytes(
            <int>[10, 11, 12, 13, 14],
            206,
            headers: const <String, String>{'content-range': 'bytes 10-14/100'},
          );
        }),
      );
      final result = await gateway.openByteRange(
        '音频/加速世界.flac',
        start: 10,
        endInclusive: 14,
      );
      expect(await result.expand((chunk) => chunk).toList(), <int>[
        10,
        11,
        12,
        13,
        14,
      ]);
      await gateway.close();
    });

    test('WebDAV 不得把忽略 Range 的 200 完整响应透传为非零区间', () async {
      final gateway = WebDavSourceGateway(
        rootUri: Uri.parse('http://localhost:29798/dav/'),
        httpClient: MockClient((_) async => http.Response('whole file', 200)),
      );
      await expectLater(
        gateway.openByteRange('test.flac', start: 128, endInclusive: 255),
        throwsA(isA<UpstreamRangeMismatchException>()),
      );
      await gateway.close();
    });

    test('WebDAV 206 偏移错误与提前 EOF 都必须报错', () async {
      final wrongRange = WebDavSourceGateway(
        rootUri: Uri.parse('http://localhost:29798/dav/'),
        httpClient: MockClient(
          (_) async => http.Response.bytes(
            <int>[1, 2, 3, 4],
            206,
            headers: const <String, String>{'content-range': 'bytes 0-3/100'},
          ),
        ),
      );
      await expectLater(
        wrongRange.openByteRange('test.flac', start: 20, endInclusive: 23),
        throwsA(isA<UpstreamRangeMismatchException>()),
      );
      await wrongRange.close();

      final truncated = WebDavSourceGateway(
        rootUri: Uri.parse('http://localhost:29798/dav/'),
        httpClient: MockClient(
          (_) async => http.Response.bytes(
            <int>[1, 2],
            206,
            headers: const <String, String>{'content-range': 'bytes 20-23/100'},
          ),
        ),
      );
      final data = await truncated.openByteRange(
        'test.flac',
        start: 20,
        endInclusive: 23,
      );
      await expectLater(
        data.expand((chunk) => chunk).toList(),
        throwsA(isA<HttpException>()),
      );
      await truncated.close();
    });
  });
}

class _CountingMockClient extends MockClient {
  _CountingMockClient({
    required Future<http.Response> Function(http.Request request) onRequest,
    required this.onClose,
  }) : super(onRequest);

  final void Function() onClose;

  @override
  void close() {
    onClose();
    super.close();
  }
}
