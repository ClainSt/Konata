import 'dart:async';
import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

import '../support/playback_test_fixtures.dart';

class _Gateway
    implements
        MediaSourceGateway,
        ByteRangeReadableGateway,
        PlaybackConnectionWarmupGateway {
  final warmupStarted = Completer<void>();
  final warmupRelease = Completer<void>();
  bool closed = false;

  @override
  Future<void> warmupPlayback(String relativePath) async {
    if (!warmupStarted.isCompleted) warmupStarted.complete();
    await warmupRelease.future;
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async =>
      const [];
  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async => null;
  @override
  Future<String?> testConnection() async => null;
  @override
  Future<int?> probeFileLength(String relativePath) async => 100;
  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async => const Stream.empty();
  @override
  Future<void> close() async {
    closed = true;
  }
}

class _Factory implements MediaSourceGatewayFactoryPort {
  _Factory(this.gateway);
  final _Gateway gateway;
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async => gateway;
}

void main() {
  for (final kind in [
    MediaSourceKind.webdav,
    MediaSourceKind.smb,
    MediaSourceKind.cloudDrive,
  ]) {
    test('启动媒体准备与原生初始化并行，$kind', () async {
      final root = await Directory.systemTemp.createTemp('konata-startup-');
      addTearDown(() => root.delete(recursive: true));
      final client = FakeLibMpvClient();
      final gateway = _Gateway();
      final bridge = FakeLocalStreamBridge();
      final nativeStarted = Completer<void>();
      final nativeRelease = Completer<void>();
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        streamBridge: bridge,
        gatewayFactory: _Factory(gateway),
        nativeClientAcquirer: ({onEvicted}) async {
          nativeStarted.complete();
          await nativeRelease.future;
          return client;
        },
        isWindowsOverride: true,
        isAndroidOverride: false,
      );
      addTearDown(session.dispose);
      final request = EmbeddedVideoLoadRequest(
        workId: 'work',
        source: MediaSourceView(
          id: const SourceId.trusted('source'),
          kind: kind,
          label: 'fixture',
          location: 'fixture',
        ),
        variant: const MediaVariantRecord(
          id: VariantId.trusted('variant'),
          workId: WorkId.trusted('work'),
          sourceId: SourceId.trusted('source'),
          relativePath: '01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
        ),
      );
      final pending = session.initializeAndLoad(
        request: request,
        qualityConfig: const PlaybackQualityConfig(),
      );
      // 两路都进入门闩，而非串行等待其中任意一路结束。
      await Future.wait([
        nativeStarted.future,
        gateway.warmupStarted.future,
      ]).timeout(const Duration(seconds: 5));
      expect(client.commands.where((c) => c.first == 'loadfile'), isEmpty);
      nativeRelease.complete();
      gateway.warmupRelease.complete();
      await pending;
      expect(client.commands.where((c) => c.first == 'loadfile'), hasLength(1));
      expect(bridge.activeSessionCount, 1);
      await session.dispose();
      expect(bridge.activeSessionCount, 0);
    });
  }

  test('Superseded startup releases only its own stream token', () async {
    final root = await Directory.systemTemp.createTemp('konata-startup-race-');
    addTearDown(() => root.delete(recursive: true));
    final client = FakeLibMpvClient();
    final gateway = _Gateway();
    final bridge = _DelayedCacheBridge();
    final session = EmbeddedMpvSession(
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
      streamBridge: bridge,
      gatewayFactory: _Factory(gateway),
      nativeClientAcquirer: ({onEvicted}) async => client,
      isWindowsOverride: true,
      isAndroidOverride: false,
    );
    addTearDown(session.dispose);
    EmbeddedVideoLoadRequest request(String name) => EmbeddedVideoLoadRequest(
      workId: 'work',
      source: const MediaSourceView(
        id: SourceId.trusted('source'),
        kind: MediaSourceKind.cloudDrive,
        label: 'fixture',
        location: 'fixture',
      ),
      variant: MediaVariantRecord(
        id: VariantId.trusted(name),
        workId: const WorkId.trusted('work'),
        sourceId: const SourceId.trusted('source'),
        relativePath: name,
        fileName: name,
        fileSize: 100,
      ),
    );
    gateway.warmupRelease.complete();
    final initial = session.initializeAndLoad(
      request: request('01.mkv'),
      qualityConfig: const PlaybackQualityConfig(),
    );
    await bridge.firstEntered.future.timeout(const Duration(seconds: 5));
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!session.isInitialized && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(session.isInitialized, isTrue);
    await session.loadMediaVariant(request('02.mkv'));
    bridge.firstRelease.complete();
    await initial;
    final loads = client.commands.where((c) => c.first == 'loadfile').toList();
    expect(loads, hasLength(1));
    expect(loads.single[1], contains('02.mkv'));
    expect(bridge.activeSessions.values, ['02.mkv']);
    await session.dispose();
    expect(bridge.activeSessionCount, 0);
  });
}

class _DelayedCacheBridge extends FakeLocalStreamBridge {
  final firstEntered = Completer<void>();
  final firstRelease = Completer<void>();

  @override
  Future<List<String>> resolveExistingCachedSubtitles({
    required String workId,
    String? sourceId,
    required List<String> subtitleRelativePaths,
    Map<String, String>? validatorsByPath,
  }) async {
    if (!firstEntered.isCompleted) {
      firstEntered.complete();
      await firstRelease.future;
    }
    return const [];
  }
}
