import 'dart:async';
import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

final class _Directory extends LocalSourceGateway {
  _Directory(String path, this.entries) : super(rootPath: path);
  final Future<List<RemoteEntry>> entries;
  int reads = 0;
  int closes = 0;

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) {
    expect(relativePath, isEmpty);
    reads++;
    return entries;
  }

  @override
  Future<void> close() async {
    closes++;
  }
}

// 等待第二次装载命令交给播放器，避免把回调误发给上一条播放记录。
Future<String> _replacementTarget(FakeLibMpvClient client) async {
  final started = Stopwatch()..start();
  final loads = client.commands.where((c) => c.first == 'loadfile');
  while (loads.length < 2 && started.elapsed < const Duration(seconds: 3)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(loads.length, 2);
  return loads.last[1];
}

void main() {
  test('通过真实流网桥复现远端原件缺失，核对并按原断点读取副本', () async {
    final (:harness, :seeded) = await seedVideoTest();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const folder = '动画 (2026)';
    const primary = '作品 04.mkv';
    const copy = '作品 04 (1).mkv';
    final href = '/dav/${Uri.encodeComponent(folder)}/${Uri.encodeComponent(copy)}';
    final visits = <String>[];
    server.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      final path = request.uri.pathSegments.join('/');
      visits.add('${request.method} $path');
      if (request.method == 'PROPFIND') {
        response.statusCode = 207;
        response.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
        response.write(
          '<multistatus xmlns="DAV:"><response><href>$href</href><propstat><prop>'
          '<resourcetype/><getcontentlength>4</getcontentlength>'
          '</prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>',
        );
      } else if (path == 'dav/$folder/$copy') {
        response.statusCode = 206;
        response.headers.set('content-range', 'bytes 0-3/4');
        response.contentLength = 4;
        response.add([1, 2, 3, 4]);
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });
    final bridge = LocalStreamBridge(storageRoot: harness.storageRoot);
    addTearDown(bridge.close);
    final root = Uri.parse('http://127.0.0.1:${server.port}/dav/');
    harness.gatewayFactory.build = (_) => WebDavSourceGateway(rootUri: root);
    final database = harness.databases.library;
    const sourceId = SourceId.trusted('remote');
    database.mediaSources.upsert(
      MediaSourceRecord(id: sourceId, kind: MediaSourceKind.webdav, label: '本机测试', location: root.toString()),
    );
    for (final name in [primary, copy]) {
      database.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId.trusted(name),
          workId: seeded.work.id,
          episodeId: seeded.ep1.id,
          sourceId: sourceId,
          relativePath: '$folder/$name',
          fileName: name,
          fileSize: 4,
        ),
      );
    }
    final controller = harness.createController(
      playbackBridge: bridge,
      libMpvClientFactory: FakeLibMpvClient.new,
      enablePeriodicTimers: false,
    );
    await controller.initialize(
      VideoLaunchRequest(
        workId: seeded.work.id,
        variantId: const VariantId.trusted(primary),
        initialPositionSeconds: 59,
      ),
    );
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    client.emitEvent(const MpvStartFileEvent(1));
    final reader = HttpClient();
    addTearDown(() => reader.close(force: true));
    Future<HttpClientResponse> read(String target) async {
      final req = await reader.getUrl(Uri.parse(target));
      req.headers.set('range', 'bytes=0-3');
      return req.close();
    }

    final original = await read(client.commands.singleWhere((c) => c.first == 'loadfile')[1]);
    await original.drain<void>();
    expect(original.statusCode, 404);
    expect(bridge.lastErrorKind(token: harness.engine.mainStreamLease!.leaseToken), SourceAccessProblemKind.path);
    final beforeRetry = visits.length;
    client.emitEvent(const MpvEndFileEvent(reason: 4, errorCode: -13, playlistEntryId: 1));
    final replacement = await read(await _replacementTarget(client));
    expect(replacement.statusCode, 206);
    expect(await replacement.expand((chunk) => chunk).toList(), [1, 2, 3, 4]);
    expect(client.getPropertyString('start'), '+59');
    expect(controller.state.currentVariant.id, const VariantId.trusted(copy));
    expect(controller.state.errorMessage, isNull);
    // 测试环境还会提前读取字幕目录。核对失败发生后确实重新查过同级目录，并只加载一次副本。
    final retry = visits.skip(beforeRetry);
    expect(retry, contains('PROPFIND dav/$folder/'));
    expect(retry.where((v) => v.startsWith('GET')), ['GET dav/$folder/$copy']);
  });

  for (final mode in [
    '原件失联',
    '副本失联',
    '本地路径失联',
    '大小不符',
    '原件仍在',
    '权限不足',
    '手动绑定',
    '跨集',
    '核对时手动切集',
    '核对时锁定',
    '核对时关闭',
    '首帧之后',
  ]) {
    test('同集副本播放保护 · $mode', () async {
      final (:harness, :seeded) = await seedVideoTest();
      final video = seeded.v1;
      MediaVariantRecord duplicate({bool locked = false}) => MediaVariantRecord(
        id: const VariantId.trusted('copy'),
        workId: video.workId,
        episodeId: mode == '跨集' ? seeded.ep2.id : video.episodeId,
        sourceId: video.sourceId,
        relativePath: '01 (1).mkv',
        fileName: '01 (1).mkv',
        fileSize: video.fileSize,
        mappingLocked: locked,
      );
      final copy = duplicate(locked: mode == '手动绑定');
      final from = mode == '副本失联' ? copy : video;
      final to = mode == '副本失联' ? video : copy;
      final variants = harness.databases.library.mediaVariants;
      variants.upsert(copy);
      final contents = Completer<List<RemoteEntry>>();
      final source = _Directory(harness.tempDir.path, contents.future);
      harness.gatewayFactory.build = (_) => source;
      final controller = harness.createController(
        libMpvClientFactory: FakeLibMpvClient.new,
        enablePeriodicTimers: false,
      );
      await controller.initialize(
        VideoLaunchRequest(workId: video.workId, variantId: from.id, initialPositionSeconds: 47, initialPlaying: false),
      );
      final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
      client.emitEvent(const MpvStartFileEvent(1));
      if (mode == '首帧之后') {
        client.emitEvent(const MpvFileLoadedEvent());
        client.emitEvent(const MpvPlaybackRestartEvent());
        await Future<void>.delayed(Duration.zero);
        expect(controller.state.hasFirstFrame, isTrue);
      }
      expect(source.reads, 0);
      void fail(int id) {
        if (mode != '本地路径失联') {
          harness.engine.bindMainStreamLease('active');
          harness.streamBridge.errorsByToken['active'] = mode == '权限不足'
              ? SourceAccessProblemKind.permission
              : SourceAccessProblemKind.path;
        }
        client.emitEvent(MpvEndFileEvent(reason: 4, errorCode: -13, playlistEntryId: id));
      }

      fail(1);
      await Future<void>.delayed(Duration.zero);
      if (mode == '核对时手动切集') await controller.switchEpisode(seeded.ep2);
      if (mode == '核对时锁定') variants.upsert(duplicate(locked: true));
      if (mode == '核对时关闭') await controller.closeSession();
      contents.complete([
        RemoteEntry(
          name: to.fileName,
          relativePath: to.relativePath,
          isDirectory: false,
          size: to.fileSize + (mode == '大小不符' ? 1 : 0),
        ),
        if (mode == '原件仍在')
          RemoteEntry(name: from.fileName, relativePath: from.relativePath, isDirectory: false, size: from.fileSize),
      ]);
      await Future<void>.delayed(Duration.zero);
      final shouldRead = !['手动绑定', '跨集', '权限不足', '首帧之后'].contains(mode);
      expect(source.reads, shouldRead ? 1 : 0);
      expect(source.closes, source.reads);
      if (['原件失联', '副本失联', '本地路径失联'].contains(mode)) {
        expect(await _replacementTarget(client), endsWith(to.relativePath));
        expect(controller.state.errorMessage, isNull);
        expect(controller.state.currentVariant.id, to.id);
        expect(controller.state.currentEpisode.id, seeded.ep1.id);
        expect(client.getPropertyString('start'), '+47');
        expect(client.getPropertyFlag('pause'), isTrue);
        expect(harness.databases.userState.playbackRecords.findLatestByEpisode(seeded.ep1.id), isNull);
        client.emitEvent(const MpvStartFileEvent(2));
        fail(2);
        await Future<void>.delayed(Duration.zero);
        expect(source.reads, 1);
        expect(controller.state.errorMessage, isNotNull);
      } else if (mode == '核对时手动切集') {
        expect(controller.state.currentVariant.id, seeded.v2.id);
      } else if (mode != '核对时关闭') {
        expect(controller.state.currentVariant.id, from.id);
        expect(controller.state.errorMessage, isNotNull);
      }
      for (final record in [video, copy]) {
        expect(variants.findById(record.id)?.relativePath, record.relativePath);
      }
    });
  }
}
