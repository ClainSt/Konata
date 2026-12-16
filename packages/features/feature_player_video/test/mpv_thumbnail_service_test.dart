import 'dart:async';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

/// 让预览走完加载、跳转和取帧，验证第一次悬停无需再移动鼠标。
final class _PreviewClient extends Fake implements LibMpvClient, LibMpvSoftwareFrameSource {
  final _events = StreamController<MpvClientEvent>.broadcast();
  final seeks = <double>[];
  @override
  bool isDisposed = false;
  @override
  Stream<MpvClientEvent> get events => _events.stream;
  @override
  int initialize() => 0;
  @override
  int setOptionString(String name, String value) => 0;
  @override
  int setPropertyFlag(String name, bool value) => 0;
  @override
  int command(List<String> args) {
    if (args.first == 'loadfile') _events.add(const MpvFileLoadedEvent());
    if (args.first == 'seek') {
      seeks.add(double.parse(args[1]));
      _events.add(const MpvPlaybackRestartEvent());
    }
    return 0;
  }

  @override
  bool initSoftwareRenderer({int width = 192, int height = 108}) => true;
  @override
  Stream<void> get softwareRenderUpdates => const Stream.empty();
  @override
  bool pollSoftwareFrameReady() => true;
  @override
  Uint8List renderSoftwareFrameBmp({int width = 192, int height = 108}) => Uint8List.fromList([seeks.last.toInt()]);
  @override
  void releaseSoftwareRenderer() {}
  @override
  Future<void> dispose() async {
    isDisposed = true;
    await _events.close();
  }
}

final class _Gateway implements MediaSourceGateway, ByteRangeReadableGateway {
  int closeCalls = 0;
  @override
  Future<void> close() async => closeCalls++;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Factory implements MediaSourceGatewayFactoryPort {
  final gateways = <_Gateway>[];
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    final gateway = _Gateway();
    gateways.add(gateway);
    return gateway;
  }
}

final class _Bridge implements LocalStreamBridgePort {
  bool failRegistration = false;
  final sessions = <String, _Gateway>{};
  int registrations = 0;
  Future<void> Function(int)? beforeRegister;
  @override
  int get activeSessionCount => sessions.length;
  @override
  Future<({String token, Uri url})> registerSession({
    required ByteRangeReadableGateway gateway,
    required String relativePath,
    required String fileName,
    int? knownLength,
    bool ownsGateway = false,
    MediaSourceKind sourceKind = MediaSourceKind.webdav,
  }) async {
    expect(ownsGateway, isTrue);
    if (failRegistration) throw StateError('注册失败');
    final index = ++registrations;
    await beforeRegister?.call(index);
    final token = 'thumb-$index';
    sessions[token] = gateway as _Gateway;
    return (token: token, url: Uri.parse('http://127.0.0.1/$token'));
  }

  @override
  Future<void> unregisterSession(String token) async {
    await sessions.remove(token)?.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const variant = MediaVariantRecord(
    id: VariantId.trusted('thumb-variant'),
    workId: WorkId.trusted('thumb-work'),
    sourceId: SourceId.trusted('thumb-source'),
    relativePath: 'episode.mkv',
    fileName: 'episode.mkv',
    fileSize: 100,
  );
  final source = MediaSourceView(
    id: variant.sourceId,
    kind: MediaSourceKind.webdav,
    label: '隔离测试',
    location: 'https://fixture.invalid/dav',
  );
  const chapters = [
    PlaybackChapter(index: 0, title: '片头', startSeconds: 0),
    PlaybackChapter(index: 1, title: '正片', startSeconds: 90),
  ];

  test('远端首次预览前不建连接，单次请求即可出帧，移开后不预取章节', () async {
    final bridge = _Bridge();
    final factory = _Factory();
    final client = _PreviewClient();
    final service = MpvThumbnailService(streamBridge: bridge, gatewayFactory: factory, clientFactory: () => client);
    addTearDown(service.dispose);
    await service.warmUp(variant: variant, source: source, chapters: chapters);
    service.updateChapters(chapters, durationSeconds: 120);
    await pumpEventQueue();
    expect(factory.gateways, isEmpty);
    expect(service.hasActiveNativeClient, isFalse);
    expect(service.isWarmingUp, isFalse);

    service.requestPreview(31);
    await pumpEventQueue();
    expect(bridge.activeSessionCount, 1);
    expect(service.resolvePreviewFrame(31), [30]);
    service.requestPreview(null);
    service.updateChapters(chapters);
    await pumpEventQueue();
    expect(client.seeks, [30]);
    await service.release();
    expect(client.isDisposed, isTrue);
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.single.closeCalls, 1);
  });

  test('远端绑定时立刻连续悬停仅使用最新目标，不重复建流', () async {
    final bridge = _Bridge();
    final client = _PreviewClient();
    final service = MpvThumbnailService(streamBridge: bridge, gatewayFactory: _Factory(), clientFactory: () => client);
    addTearDown(service.dispose);
    final binding = service.warmUp(variant: variant, source: source);
    service.requestPreview(11);
    service.requestPreview(48);
    await binding;
    await pumpEventQueue();
    expect(bridge.registrations, 1);
    expect(client.seeks, [50]);
    expect(service.resolvePreviewFrame(48), [50]);
    await service.release();
  });

