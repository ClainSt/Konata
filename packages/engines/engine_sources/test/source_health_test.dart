import 'dart:io';

import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

final class _Gateway implements MediaSourceGateway, ByteRangeReadableGateway {
  _Gateway(this.entries);
  final List<RemoteEntry> entries;
  final ranges = <(int, int?)>[];
  var short = false;
  Stream<List<int>> Function(String path)? range;
  final calls = <String>[];
  List<RemoteEntry> Function(String)? listing;
  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    calls.add(relativePath);
    return listing?.call(relativePath) ?? entries;
  }

  @override
  Future<int?> probeFileLength(String relativePath) async {
    probed = relativePath;
    return 10000;
  }

  String? probed;
  @override
  Future<Stream<List<int>>> openByteRange(String relativePath, {required int start, int? endInclusive}) async {
    ranges.add((start, endInclusive));
    if (range != null) return range!(relativePath);
    return Stream.value(List.filled(short ? 1 : 4096, 0));
  }

  @override
  Future<String?> readTextFile(String relativePath, {int maxBytes = 256 * 1024}) async => null;
  @override
  Future<String?> testConnection() async => null;
  @override
  Future<void> close() async {}
}

void main() {
  test('复查只访问差异目录，能直接读取、明确找不到和网络失败分开报告', () async {
    final g = _Gateway([]);
    const dir = '动画/合辑';
    const indexed = {'动画/未选/01.mkv': 10, '$dir/01.mkv': 10, '$dir/02.mkv': 10, '$dir/03.mkv': 10, '$dir/04.mkv': 10};
    const previous = {'$dir/01.mkv', '$dir/02.mkv', '$dir/03.mkv'};
    RemoteEntry row(String name) => RemoteEntry(name: name, relativePath: '$dir/$name', isDirectory: false, size: 10);
    g.listing = (path) => [row('04.mkv')];
    g.range = (path) => switch (path) {
      '$dir/01.mkv' => Stream.value([1]),
      '$dir/02.mkv' => throw WebDavRangeStatusException(404, Uri.parse('https://fixture.invalid/02')),
      _ => Stream.error(const SocketException('timed out')),
    };
    Future<SourceVideoReport?> verify() => SourceHealthBaseline.verifyVideos(
      g,
      MediaSourceKind.webdav,
      indexed,
      onlyPaths: previous,
      isCancelled: () => false,
      onProgress: (_, _) {},
    );
    final report = await verify();
    expect(report!.total, 3);
    expect(report.issues, {
      '$dir/01.mkv': SourceVideoIssue.unlistedReadable,
      '$dir/02.mkv': SourceVideoIssue.pathUnavailable,
      '$dir/03.mkv': SourceVideoIssue.readUnconfirmed,
    });
    expect(g.calls, [dir, dir]);
    expect(g.ranges, List.filled(3, (0, 0)));
    g.calls.clear();
    g.listing = (_) => [row('01.mkv'), row('02.mkv'), row('03.mkv'), row('04.mkv')];
    expect((await verify())!.issues, isEmpty);
    expect(g.calls, [dir]);
    expect(g.ranges, hasLength(3));
  });

  test('复查不能把库中已经发生改绑的旧路径当成恢复', () async {
    final g = _Gateway([]);
    await expectLater(
      SourceHealthBaseline.verifyVideos(
        g,
        MediaSourceKind.webdav,
        {'动画/新版.mkv': 10},
        onlyPaths: {'动画/旧版.mkv'},
        isCancelled: () => false,
        onProgress: (_, _) {},
      ),
      throwsStateError,
    );
    expect(g.calls, isEmpty);
  });

  test('大量缺报先熔断，不对每个缺失文件发起读请求', () async {
    final g = _Gateway([]);
    await expectLater(
      SourceHealthBaseline.verifyVideos(
        g,
        MediaSourceKind.webdav,
        {for (var i = 0; i < 20; i++) '动画/$i.mkv': 10},
        isCancelled: () => false,
        onProgress: (_, _) {},
      ),
      throwsA(isA<SourceListingLoss>()),
    );
    expect(g.ranges, isEmpty);
  });

  test('核对只剩同集副本需要大小和两次列举吻合，抽检实际读取副本', () async {
    const path = '动画/04.mkv';
    const copy = '动画/04 (1).mkv';
    const copies = {copy: (original: path, size: 10000)};
    const live = RemoteEntry(name: '04 (1).mkv', relativePath: copy, size: 10000, isDirectory: false);
    const changed = RemoteEntry(name: '04 (1).mkv', relativePath: copy, size: 9200, isDirectory: false);
    const folder = RemoteEntry(name: '动画', relativePath: '动画', isDirectory: true);
    final g = _Gateway([live])..listing = (dir) => dir.isEmpty ? [folder] : [live];
    final baseline = SourceHealthBaseline([path], copies: copies);
    expect(await baseline.probe(g), contains('同集副本'));
    expect(g.probed, copy);
    for (final mode in ['稳定', '大小不同', '仅复查出现', '两次未出现', '原件仍在且变小']) {
      g.calls.clear();
      g.listing = (dir) => dir.isEmpty
          ? [folder]
          : switch (mode) {
              '大小不同' => [changed],
              '仅复查出现' => g.calls.length == 2 ? <RemoteEntry>[] : [live],
              '两次未出现' => <RemoteEntry>[],
              '原件仍在且变小' => [
                live,
                const RemoteEntry(name: '04.mkv', relativePath: path, size: 5000, isDirectory: false),
              ],
              _ => [live],
            };
      final report = await SourceHealthBaseline.verifyVideos(
        g,
        MediaSourceKind.local,
        {path: 10000},
        copies: copies,
        isCancelled: () => false,
        onProgress: (_, _) {},
      );
      expect(report!.verifiedCopies, mode == '稳定' ? 1 : 0);
      expect(report.issues.length, mode == '稳定' ? 0 : 1);
      expect(g.calls, ['', '动画', '动画']);
      if (mode == '原件仍在且变小') expect(report.issues[path], SourceVideoIssue.sizeChanged);
    }
  });
  final baseline = SourceHealthBaseline([for (var i = 0; i < 1250; i++) '动画/$i/01.mkv']);
  List<RemoteEntry> dirs(int count, {int start = 0}) => [
    for (var i = start; i < start + count; i++) RemoteEntry(name: '$i', relativePath: '动画/$i', isDirectory: true),
  ];
  test('截断或等量替换均在进入子目录前暂停，少量变化继续复核', () async {
    expect(
      () => baseline.checkListing('动画', dirs(100)),
      throwsA(isA<SourceListingLoss>().having((e) => e.missing, '缺项', 1150)),
    );
    expect(() => baseline.checkListing('动画', dirs(1250, start: 250)), throwsA(isA<SourceListingLoss>()));
    baseline.checkListing('动画', dirs(1249));
    baseline.checkListing('其他', []);
    final gateway = _Gateway(dirs(100));
    await expectLater(baseline.checkBeforeSync(gateway), throwsA(isA<SourceListingLoss>()));
    expect(gateway.ranges, isEmpty);
  });
  test('全库扫描中单部十二集换版交由复核，不牵连其余作品', () {
    final all = SourceHealthBaseline([
      for (var i = 0; i < 1250; i++)
        for (var ep = 1; ep <= 12; ep++) '动画/$i/$ep.mkv',
    ]);
    final updated = [
      for (var ep = 1; ep <= 12; ep++) RemoteEntry(name: '新$ep.mkv', relativePath: '动画/1/新$ep.mkv', isDirectory: false),
    ];
    all.checkListing('动画/1', updated);
    final flat = SourceHealthBaseline([for (var i = 0; i < 1250; i++) '平铺/$i.mkv']);
    expect(() => flat.checkListing('平铺', []), throwsA(isA<SourceListingLoss>()));
  });
  test('平铺视频在实际存放层预检，目录正常但视频清单被截断时暂停', () async {
    final flat = SourceHealthBaseline([for (var i = 0; i < 1250; i++) '平铺/$i.mkv']);
    final entries = [
      for (var i = 0; i < 1250; i++) RemoteEntry(name: '$i.mkv', relativePath: '平铺/$i.mkv', isDirectory: false),
    ];
    final gateway = _Gateway(entries.take(100).toList());
    await expectLater(flat.checkBeforeSync(gateway), throwsA(isA<SourceListingLoss>()));
    expect(gateway.ranges, isEmpty);
    expect(await flat.probe(_Gateway(entries)), contains('视频 1250/1250'));
  });
  test('首尾读取使用闭区间，流提前结束时不报告健康', () async {
    final gateway = _Gateway(dirs(1250));
    expect(await baseline.probe(gateway), contains('1250/1250'));
    expect(gateway.ranges, [(0, 4095), (5904, 9999)]);
    gateway.short = true;
    await expectLater(baseline.probe(gateway), throwsStateError);
  });
  test('全量核对只复读异常目录，恢复的文件不报错，同名副本不算换版', () async {
    final g = _Gateway(dirs(6));
    RemoteEntry row(String folder, String name, [int size = 10]) =>
        RemoteEntry(relativePath: '$folder/$name', name: name, size: size, isDirectory: false);
    final indexed = {for (var i = 0; i < 6; i++) '动画/$i/01.mkv': 10, '动画/4/02.mkv': 10};
    g.listing = (dir) => switch (dir) {
      '动画/0' => [row(dir, '01.mkv')],
      '动画/1' => g.calls.where((d) => d == dir).length == 1 ? [] : [row(dir, '01.mkv')],
      '动画/2' => [row(dir, '新版 01.mkv')],
      '动画/3' => [row(dir, '01.mkv', 20)],
      '动画/4' => [row(dir, '01.mkv'), row(dir, '01 (1).mkv')],
      '动画/5' => [row(dir, '01.mkv', 0)],
      _ => g.entries,
    };
    final progress = <(int, int)>[];
    final report = await SourceHealthBaseline.verifyVideos(
      g,
      MediaSourceKind.local,
      indexed,
      isCancelled: () => false,
      onProgress: (n, total) => progress.add((n, total)),
    );
    expect(report!.total, 7);
    expect(report.pathOnly, 1);
    expect(report.issues, {
      '动画/2/01.mkv': SourceVideoIssue.newFilesInFolder,
      '动画/3/01.mkv': SourceVideoIssue.sizeChanged,
      '动画/4/02.mkv': SourceVideoIssue.notListed,
    });
    expect(g.calls, ['动画', '动画/0', '动画/1', '动画/1', '动画/2', '动画/2', '动画/3', '动画/3', '动画/4', '动画/4', '动画/5']);
    expect(progress, [for (var n = 0; n <= 7; n++) (n, 7)]);
    expect(g.ranges, isEmpty);
  });
  test('手动核对截断目录时立即停止，取消后不复读、不继续请求', () async {
    final g = _Gateway(dirs(100));
    final indexed = {for (var i = 0; i < 1250; i++) '动画/$i/01.mkv': 10};
    var cancelled = false;
    Future<SourceVideoReport?> run() => SourceHealthBaseline.verifyVideos(
      g,
      MediaSourceKind.local,
      indexed,
      isCancelled: () => cancelled,
      onProgress: (_, _) {},
    );
    await expectLater(run(), throwsA(isA<SourceListingLoss>()));
    expect(g.calls, ['动画']);
    g.calls.clear();
    g.listing = (dir) {
      if (dir == '动画') return dirs(1250);
      cancelled = true;
      return [];
    };
    expect(await run(), isNull);
    expect(g.calls, ['动画', '动画/0']);
  });
  test('代表性目录同时含视频和子目录，路径两次不可用时不再访问下级', () async {
    final g = _Gateway([])..listing = (_) => throw const SourceAccessException(SourceAccessProblemKind.path, '暂时不可用');
    await expectLater(
      SourceHealthBaseline.verifyVideos(
        g,
        MediaSourceKind.local,
        {r'动画\预告.mkv': 12, for (var i = 0; i < 1250; i++) '动画/$i/01.mkv': 10},
        isCancelled: () => false,
        onProgress: (_, _) {},
      ),
      throwsA(isA<SourceAccessException>().having((e) => e.kind, '路径异常', SourceAccessProblemKind.path)),
    );
    expect(g.calls, ['动画', '动画']);
  });
  test('核对期间的路径错误与短暂抖动、认证失败分别处理', () async {
    final g = _Gateway(dirs(3));
    final files = {for (var i = 0; i < 3; i++) '动画/$i/01.mkv': 1};
    Future<SourceVideoReport?> run() => SourceHealthBaseline.verifyVideos(
      g,
      MediaSourceKind.local,
      files,
      isCancelled: () => false,
      onProgress: (_, _) {},
    );
    g.listing = (dir) {
      if (dir == '动画/1') throw const SourceAccessException(SourceAccessProblemKind.path, '暂时不可用');
      if (dir == '动画') return dirs(3);
      return [RemoteEntry(name: '01.mkv', relativePath: '$dir/01.mkv', isDirectory: false, size: 1)];
    };
    expect((await run())!.issues, {'动画/1/01.mkv': SourceVideoIssue.directoryUnavailable});
    expect(g.calls, ['动画', '动画/0', '动画/1', '动画/1', '动画/2']);
    g.calls.clear();
    g.listing = (_) => throw const SourceAccessException(SourceAccessProblemKind.authentication, '认证失败');
    await expectLater(run(), throwsA(isA<SourceAccessException>()));
    expect(g.calls, ['动画']);
  });
  test('独立保存断点与两代健康快照，遇到损坏的工作文件或主文件自动回退', () async {
    final tmp = await Directory.current.createTemp('.snapshot-');
    addTearDown(() => tmp.delete(recursive: true));
    final storage = PortableStorageRootService(overrideRootPath: tmp.path);
    final store = DirectoryScanSnapshotStore(storageRoot: storage);
    final now = DateTime.now().toUtc();
    DirectoryScanSnapshot snapshot(int n, {bool complete = true}) => DirectoryScanSnapshot(
      sourceId: 'key',
      scanRoots: const ['动画'],
      detectLocalCovers: false,
      startedAt: now,
      lastFullScanAt: now,
      isComplete: complete,
      nodes: {
        '动画': DirectoryScanSnapshotNode(
          relativePath: '动画',
          childDirs: dirs(n).map((x) => x.relativePath).toList(),
          hasNonSupplementarySubdir: true,
          fileEntries: const [],
        ),
      },
    );
    Future<int?> count() async => (await store.load('key'))?.nodes['动画']?.childDirs.length;
    await store.save(snapshot(1249));
    await store.save(snapshot(1250));
    await store.save(snapshot(100, complete: false));
    expect((await store.load('key'))?.isComplete, isFalse);
    await store.discardPending('key');
    expect(await count(), 1250);
    await store.save(snapshot(10), healthy: false);
    final files = tmp.listSync(recursive: true).whereType<File>();
    files.singleWhere((file) => file.path.endsWith('.pending')).writeAsStringSync('bad');
    expect(await count(), 1250);
    files.singleWhere((file) => file.path.endsWith('.json.gz')).writeAsStringSync('bad');
    expect(await count(), 1249);
    await store.save(snapshot(1251));
    expect(await count(), 1251);
    files.singleWhere((file) => file.path.endsWith('.json.gz')).writeAsStringSync('bad');
    expect(await count(), 1249);
  });
}
