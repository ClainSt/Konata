import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/playback_test_fixtures.dart';

void main() {
  group('AssUueFontDecoder 编解码与 SFNT 字形实证', () {
    test('任意余数长度字体字节流经 UUE 编解码后精确无损还原且无零填充', () {
      final ttfBytes = PlaybackTestFixtures.generateMinimalDualGlyphTtf(
        familyName: 'KonataTestSubset',
        includeCjk: true,
      );
      expect(AssUueFontDecoder.isValidFontMagic(ttfBytes), isTrue);
      expect(AssUueFontDecoder.fontBytesContainCodePoint(ttfBytes), isTrue);

      for (final extraLen in const [0, 1, 2]) {
        final sample = Uint8List.fromList([...ttfBytes, for (var i = 0; i < extraLen; i++) 0xA0 + i]);
        final encoded = AssUueFontDecoder.encode(sample);
        final decoded = AssUueFontDecoder.decode(encoded);
        expect(decoded.length, sample.length);
        expect(decoded, equals(sample));
      }
    });

    test('从 ASS [Fonts] 段落精准提取多字体与过滤损坏头部字体', () {
      final ttfA = PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'KonataFontA', includeCjk: true);
      final ttfLatinOnly = PlaybackTestFixtures.generateMinimalDualGlyphTtf(
        familyName: 'KonataLatinOnly',
        includeCjk: false,
      );
      final assText =
          '''
[Script Info]
ScriptType: v4.00+

[Fonts]
fontname: KonataFontA_0.ttf
${AssUueFontDecoder.encode(ttfA)}
fontname: KonataLatinOnly_0.ttf
${AssUueFontDecoder.encode(ttfLatinOnly)}

[Events]
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,测试字幕
''';
      final extracted = AssUueFontDecoder.extractEmbeddedFonts(assText);
      expect(extracted.length, 2);
      expect(extracted[0].fontName, 'KonataFontA_0.ttf');
      expect(extracted[0].bytes, equals(ttfA));
      expect(AssUueFontDecoder.fontBytesContainCodePoint(extracted[0].bytes), isTrue);
      expect(AssUueFontDecoder.fontBytesContainCodePoint(extracted[1].bytes), isFalse);
    });
  });

  group('SubtitleFontPoolManager 原位零拷贝、哈希池热租约与 CJK 兜底字体修复', () {
    late Directory tempRoot;
    late PortableStorageRootService storageRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('konata_font_pool_');
      storageRoot = PortableStorageRootService(overrideRootPath: tempRoot.path);
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('本地视频同级或上级 Fonts 目录原位 0 字节直挂且不创建哈希池目录', () async {
      final albumDir = Directory(p.join(tempRoot.path, 'Media', 'Episode01'))..createSync(recursive: true);
      final siblingFontsDir = Directory(p.join(albumDir.path, 'Fonts'))..createSync(recursive: true);
      final validFont = File(p.join(siblingFontsDir.path, 'MainSub.ttf'));
      validFont.writeAsBytesSync(PlaybackTestFixtures.generateMinimalDualGlyphTtf());
      final videoFile = File(p.join(albumDir.path, '01.mkv'))..writeAsBytesSync(const [0, 1, 2, 3]);

      final pool = SubtitleFontPoolManager(storageRoot: storageRoot);
      final resolved = await pool.resolveInPlaceSiblingFontsDir(videoFile.path);
      expect(resolved, isNotNull);
      expect(resolved!.kind, FontSetResolutionKind.inPlaceSiblingDirectory);
      expect(p.canonicalize(resolved.directoryPath), p.canonicalize(siblingFontsDir.path));
      expect(resolved.fontCount, 1);

      await validFont.copy(p.join(siblingFontsDir.path, 'Second.ttf'));
      final fast = await pool.resolveInPlaceSiblingFontsDir(videoFile.path, firstValidOnly: true);
      expect(fast?.directoryPath, resolved.directoryPath);
      expect(fast?.fontCount, 1);
      expect((await pool.resolveInPlaceSiblingFontsDir(videoFile.path))?.fontCount, 2);

      final cacheRoot = await storageRoot.resolveCacheRootPath();
      final poolDir = Directory(p.join(cacheRoot, StoragePathNames.fontPoolSubdir));
      expect(poolDir.existsSync(), isFalse);
    });

    test('远程散装大字体后台计算哈希，忽略无效字体，异序重传复用原有租约', () async {
      final pool = SubtitleFontPoolManager(storageRoot: storageRoot);
      final small = PlaybackTestFixtures.generateMinimalDualGlyphTtf();
      final large = Uint8List(96 * 1024)..setAll(0, small);
      final first = await pool.ingestRemoteFontFiles({
        'large.ttf': large,
        'bad.ttf': Uint8List(12),
        'extra.ttf': small,
      });
      expect(first.fontCount, 2);
      expect(await File(p.join(first.directoryPath, 'large.ttf')).readAsBytes(), equals(large));
      final next = await pool.ingestRemoteFontFiles({'extra.ttf': small, 'large.ttf': large});
      expect(next.setHash, first.setHash);
      expect(next.reusedFromLease, isTrue);
    });

    test('Fonts.zip 拦截 Zip-Slip、支持后台 Isolate 解压复用并严格执行 3 集合 LRU 驱逐', () async {
      final pool = SubtitleFontPoolManager(storageRoot: storageRoot, maxHotSetLeases: 3);

      final maliciousZip = PlaybackTestFixtures.buildMinimalZip({
        '../../evil.ttf': PlaybackTestFixtures.generateMinimalDualGlyphTtf(),
      });
      await expectLater(pool.ingestFontZipBytes(maliciousZip), throwsA(isA<FormatException>()));

      final ttfA = PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'PackA');
      final paddedA = Uint8List.fromList([...ttfA, ...List<int>.filled(70 * 1024, 0)]);
      final largeZip = PlaybackTestFixtures.buildMinimalZip({'sub/PackA.ttf': paddedA});
      final first = await pool.ingestFontZipBytes(largeZip);
      expect(first.kind, FontSetResolutionKind.hashedPoolLease);
      expect(first.reusedFromLease, isFalse);
      expect(first.fontCount, 1);

      final reused = await pool.ingestFontZipBytes(largeZip);
      expect(reused.setHash, first.setHash);
      expect(reused.reusedFromLease, isTrue);

      for (final name in const ['PackB', 'PackC', 'PackD']) {
        final smallZip = PlaybackTestFixtures.buildMinimalZip({
          '$name.ttf': PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: name),
        }, deflate: true);
        await pool.ingestFontZipBytes(smallZip);
      }

      expect(pool.activeLeaseHashes.length, 3);
      expect(pool.activeLeaseHashes, isNot(contains(first.setHash)));
      expect(Directory(first.directoryPath).existsSync(), isFalse);
    });

    test('实证筛选真实含中文 cmap 字形系统字体并自动修复 Android 损坏 subfont.ttf', () async {
      final systemFontsDir = Directory(p.join(tempRoot.path, 'system_fonts'))..createSync(recursive: true);

      File(
        p.join(systemFontsDir.path, 'NotoSansLatin-Regular.ttf'),
      ).writeAsBytesSync(PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'NotoLatin', includeCjk: false));
      File(
        p.join(systemFontsDir.path, 'NotoColorEmoji.ttf'),
      ).writeAsBytesSync(PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'Emoji', includeCjk: true));
      File(p.join(systemFontsDir.path, 'CorruptCJK.ttf')).writeAsBytesSync(utf8.encode('not-a-valid-sfnt-font'));
      final realCjkFont = File(p.join(systemFontsDir.path, 'NotoSansCJKsc-Regular.ttf'))
        ..writeAsBytesSync(
          PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'NotoSansCJK', includeCjk: true),
        );

      final verified = await SubtitleFontPoolManager.discoverVerifiedSystemCjkFonts(
        searchRootsOverride: [systemFontsDir],
      );
      expect(verified.map((f) => p.basename(f.path)).toList(), ['NotoSansCJKsc-Regular.ttf']);

      final mpvDir = Directory(p.join(tempRoot.path, 'mpv_android'))..createSync(recursive: true);
      final preFontsDir = Directory(p.join(mpvDir.path, 'fonts'))..createSync(recursive: true);
      final brokenStale = File(p.join(preFontsDir.path, 'stale_broken.ttf'))..writeAsBytesSync(const [1, 2, 3, 4]);
      final badSubfont = File(p.join(mpvDir.path, 'subfont.ttf'))
        ..writeAsBytesSync(
          PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'BrokenLatinSubfont', includeCjk: false),
        );

      await AndroidCjkFontHelper.preparePortableCjkFontSymlinks(
        mpvDir,
        isAndroidOverride: false,
        systemFontRootsOverride: [systemFontsDir],
      );
      expect(brokenStale.existsSync(), isTrue);

      await AndroidCjkFontHelper.preparePortableCjkFontSymlinks(
        mpvDir,
        isAndroidOverride: true,
        systemFontRootsOverride: [systemFontsDir],
      );
      expect(brokenStale.existsSync(), isFalse);
      expect(badSubfont.existsSync(), isTrue);
      expect(AssUueFontDecoder.fontBytesContainCodePoint(badSubfont.readAsBytesSync()), isTrue);
      expect(File(p.join(preFontsDir.path, p.basename(realCjkFont.path))).existsSync(), isTrue);

      final emptySystemFonts = Directory(p.join(tempRoot.path, 'empty_fonts'))..createSync(recursive: true);
      final fallbackMpvDir = Directory(p.join(tempRoot.path, 'mpv_asset_fallback'))..createSync(recursive: true);
      final fallbackBytes = Uint8List.fromList([
        ...PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'BundledCJK', includeCjk: true),
        ...List<int>.filled(2048, 0),
      ]);
      await AndroidCjkFontHelper.preparePortableCjkFontSymlinks(
        fallbackMpvDir,
        isAndroidOverride: true,
        systemFontRootsOverride: [emptySystemFonts],
        assetLoaderOverride: (assetKey) async {
          expect(assetKey, 'assets/fonts/KonataNotoCJK-VF.ttf');
          return ByteData.sublistView(fallbackBytes);
        },
      );
      final assetSubfont = File(p.join(fallbackMpvDir.path, 'subfont.ttf'));
      expect(assetSubfont.existsSync(), isTrue);
      expect(assetSubfont.readAsBytesSync().length, fallbackBytes.length);
    });
  });

  group('FontInAssCloudClient 与 CloudSubsetCoordinator 安全隔离测试', () {
    late Directory tempRoot;
    late PortableStorageRootService storageRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('konata_cloud_subset_');
      storageRoot = PortableStorageRootService(overrideRootPath: tempRoot.path);
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('逐 Origin 授权隔离、防重定向、禁用 X-Filename、防语义篡改与原子缓存命中', () async {
      const originalAss = '''
[Script Info]
ScriptType: v4.00+

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Noto Sans CJK SC,48,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,{\\an8\\pos(640,120)}第一行字幕
''';
      final validTtf = PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'SubsetAlias', extraHan: '第一行字幕');
      final validSubsetAss =
          '''
[Script Info]
ScriptType: v4.00+

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,SubsetAlias_0,48,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

[Fonts]
fontname: SubsetAlias_0.ttf
${AssUueFontDecoder.encode(validTtf)}

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,{\\an8\\pos(640,120)}第一行字幕
''';

      var requestCount = 0;
      String? mode = 'ok';
      HttpHeaders? lastHeaders;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        requestCount++;
        lastHeaders = req.headers;
        await req.drain<void>();
        if (mode == 'redirect') {
          req.response
            ..statusCode = HttpStatus.temporaryRedirect
            ..headers.set(HttpHeaders.locationHeader, 'https://evil.example/leak');
          await req.response.close();
          return;
        }
        if (mode == 'tamper_text') {
          req.response
            ..statusCode = HttpStatus.ok
            ..write(validSubsetAss.replaceAll('第一行字幕', '被恶意篡改的字幕'));
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..write(validSubsetAss);
        await req.response.close();
      });

      final endpoint = Uri.parse('http://127.0.0.1:${server.port}/api/subset');
      final otherPortEndpoint = Uri.parse('http://127.0.0.1:${server.port + 1}/api/subset');
      final persistedKeys = <String>[];
      final authStore = CloudSubsetAuthorizationStore(
        onLoad: () async => persistedKeys,
        onPersist: (keys) async {
          persistedKeys
            ..clear()
            ..addAll(keys);
        },
      );
      await authStore.ensureHydrated();
      final client = FontInAssCloudClient(authorizationStore: authStore, storageRoot: storageRoot);
      addTearDown(client.disposeSessionCache);

      await expectLater(
        client.requestSubset(endpointUri: endpoint, originalAssContent: originalAss),
        throwsA(isA<CloudSubsetUnauthorizedException>()),
      );
      expect(requestCount, 0);

      authStore.grant(endpoint);
      await authStore.flushPendingPersistence();
      expect(persistedKeys, ['http://127.0.0.1:${server.port}']);

      await expectLater(
        client.requestSubset(endpointUri: otherPortEndpoint, originalAssContent: originalAss),
        throwsA(isA<CloudSubsetUnauthorizedException>()),
      );

      mode = 'redirect';
      await expectLater(
        client.requestSubset(endpointUri: endpoint, originalAssContent: originalAss),
        throwsA(isA<CloudSubsetRedirectBlockedException>()),
      );
      expect(requestCount, 1);

      mode = 'tamper_text';
      await expectLater(
        client.requestSubset(endpointUri: endpoint, originalAssContent: originalAss),
        throwsA(isA<CloudSubsetSemanticRejectedException>()),
      );
      expect(requestCount, 2);

      mode = 'ok';
      final first = await client.requestSubset(endpointUri: endpoint, originalAssContent: originalAss);
      expect(requestCount, 3);
      expect(first.fromLocalCache, isFalse);
      expect(first.verification.isValid, isTrue);
      expect(File(first.cachedFilePath).existsSync(), isTrue);
      expect(lastHeaders?.value('X-Filename'), isNull);
      expect(lastHeaders?.value('X-Font-Name-Mode'), 'alias');
      expect(lastHeaders?.value('X-Fonts-Check'), '0');

      final cached = await client.requestSubset(endpointUri: endpoint, originalAssContent: originalAss);
      expect(cached.fromLocalCache, isTrue);
      expect(cached.cachedFilePath, first.cachedFilePath);
      expect(requestCount, 3);
      // 读取已验证缓存期间意图失效，同样不得向播放器返回结果。
      var checks = 0;
      await expectLater(
        client.requestSubset(endpointUri: endpoint, originalAssContent: originalAss, isTaskAlive: () => ++checks == 1),
        throwsA(isA<CloudSubsetCancelledException>()),
      );
      expect(requestCount, 3);
    });

    const subtitle = '[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,测试\n';

    FontInAssCloudClient newClient(Uri endpoint, {int limit = 512}) {
      final client = FontInAssCloudClient(
        authorizationStore: CloudSubsetAuthorizationStore()..grant(endpoint),
        storageRoot: storageRoot,
        maxResponseBytes: limit,
      );
      addTearDown(client.disposeSessionCache);
      return client;
    }

    Future<Uri> serve(FutureOr<void> Function() onRequest, {String response = subtitle}) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        await onRequest();
        req.response.add(utf8.encode(response));
        await req.response.close();
      });
      return Uri.parse('http://127.0.0.1:${server.port}/subset?a=1');
    }

    test('持续零星返回数据不会重置整次子集化请求的时限', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        final resp = req.response..bufferOutput = false;
        try {
          for (var i = 0; i < 12; i++) {
            resp.write(' ');
            await resp.flush();
            await Future<void>.delayed(const Duration(milliseconds: 35));
          }
          resp.write(subtitle);
          await resp.close();
        } on IOException {
          // 客户端在达到总时限时主动关闭。
        }
      });
      final endpoint = Uri.parse('http://127.0.0.1:${server.port}/subset');
      final client = FontInAssCloudClient(
        authorizationStore: CloudSubsetAuthorizationStore()..grant(endpoint),
        storageRoot: storageRoot,
        requestTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(client.disposeSessionCache);
      await expectLater(
        client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle),
        throwsA(isA<TimeoutException>()),
      );
      expect(await client.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle), isNull);
    });

    test('缓存目录写入失败时仍交付已通过校验的字幕，不伪报缓存命中', () async {
      final endpoint = await serve(() {});
      final client = newClient(endpoint);
      final first = await client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      await File(first.cachedFilePath).delete();
      await Directory(first.cachedFilePath).create();
      final result = await client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      expect(result.verification.isValid, isTrue);
      expect(result.subsettedAssContent, subtitle);
      expect(result.cachedFilePath, isEmpty);
      expect(result.fromLocalCache, isFalse);
      expect(await client.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle), isNull);
    });

    test('播放请求拒绝无字体回显，重试仍能请求服务', () async {
      var count = 0;
      final endpoint = await serve(() {
        count++;
      });
      final client = newClient(endpoint);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle, requireEmbeddedFonts: true),
          throwsA(isA<CloudSubsetSemanticRejectedException>()),
        );
        expect(await client.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle), isNull);
      }
      expect(count, 2);
    });

    test('只读命中不联网，端点路径、查询参数、原文和授权必须匹配，损坏后可重新生成', () async {
      var requests = 0;
      final endpoint = await serve(() {
        requests++;
      });
      final client = newClient(endpoint);
      Future<CloudSubsetResult?> read([Uri? uri, String? text]) =>
          client.readCachedSubset(endpointUri: uri ?? endpoint, originalAssContent: text ?? subtitle);
      expect(await read(), isNull);
      final result = await client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      final cached = await read();
      expect(cached!.fromLocalCache, isTrue);
      expect(cached.verification.verifiedEventCount, 1);
      expect(cached.cachedFilePath, result.cachedFilePath);
      expect(await read(endpoint.replace(path: '/other')), isNull);
      expect(await read(endpoint.replace(query: 'a=2')), isNull);
      expect(await read(endpoint, '$subtitle\n'), isNull);
      client.authorizationStore.revoke(endpoint);
      expect(await read(), isNull);
      client.authorizationStore.grant(endpoint);
      final file = File(result.cachedFilePath);
      for (final damage in [
        utf8.encode('$subtitle\n;非本次写入'),
        [0xff],
        List.filled(513, 65),
        <int>[],
      ]) {
        await file.writeAsBytes(damage);
        expect(await read(), isNull);
      }
      expect(requests, 1);
      final repaired = await client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      expect(repaired.fromLocalCache, isFalse);
      expect((await read())!.subsettedAssContent, subtitle);
      expect(requests, 2);
    });

    test('大字幕经后台校验后复用原始字节，命中时仍拦截篡改与撤权', () async {
      final original = '${';原始字幕\n' * 16000}$subtitle';
      final response = '${';子集字幕\n' * 20000}$subtitle';
      var requests = 0;
      final endpoint = await serve(() {
        requests++;
      }, response: response);
      final client = newClient(endpoint, limit: 1024 * 1024);
      final result = await client.requestSubset(endpointUri: endpoint, originalAssContent: original);
      final file = File(result.cachedFilePath);
      expect(await file.readAsString(), response);
      Future<CloudSubsetResult?> read() => client.readCachedSubset(endpointUri: endpoint, originalAssContent: original);
      final cached = await read();
      expect(cached!.verification.verifiedEventCount, 1);
      expect(cached.subsettedAssContent, response);
      expect(cached.sourceSha1, result.sourceSha1);
      final pending = read();
      client.authorizationStore.revoke(endpoint);
      expect(await pending, isNull);
      client.authorizationStore.grant(endpoint);
      await file.writeAsString(response.replaceFirst('子集字幕', '非法改动'));
      expect(await read(), isNull);
      expect(requests, 1);
      await expectLater(
        client.requestSubset(endpointUri: endpoint, originalAssContent: original.replaceFirst('测试', '不同内容')),
        throwsA(isA<CloudSubsetSemanticRejectedException>()),
      );
      expect(requests, 2);
    });

    test('同一进程的并行实例相互隔离，退出只清本实例，重新启动不复用旧结果', () async {
      final endpoint = await serve(() {});
      final a = newClient(endpoint);
      final b = newClient(endpoint);
      await Future.wait([a.initializeSessionCache(), a.initializeSessionCache()]);
      final first = await a.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      expect(await b.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle), isNull);
      final second = await b.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      expect(File(first.cachedFilePath).existsSync(), isTrue);
      expect(first.cachedFilePath, isNot(second.cachedFilePath));
      await Future.wait([a.disposeSessionCache(), a.disposeSessionCache()]);
      expect(File(first.cachedFilePath).parent.existsSync(), isFalse);
      expect(await a.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle), isNull);
      expect((await b.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle))!.fromLocalCache, isTrue);
      await b.disposeSessionCache();
      expect(File(second.cachedFilePath).parent.existsSync(), isFalse);
    });

    test('启动回收旧格式与崩溃遗留，只清理可确认归属的普通文件，不跟随目录链接', () async {
      final base = Directory(p.join(await storageRoot.resolveCacheRootPath(), 'cloud_subset'))
        ..createSync(recursive: true);
      final old = '${'a' * 12}_${'b' * 40}.ass';
      final current = '${'a' * 64}.ass';
      final dir = Directory(p.join(base.path, 'fontinass-stale001'))..createSync();
      File(p.join(dir.path, '.konata-fontinass.lock')).writeAsBytesSync([1]);
      final other = Directory(p.join(tempRoot.path, 'other'))..createSync();
      File(p.join(other.path, '.konata-fontinass.lock')).writeAsBytesSync([1]);
      await Link(p.join(base.path, 'fontinass-linked01')).create(other.path);
      final remove = [
        File(p.join(base.path, old)),
        File(p.join(base.path, '$old.part.123')),
        File(p.join(dir.path, current)),
        File(p.join(dir.path, '$current.part.456')),
        File(p.join(dir.path, '$current.bak.789_0')),
      ];
      final keep = [
        File(p.join(base.path, '$old.copy')),
        File(p.join(base.path, current)),
        File(p.join(dir.path, '个人字幕.ass')),
        File(p.join(other.path, current)),
      ];
      for (final file in [...remove, ...keep]) {
        await file.writeAsString(subtitle);
      }
      final client = newClient(Uri.parse('https://example.invalid'));
      await client.initializeSessionCache();
      await client.disposeSessionCache();
      expect(remove.where((file) => file.existsSync()), isEmpty);
      expect(keep.where((file) => file.readAsStringSync() == subtitle), hasLength(keep.length));
    });

    test('缓存根目录为链接时拒绝访问，恢复普通目录后可重试初始化', () async {
      final endpoint = await serve(() {});
      final client = newClient(endpoint);
      final cache = Directory(await storageRoot.resolveCacheRootPath())..createSync(recursive: true);
      final foreign = Directory(p.join(tempRoot.path, 'foreign'))..createSync();
      final other = File(p.join(foreign.path, '${'a' * 12}_${'b' * 40}.ass'))..writeAsStringSync(subtitle);
      final link = Link(p.join(cache.path, 'cloud_subset'));
      await link.create(foreign.path);
      expect(await client.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle), isNull);
      expect(foreign.listSync().single.path, other.path);
      await link.delete();
      final file = await client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      expect(File(file.cachedFilePath).existsSync(), isTrue);
      await client.disposeSessionCache();
      expect(other.readAsStringSync(), subtitle);
    });

    test('清理时旧请求尚未返回，新会话不会收到迟到结果', () async {
      final arrived = Completer<void>();
      final release = Completer<void>();
      final endpoint = await serve(() {
        arrived.complete();
        return release.future;
      });
      final client = newClient(endpoint);
      final pending = client.requestSubset(endpointUri: endpoint, originalAssContent: subtitle);
      await arrived.future;
      await client.disposeSessionCache();
      await client.initializeSessionCache();
      release.complete();
      await expectLater(pending, throwsA(isA<CloudSubsetCancelledException>()));
      expect(await client.readCachedSubset(endpointUri: endpoint, originalAssContent: subtitle), isNull);
      await client.disposeSessionCache();
      final base = Directory(p.join(await storageRoot.resolveCacheRootPath(), 'cloud_subset'));
      expect(base.listSync(), isEmpty);
    });

    test('在途撤权通过 CloudSubsetCoordinator 即时中止连接且不误杀其余三域任务', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final arrived = Completer<void>();
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        if (!arrived.isCompleted) {
          arrived.complete();
        }
        // 故意挂起响应以模拟慢速云端连接，等待撤权即时断开。
      });

      final engine = UnifiedPlaybackEngine();
      final rawSubToken = engine.acquireTaskToken(PlaybackTaskDomain.rawSubtitleFetch);
      final lyricToken = engine.acquireTaskToken(PlaybackTaskDomain.lyricLookup);
      final colorToken = engine.acquireTaskToken(PlaybackTaskDomain.artworkColor);

      final authStore = CloudSubsetAuthorizationStore();
      final client = FontInAssCloudClient(
        authorizationStore: authStore,
        storageRoot: storageRoot,
        requestTimeout: const Duration(seconds: 5),
      );
      final coordinator = CloudSubsetCoordinator(playbackEngine: engine, cloudClient: client);
      addTearDown(client.disposeSessionCache);

      final endpoint = Uri.parse('http://127.0.0.1:${server.port}/api/subset');
      coordinator.authorizeOrigin(endpoint);

      final future = coordinator.runCloudSubset(
        endpointUri: endpoint,
        originalAssContent: '[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,测试\n',
      );
      await arrived.future;

      coordinator.revokeOriginAndCancel(endpoint);
      await expectLater(future, throwsA(isA<CloudSubsetCancelledException>()));

      expect(engine.isTaskAlive(rawSubToken), isTrue);
      expect(engine.isTaskAlive(lyricToken), isTrue);
      expect(engine.isTaskAlive(colorToken), isTrue);
      expect(authStore.isAuthorized(endpoint), isFalse);
    });
  });
}
