import 'dart:async';
import 'dart:io';
import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

final class _Factory implements MediaSourceGatewayFactoryPort {
  _Factory(this.open);
  final Future<MediaSourceGateway> Function() open;
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) => open();
}

final class _Gateway implements MediaSourceGateway, ByteRangeReadableGateway {
  _Gateway(this.start);
  final Future<Stream<List<int>>> Function() start;
  final opening = Completer<void>();
  int closes = 0;
  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) {
    if (!opening.isCompleted) opening.complete();
    return this.start();
  }

  @override
  Future<void> close() async {
    closes++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _source = MediaSourceView(
  id: SourceId.trusted('dav'),
  kind: MediaSourceKind.webdav,
  label: '临时',
  location: 'https://example.invalid/',
);
MediaVariant _file(String name, {int size = 4}) => MediaVariant(
  id: name,
  workId: 'work',
  sourceId: 'dav',
  relativePath: 'scan/$name.png',
  fileName: '$name.png',
  fileSize: size,
  assetKind: AssetKind.scanGallery,
);

void main() {
  late PhotosStorage storage;
  setUp(() async {
    final root = await Directory.systemTemp.createTemp('scan_lifecycle_');
    addTearDown(() => root.delete(recursive: true));
    storage = PhotosStorage(overrideRoot: root);
  });
  ScanThumbnailScheduler scheduler(
    MediaSourceGatewayFactoryPort factory, {
    int max = 1024,
  }) {
    final s = ScanThumbnailScheduler(
      photosStorage: storage,
      gatewayFactory: factory,
      maxSourceBytes: max,
    );
    addTearDown(s.dispose);
    return s;
  }

  Future<void> drain(WidgetTester tester) async {
    // 底层流取消会使用界面测试时钟之外的已完成期约，真实微任务和界面队列都要清空。
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }

  for (final where in ['创建网关', '等响应', '等首块', '收到部分数据', '只有空数据']) {
    testWidgets('原图不让停在$where的请求一直占用通道', (tester) async {
      final start = Completer<MediaSourceGateway>();
      final opened = Completer<Stream<List<int>>>();
      final stream = StreamController<List<int>>();
      var cancelled = 0;
      stream.onCancel = () {
        cancelled++;
      };
      final gateway = _Gateway(() => opened.future);
      final loader = ScanLightboxLoader(
        gatewayFactory: _Factory(() => start.future),
      );
      final active = loader.startLoad(variant: _file('page'), source: _source);
      Object? error;
      var received = false;
      unawaited(
        active.future.then<void>(
          (bytes) {
            received = true;
          },
          onError: (Object e) {
            error = e;
          },
        ),
      );
      if (where != '创建网关') start.complete(gateway);
      if (where != '创建网关' && where != '等响应') opened.complete(stream.stream);
      await tester.pump();
      if (where == '收到部分数据') stream.add([2, 4]);
      await tester.pump();
      await tester.pump(const Duration(seconds: 18));
      if (where == '只有空数据') stream.add([]);
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      await drain(tester);
      final failure = error;
      final gotBytes = received;
      if (!start.isCompleted) start.complete(gateway);
      if (!opened.isCompleted) opened.complete(stream.stream);
      await tester.pump();
      unawaited(active.cancel());
      await drain(tester);
      expect(failure, isA<StateError>());
      expect(failure.toString(), contains('30 秒'));
      expect(gotBytes, isFalse);
      expect(gateway.closes, 1);
      expect(cancelled, where == '创建网关' ? 0 : 1);
      unawaited(stream.close());
    });
  }

  testWidgets('原图持续有数据时允许总耗时超过一次空闲时限', (tester) async {
    final stream = StreamController<List<int>>();
    final gateway = _Gateway(() async => stream.stream);
    final handle = ScanLightboxLoader(
      gatewayFactory: _Factory(() async => gateway),
    ).startLoad(variant: _file('slow'), source: _source);
    Object? payload;
    unawaited(
      handle.future.then<void>(
        (bytes) {
          payload = bytes;
        },
        onError: (Object e) {
          payload = e;
        },
      ),
    );
    await tester.pump();
    for (final byte in [1, 2, 3, 4]) {
      await tester.pump(const Duration(seconds: 20));
      stream.add([byte]);
      await tester.pump();
    }
    unawaited(stream.close());
    await tester.pump();
    await drain(tester);
    expect(payload, [1, 2, 3, 4]);
    expect(gateway.closes, 1);
  });

  for (final manual in [false, true]) {
    testWidgets('关闭连接长期未完成时${manual ? '翻页取消' : '正常图片交付'}有时间上限', (tester) async {
      final pending = Completer<void>();
      final stream = StreamController<List<int>>();
      var closes = 0;
      final handle = ScanLightboxLoader(
        gatewayFactory: _Factory(() async => throw StateError('不应访问网关')),
        streamOpener: (_, _, _) async => (
          stream: stream.stream,
          close: () {
            closes++;
            return pending.future;
          },
        ),
      ).startLoad(variant: _file('page'), source: _source);
      Object? value;
      var cancelled = false;
      unawaited(
        handle.future.then<void>((bytes) {
          value = bytes ?? '已取消';
        }),
      );
      await tester.pump();
      if (manual) {
        unawaited(
          handle.cancel().then((_) {
            cancelled = true;
          }),
        );
      } else {
        stream.add([3, 4]);
        unawaited(stream.close());
      }
      await tester.pump();
      await drain(tester);
      await tester.pump(const Duration(seconds: 4));
      await drain(tester);
      final before = value;
      final early = cancelled;
      pending.complete();
      await tester.pump();
      if (manual) unawaited(stream.close());
      expect(early, manual);
      expect(before, manual ? '已取消' : [3, 4]);
      expect(closes, 1);
    });
  }

  testWidgets('远程缩略图断流后后续卡片仍能出队且不再持有连接', (tester) async {
    final stream = StreamController<List<int>>();
    final first = _Gateway(() async => stream.stream);
    final next = _Gateway(() async => const Stream.empty());
    var starts = 0;
    final s = scheduler(_Factory(() async => starts++ == 0 ? first : next));
    final a = s.schedule(workId: 'w', variant: _file('a'), source: _source);
    await tester.pump();
    final b = s.schedule(workId: 'w', variant: _file('b'), source: _source);
    await tester.pump();
    expect(starts, 1);
    expect(s.pendingRemoteCount, 1);
    final results = <List<int>>[];
    unawaited(a.future.then(results.add));
    unawaited(b.future.then(results.add));
    await tester.pump(const Duration(seconds: 34));
    await drain(tester);
    await drain(tester);
    final started = starts;
    final outstanding = s.pendingRemoteCount + s.activeRemoteCount;
    s.cancelAll();
    await tester.pump();
    await drain(tester);
    expect(results, hasLength(2));
    expect(results, everyElement(isEmpty));
    expect(started, 2);
    expect(outstanding, 0);
    expect([first.closes, next.closes], [1, 1]);
    unawaited(stream.close());
  });

  test('检查磁盘缓存时切换分卷，旧请求不能重新进入队列', () async {
    var attempts = 0;
    final s = scheduler(
      _Factory(() async {
        attempts++;
        return _Gateway(() async => const Stream.empty());
      }),
    );
    final pending = [
      for (final index in Iterable<int>.generate(24))
        s.schedule(
          workId: 'work',
          variant: _file('old$index'),
          source: _source,
        ),
    ];
    s.cancelAll();
    await Future.wait([for (final job in pending) job.future]);
    await Future<void>.delayed(Duration.zero);
    expect(attempts, 0);
    expect(s.pendingRemoteCount + s.activeRemoteCount, 0);
    await s
        .schedule(workId: 'work', variant: _file('fresh'), source: _source)
        .future;
    expect(attempts, 1);
  });
  test('打开区间失败仍关闭网关且不占用下一张图的位置', () async {
    final first = _Gateway(() async => throw StateError('模拟读取失败'));
    final second = _Gateway(() async => const Stream.empty());
    var starts = 0;
    final s = scheduler(_Factory(() async => starts++ == 0 ? first : second));
    expect(
      await s
          .schedule(workId: 'work', variant: _file('a'), source: _source)
          .future,
      isEmpty,
    );
    await s
        .schedule(workId: 'work', variant: _file('b'), source: _source)
        .future;
    expect([first.closes, second.closes], [1, 1]);
  });
  test('网关仍在创建时取消，迟到的网关不再请求图片', () async {
    final entered = Completer<void>();
    final pending = Completer<MediaSourceGateway>();
    final gw = _Gateway(() async => const Stream.empty());
    final s = scheduler(
      _Factory(() {
        entered.complete();
        return pending.future;
      }),
    );
    final item = s.schedule(
      workId: 'work',
      variant: _file('a'),
      source: _source,
    );
    await entered.future;
    item.ticket.cancel();
    pending.complete(gw);
    await item.future;
    await Future<void>.delayed(Duration.zero);
    expect(gw.closes, 1);
    expect(gw.opening.isCompleted, isFalse);
  });
  test('网关等待响应时取消，立即关闭连接且迟到流不重复关闭', () async {
    final pending = Completer<Stream<List<int>>>();
    final gw = _Gateway(() => pending.future);
    final s = scheduler(_Factory(() async => gw));
    final item = s.schedule(
      workId: 'work',
      variant: _file('a'),
      source: _source,
    );
    await gw.opening.future;
    item.ticket.cancel();
    await item.future;
    final before = gw.closes;
    pending.complete(const Stream.empty());
    await Future<void>.delayed(Duration.zero);
    expect(before, 1);
    expect(gw.closes, 1);
  });
  for (final pause in [false, true]) {
    test('读取中${pause ? '抢占后恢复' : '单项取消'}只关闭原连接一次', () async {
      final entered = Completer<void>();
      final first = StreamController<List<int>>(onListen: entered.complete);
      addTearDown(first.close);
      final gw = _Gateway(() async => first.stream);
      final next = _Gateway(() async => const Stream.empty());
      var starts = 0;
      final s = scheduler(_Factory(() async => starts++ == 0 ? gw : next));
      final item = s.schedule(
        workId: 'work',
        variant: _file('a'),
        source: _source,
      );
      await entered.future;
      if (pause) {
        s.pauseRemote(abortActive: true);
        expect(s.pendingRemoteCount, 1);
        s.resumeRemote();
      } else {
        item.ticket.cancel();
      }
      expect(await item.future, isEmpty);
      await Future<void>.delayed(Duration.zero);
      expect(gw.closes, 1);
      expect(next.closes, pause ? 1 : 0);
    });
  }
  test('已知文件超出内存上限时不再启动网络传输', () async {
    var starts = 0;
    final s = scheduler(
      _Factory(() async {
        starts++;
        return _Gateway(() async => const Stream.empty());
      }),
      max: 3,
    );
    expect(
      await s
          .schedule(workId: 'work', variant: _file('too-big'), source: _source)
          .future,
      isEmpty,
    );
    expect(starts, 0);
  });
  test('原图在网关还未创建时可立即取消，迟到错误不会交付给已离开的页面', () async {
    final opening = Completer<MediaSourceGateway>();
    final loader = ScanLightboxLoader(
      gatewayFactory: _Factory(() => opening.future),
    );
    final handle = loader.startLoad(variant: _file('a'), source: _source);
    var finished = false;
    final result = handle.future.then<Object?>(
      (bytes) {
        finished = true;
        return bytes;
      },
      onError: (Object e) {
        return e;
      },
    );
    await handle.cancel();
    await Future<void>.delayed(Duration.zero);
    final early = finished;
    opening.completeError(StateError('过期的打开错误'));
    expect(await result, isNull);
    expect(early, isTrue);
  });
  test('原图打开图片流时取消不等待底层响应，取消两次只关闭一次', () async {
    final pending = Completer<Stream<List<int>>>();
    final gw = _Gateway(() => pending.future);
    final loader = ScanLightboxLoader(gatewayFactory: _Factory(() async => gw));
    final h = loader.startLoad(variant: _file('a'), source: _source);
    await gw.opening.future;
    var finished = false;
    final f = h.future.whenComplete(() {
      finished = true;
    });
    await Future.wait([h.cancel(), h.cancel()]);
    await Future<void>.delayed(Duration.zero);
    final early = finished;
    pending.complete(const Stream.empty());
    expect(await f, isNull);
    expect(gw.closes, 1);
    expect(early, isTrue);
  });
}
