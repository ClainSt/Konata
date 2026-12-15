import 'dart:async';
import 'dart:io';

import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

final class _Store
    implements ByteRangeReadableGateway, FileValidatorProbeGateway {
  String? validator = '"first"';
  String data = 'one';
  int active = 0, peak = 0, downloads = 0, probes = 0;
  bool fail = false;
  @override
  Future<({int? length, String? validator})> probeFileMetadata(
    String relativePath,
  ) async {
    probes++;
    return (length: data.length, validator: validator);
  }

  @override
  Future<int?> probeFileLength(String relativePath) async => data.length;
  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async {
    downloads++;
    active++;
    if (active > peak) peak = active;
    await Future<void>.delayed(const Duration(milliseconds: 8));
    active--;
    if (fail) throw StateError('模拟无法读取');
    return Stream.value(data.codeUnits);
  }

  @override
  Future<void> close() async {}
}

void main() {
  late _Store gateway;
  late LocalStreamBridge bridge;
  late Directory root;
  const sub = 'Show/01.chs.ass';
  setUp(() async {
    gateway = _Store();
    root = await Directory.systemTemp.createTemp('konata_subtitle_disk_');
    bridge = LocalStreamBridge(
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
    );
  });
  tearDown(() async {
    await bridge.close();
    await root.delete(recursive: true);
  });
  Future<List<MaterializedSubtitleRecord>> read({
    String source = 'synthetic',
    List<String> files = const [sub],
    String? previous,
  }) => bridge.materializeRemoteSubtitleRecords(
    workId: 'fixture',
    sourceId: source,
    gateway: gateway,
    subtitleRelativePaths: files,
    validatorsByPath: previous == null ? null : {sub: previous},
  );
  test('目录快照已过期时以文件的最新版本为准，相同大小仍可正确更新', () async {
    final first = (await read(previous: '"first"')).single;
    final again = (await read(previous: '"first"')).single;
    expect(first.localFilePath, again.localFilePath);
    expect(gateway.downloads, 1);
    gateway.validator = '"second"';
    gateway.data = 'two';
    final current = (await read(previous: '"first"')).single;
    expect(current.validator, '"second"');
    expect(File(current.localFilePath).readAsStringSync(), 'two');
    expect(first.localFilePath, isNot(current.localFilePath));
    expect(File(first.localFilePath).readAsStringSync(), 'one');
  });
  test('同名同大小但没有稳定标识的远程字幕不能永远采用旧内容', () async {
    gateway.validator = null;
    await read();
    gateway.data = 'two';
    final latest = (await read()).single;
    expect(File(latest.localFilePath).readAsStringSync(), 'two');
    final cached = await bridge.resolveExistingCachedSubtitles(
      workId: 'fixture',
      sourceId: 'synthetic',
      subtitleRelativePaths: [sub],
    );
    expect(File(cached.single).readAsStringSync(), 'two');
  });
  test('同一桥同时收到多份相同版本的字幕只下载一次且返回顺序稳定', () async {
    final results = await Future.wait(List.generate(16, (_) => read()));
    expect(results.expand((records) => records), hasLength(16));
    expect(
      results.map((list) => list.single.localFilePath).toSet(),
      hasLength(1),
    );
    expect(gateway.downloads, 1);
    expect(File(results.first.single.localFilePath).readAsStringSync(), 'one');
    expect(
      root.listSync(recursive: true).where((e) => e.path.contains('.part.')),
      isEmpty,
    );
  });
  test('一批大量字幕有并发上限，失败后仍能重试', () async {
    final paths = List.generate(30, (i) => 'Show/$i.ass');
    gateway.fail = true;
    expect(await read(files: paths), isEmpty);
    gateway.fail = false;
    final records = await read(files: paths);
    expect(records.map((r) => r.relativePath), paths);
    expect(gateway.peak, inInclusiveRange(2, 6));
    expect(
      root.listSync(recursive: true).where((e) => e.path.contains('.part.')),
      isEmpty,
    );
  });
  test('缓存初次没有版本且更换验证方式时优先选取最近写入的版本', () async {
    gateway.validator = null;
    await read();
    gateway.validator = '"second"';
    gateway.data = 'two';
    final second = (await read()).single;
    final cached = await bridge.resolveExistingCachedSubtitles(
      workId: 'fixture',
      sourceId: 'synthetic',
      subtitleRelativePaths: [sub],
    );
    expect(cached, [second.localFilePath]);
  });
}
