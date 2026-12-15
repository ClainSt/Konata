import 'dart:async';

import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

MediaSourceView _source({
  String root = 'old',
  String user = 'alpha',
  int updated = 1,
}) => MediaSourceView(
  id: const SourceId.trusted('web'),
  kind: MediaSourceKind.webdav,
  location: root,
  username: user,
  label: 'fixture',
  updatedAtMs: updated,
);

RemoteEntry _entry(String path, {bool dir = false}) => RemoteEntry(
  name: path.split('/').last,
  relativePath: path,
  isDirectory: dir,
);

final class _Gateway implements MediaSourceGateway {
  _Gateway(this.read);
  final Future<List<RemoteEntry>> Function(String) read;
  bool closed = false;
  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) =>
      read(relativePath);
  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 262144,
  }) async => null;
  @override
  Future<String?> testConnection() async => null;
  @override
  Future<void> close() async {
    closed = true;
  }
}

final class _Factory implements MediaSourceGatewayFactoryPort {
  final gateways = <_Gateway>[];
  final dirs = <String>[];
  Completer<void>? gate;
  bool failSubs = false;

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    final delayed = gate;
    final gateway = _Gateway((path) async {
      dirs.add(path);
      if (delayed != null) await delayed.future;
      if (path.endsWith('/Subs')) {
        if (failSubs) throw StateError('模拟瞬时错误');
        return [_entry('$path/sub.ass')];
      }
      return [
        _entry(
          '$path/${source.location}-${source.username}-${source.updatedAtMs}.mkv',
        ),
        _entry('$path/Fonts', dir: true),
        _entry('$path/Subs', dir: true),
      ];
    });
    gateways.add(gateway);
    return gateway;
  }
}

void main() {
  late _Factory factory;
  late SubtitleDirectoryIndex index;
  late WorkDetailWarmupService warmup;
  Future<SubtitleDirectorySnapshot?> read(
    MediaSourceView source, [
    String dir = 'Show',
  ]) => warmup.warmupDirectory(source: source, dirRelativePath: dir);
  setUp(() {
    index = SubtitleDirectoryIndex();
    factory = _Factory();
    warmup = WorkDetailWarmupService(
      gatewayFactory: factory,
      directoryIndex: index,
    );
  });
  tearDown(() {
    expect(factory.gateways.every((gateway) => gateway.closed), isTrue);
  });

  test('同名媒体源改根目录、账号和配置版本后分别重新取目录', () async {
    final a = await read(_source());
    final b = await read(_source(root: 'new'));
    final c = await read(_source(root: 'new', user: 'beta'));
    final d = await read(_source(root: 'new', user: 'beta', updated: 2));
    final e = await read(_source(root: 'new', user: 'beta', updated: 2));
    expect([a, b, c, d].map((item) => item?.siblingPaths.first), [
      'Show/old-alpha-1.mkv',
      'Show/new-alpha-1.mkv',
      'Show/new-beta-1.mkv',
      'Show/new-beta-2.mkv',
    ]);
    expect(e, same(d));
    expect(factory.gateways, hasLength(4));
  });

  for (final mode in ['切换地址', '清除来源', '清除全部']) {
    test('$mode 后在途旧读取不能与新请求合并或反向覆盖', () async {
      final release = Completer<void>();
      factory.gate = release;
      final old = read(_source());
      await Future<void>.delayed(Duration.zero);
      factory.gate = null;
      if (mode == '清除来源') index.invalidateSource('web');
      if (mode == '清除全部') index.clear();
      final source = _source(root: mode == '切换地址' ? 'new' : 'old');
      final next = read(source);
      await Future<void>.delayed(Duration.zero);
      final count = factory.gateways.length;
      release.complete();
      final current = await next;
      final stale = await old;
      expect(count, 2);
      expect(current, isNotNull);
      expect(stale, isNull);
      expect(await read(source), same(current));
      expect(index.length, 1);
    });
  }

  test('逻辑同目录并发预热只创建一个网关，分隔符和末尾斜线不影响复用', () async {
    final results = await Future.wait([
      read(_source(), 'Show'),
      read(_source(), 'Show/'),
      read(_source(), 'Show\\'),
    ]);
    expect(factory.gateways, hasLength(1));
    expect(results[1], same(results.first));
    expect(results[2], same(results.first));
  });

  test('列字幕子目录失败仍保留续扫标记和失败路径', () async {
    factory.failSubs = true;
    final result = (await read(_source()))!;
    expect(result.hasUnscannedSubdirs, isTrue);
    expect(result.incompleteForSimplified, isTrue);
    expect(result.unscannedSubdirs, ['Show/Subs']);
    expect(result.scannedSubdirCount, 0);
  });

  test('索引键分隔符出现在来源与路径中不会合并，清除范围只限指定来源', () {
    SubtitleDirectorySnapshot put(String id, String path) => index.put(
      sourceId: id,
      dirRelativePath: path,
      siblingPaths: [path],
      hasUnscannedSubdirs: false,
      scannedSubdirCount: 0,
    );
    final first = put('a', 'b::c');
    final second = put('a::b', 'c');
    expect(index.lookup('a', 'b::c'), same(first));
    index.invalidateSource('a');
    expect(index.lookup('a::b', 'c'), same(second));
  });

  for (final cap in [-1, 0]) {
    test('容量为$cap 时禁用索引，仍正常返回本轮数据', () {
      index = SubtitleDirectoryIndex(maxEntries: cap);
      final item = index.put(
        sourceId: 'src',
        dirRelativePath: 'dir',
        siblingPaths: ['one'],
        hasUnscannedSubdirs: false,
        scannedSubdirCount: 0,
      );
      expect(item.siblingPaths, ['one']);
      expect(index.length, 0);
    });
  }
}