  test('移出进度条取消尚未完成的远端注册，迟到的租约只释放一次', () async {
    final gate = Completer<void>();
    final bridge = _Bridge()..beforeRegister = (_) => gate.future;
    final factory = _Factory();
    var clients = 0;
    final service = MpvThumbnailService(
      streamBridge: bridge,
      gatewayFactory: factory,
      clientFactory: () {
        clients++;
        return _PreviewClient();
      },
    );
    addTearDown(service.dispose);
    await service.warmUp(variant: variant, source: source);
    service.requestPreview(30);
    await pumpEventQueue();
    expect(bridge.registrations, 1);
    service.requestPreview(null);
    gate.complete();
    await pumpEventQueue();
    expect(clients, 0);
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.single.closeCalls, 1);
    expect(service.isWarmingUp, isFalse);
    await service.release();
  });

  final localTree = MediaSourceView(
    id: variant.sourceId,
    kind: MediaSourceKind.local,
    label: '本地授权目录',
    location: 'content://test/tree/videos',
  );
  for (final local in [null, localTree]) {
    test('${local?.label ?? '本地文件'}仍主动预热，加载时更新的章节按最新列表预取', () async {
      final client = _PreviewClient();
      final service = MpvThumbnailService(
        streamBridge: _Bridge(),
        gatewayFactory: _Factory(),
        clientFactory: () => client,
      );
      addTearDown(service.dispose);
      final ready = service.warmUp(variant: variant, source: local);
      service.updateChapters(chapters, durationSeconds: 120);
      await ready;
      await pumpEventQueue();
      expect(service.isWarmedUp, isTrue);
      expect(client.seeks, [0, 90]);
      await service.release();
    });
  }

  test('缩略图注册失败释放未移交流网关且可重试', () async {
    final factory = _Factory();
    final bridge = _Bridge()..failRegistration = true;
    final service = MpvThumbnailService(
      streamBridge: bridge,
      gatewayFactory: factory,
      clientFactory: () => throw StateError('客户端构造失败'),
    );
    addTearDown(() async {
      await service.release();
      service.dispose();
    });
    await service.warmUp(variant: variant, source: source);
    service.requestPreview(10);
    await pumpEventQueue();
    expect(factory.gateways.single.closeCalls, 1);
    expect(service.isWarmingUp, isFalse);
    expect(service.isWarmedUp, isFalse);
    expect(bridge.activeSessionCount, 0);
    bridge.failRegistration = false;
    service.requestPreview(15);
    await pumpEventQueue();
    expect(factory.gateways, hasLength(2));
    expect(factory.gateways.last.closeCalls, 1);
    expect(bridge.activeSessionCount, 0);
  });

  test('缩略图客户端构造失败立即回收已注册的流会话', () async {
    final factory = _Factory();
    final bridge = _Bridge();
    final client = FakeLibMpvClient();
    var fail = true;
    final service = MpvThumbnailService(
      streamBridge: bridge,
      gatewayFactory: factory,
      clientFactory: () {
        if (fail) throw StateError('客户端构造失败');
        return client;
      },
      idleReleaseDuration: null,
    );
    addTearDown(() async {
      await service.release();
      service.dispose();
    });
    await service.warmUp(variant: variant, source: source);
    service.requestPreview(10);
    await pumpEventQueue();
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.single.closeCalls, 1);
    fail = false;
    service.requestPreview(15);
    await pumpEventQueue();
    client.emitEvent(const MpvFileLoadedEvent());
    await pumpEventQueue();
    expect(service.isWarmedUp, isTrue);
    expect(bridge.activeSessionCount, 1);
    await service.release();
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.map((g) => g.closeCalls), [1, 1]);
    expect(client.isDisposed, isTrue);
  });

  test('过期注册返回后只释放自己的租约，新会话保持可用', () async {
    final factory = _Factory();
    final bridge = _Bridge();
    final gate = Completer<void>();
    bridge.beforeRegister = (index) async {
      if (index == 1) await gate.future;
    };
    final client = FakeLibMpvClient();
    final service = MpvThumbnailService(
      streamBridge: bridge,
      gatewayFactory: factory,
      clientFactory: () => client,
      idleReleaseDuration: null,
    );
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await service.release();
      service.dispose();
    });
    await service.warmUp(variant: variant, source: source);
    service.requestPreview(10);
    await pumpEventQueue();
    expect(factory.gateways, hasLength(1));
    await service.warmUp(variant: variant, source: source);
    service.requestPreview(15);
    await pumpEventQueue();
    client.emitEvent(const MpvFileLoadedEvent());
    await pumpEventQueue();
    expect(service.isWarmedUp, isTrue);
    expect(bridge.activeSessionCount, 1);
    gate.complete();
    await pumpEventQueue();
    expect(bridge.activeSessionCount, 1);
    expect(service.isWarmedUp, isTrue);
    expect(factory.gateways.map((g) => g.closeCalls), [1, 0]);
    await service.release();
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.map((g) => g.closeCalls), [1, 1]);
  });

  test('加载成功前收到结束文件事件不得将缩略图标记为可用', () async {
    final factory = _Factory();
    final bridge = _Bridge();
    final client = FakeLibMpvClient();
    final service = MpvThumbnailService(streamBridge: bridge, gatewayFactory: factory, clientFactory: () => client);
    addTearDown(() async {
      await service.release();
      service.dispose();
    });
    await service.warmUp(variant: variant, source: source);
    service.requestPreview(10);
    await pumpEventQueue();
    client.emitEvent(const MpvEndFileEvent(reason: 4, errorCode: -1, playlistEntryId: 1));
    await pumpEventQueue();
    expect(service.isWarmedUp, isFalse);
    expect(service.hasActiveNativeClient, isFalse);
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.single.closeCalls, 1);
  });
}
