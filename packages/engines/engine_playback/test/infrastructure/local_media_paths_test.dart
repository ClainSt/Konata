import 'dart:io';
import 'dart:typed_data';
import 'package:engine_playback/engine_playback.dart';
import 'package:engine_sources/engine_sources.dart' show LocalStreamBridge;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class _SubtitleGateway implements ByteRangeReadableGateway {
  String text = 'one';
  @override
  Future<int?> probeFileLength(String relativePath) async => text.length;
  @override
  Future<Stream<List<int>>> openByteRange(String relativePath, {required int start, int? endInclusive}) async =>
      Stream.value(Uint8List.fromList(text.codeUnits));
  @override
  Future<void> close() async {}
}

void main() {
  test('同一编号换根目录、账号或修改时间后，不能命中原有磁盘字幕', () async {
    final rootDir = await Directory.systemTemp.createTemp('subtitle_scope_');
    addTearDown(() => rootDir.delete(recursive: true));
    final bridge = LocalStreamBridge(storageRoot: PortableStorageRootService(overrideRootPath: rootDir.path));
    addTearDown(bridge.close);
    const media = MediaSourceView(
      id: SourceId.trusted('same'),
      kind: MediaSourceKind.webdav,
      label: '源',
      location: 'https://old.invalid',
      username: 'fixture-user',
      updatedAtMs: 1,
    );
    String scope(MediaSourceView source) => PlaybackSidecarHelpers.subtitleCacheScope(source);
    final original = scope(media);
    expect(original, isNot(contains('fixture-user')));
    expect(original, isNot(contains('old.invalid')));
    final gateway = _SubtitleGateway();
    Future<String> read(String key) async => (await bridge.materializeRemoteSubtitles(
      workId: 'w',
      sourceId: key,
      gateway: gateway,
      subtitleRelativePaths: const ['Show/a.ass'],
      validatorsByPath: const {'Show/a.ass': '"stable"'},
    )).single;
    final previous = await read(original);
    gateway.text = 'two';
    final scopes = <String>{original};
    for (final (root, user, revision) in [
      ('https://new.invalid', media.username, media.updatedAtMs),
      (media.location, 'someone-else', media.updatedAtMs),
      (media.location, media.username, 2),
    ]) {
      final token = scope(
        MediaSourceView(
          id: media.id,
          kind: media.kind,
          label: media.label,
          location: root,
          username: user,
          updatedAtMs: revision,
        ),
      );
      expect(scopes.add(token), isTrue);
      expect(
        await bridge.resolveExistingCachedSubtitles(
          workId: 'w',
          sourceId: token,
          subtitleRelativePaths: const ['Show/a.ass'],
        ),
        isEmpty,
      );
      final file = await read(token);
      expect(File(file).readAsStringSync(), 'two');
      expect(file, isNot(previous));
    }
    expect(File(previous).readAsStringSync(), 'one');
  });

  test('本地音视频、外挂字幕和本地扫图使用一致的根目录语义', () {
    final root = Directory.systemTemp.createTempSync('local_sidecar_paths_');
    addTearDown(() => root.deleteSync(recursive: true));
    expect(PlaybackSidecarHelpers.resolveLocalSafePath(root.path, ''), root.path);
    for (final relative in [
      '/Film/sub.ass',
      r'\Film\sub.ass',
      'Film/../sub.ass',
      r'C:\Elsewhere\sub.ass',
      'Film/\u0000bad.ass',
    ]) {
      expect(
        () => PlaybackSidecarHelpers.resolveLocalSafePath(root.path, relative),
        throwsArgumentError,
        reason: relative,
      );
    }
  });
  test('本地附属文件仅枚举名称时保留相对路径，按需读取元数据且拒绝越界', () async {
    final root = await Directory.systemTemp.createTemp('local_sidecar_names_');
    addTearDown(() => root.delete(recursive: true));
    final show = await Directory(p.join(root.path, ' Show')).create();
    final subs = await Directory(p.join(show.path, 'Subs')).create();
    await File(p.join(subs.path, 'nested.ass')).writeAsString('nested');
    await File(p.join(show.path, ' 01.ass')).writeAsString('abc');
    final names = await PlaybackSidecarHelpers.listLocalDirectory(root.path, ' Show/', includeMetadata: false);
    expect(names.map((entry) => entry.relativePath), unorderedEquals([' Show/ 01.ass', ' Show/Subs']));
    expect(names.singleWhere((entry) => entry.isDirectory).name, 'Subs');
    expect(names.every((entry) => entry.modifiedAt == null && entry.size == 0), isTrue);
    final metadata = await PlaybackSidecarHelpers.listLocalDirectory(root.path, ' Show');
    final file = metadata.singleWhere((entry) => !entry.isDirectory);
    expect(file.size, 3);
    expect(file.modifiedAt, isNotNull);
    await expectLater(
      PlaybackSidecarHelpers.listLocalDirectory(root.path, ' Show/../', includeMetadata: false),
      throwsArgumentError,
    );
  });
  test('本地播放保留有意义的文件名前导空格，不能误读同名字幕', () async {
    final root = await Directory.systemTemp.createTemp('local_sidecar_spaces_');
    addTearDown(() => root.delete(recursive: true));
    for (final name in [' episode.ass', 'episode.ass']) {
      await File(p.join(root.path, name)).writeAsString(name);
    }
    final result = PlaybackSidecarHelpers.resolveLocalSafePath(root.path, ' episode.ass');
    expect(await File(result).readAsString(), ' episode.ass');
  });
}
