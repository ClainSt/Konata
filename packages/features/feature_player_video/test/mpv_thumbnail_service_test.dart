import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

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
    expect(factory.gateways.single.closeCalls, 1);
    expect(service.isWarmingUp, isFalse);
    expect(service.isWarmedUp, isFalse);
    expect(bridge.activeSessionCount, 0);
    bridge.failRegistration = false;
    await service.warmUp(variant: variant, source: source);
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
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.single.closeCalls, 1);
    fail = false;
    final pending = service.warmUp(variant: variant, source: source);
    await pumpEventQueue();
    client.emitEvent(const MpvFileLoadedEvent());
    await pending;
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
    final old = service.warmUp(variant: variant, source: source);
    await pumpEventQueue();
    expect(factory.gateways, hasLength(1));
    final latest = service.warmUp(variant: variant, source: source);
    await pumpEventQueue();
    client.emitEvent(const MpvFileLoadedEvent());
    await latest;
    expect(service.isWarmedUp, isTrue);
    expect(bridge.activeSessionCount, 1);
    gate.complete();
    await old;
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
    final service = MpvThumbnailService(
      streamBridge: bridge,
      gatewayFactory: factory,
      clientFactory: () => client,
    );
    addTearDown(() async {
      await service.release();
      service.dispose();
    });
    final pending = service.warmUp(variant: variant, source: source);
    await pumpEventQueue();
    client.emitEvent(
      const MpvEndFileEvent(reason: 4, errorCode: -1, playlistEntryId: 1),
    );
    await pending;
    expect(service.isWarmedUp, isFalse);
    expect(service.hasActiveNativeClient, isFalse);
    expect(bridge.activeSessionCount, 0);
    expect(factory.gateways.single.closeCalls, 1);
  });
}
