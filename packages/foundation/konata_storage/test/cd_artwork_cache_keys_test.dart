import 'dart:io';
import 'dart:typed_data';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  MediaSourceView source({
    String id = 'fixture-source',
    MediaSourceKind kind = MediaSourceKind.webdav,
    String label = '源',
    String location = 'https://fixture-old.invalid/dav',
    String? username = 'fixture-user',
    int updatedAtMs = 0,
  }) => MediaSourceView(
    id: SourceId.trusted(id),
    kind: kind,
    label: label,
    location: location,
    username: username,
    updatedAtMs: updatedAtMs,
  );

  MediaVariantRecord variant({
    String id = 'fixture-track',
    String owner = 'fixture-work',
    String sourceId = 'fixture-source',
    String path = 'CD/album/track.flac',
    String? remoteId = 'remote-track',
    int size = 1024,
  }) => MediaVariantRecord(
    id: VariantId.trusted(id),
    workId: WorkId.trusted(owner),
    sourceId: SourceId.trusted(sourceId),
    relativePath: path,
    fileName: 'track.flac',
    fileSize: size,
    remoteFileId: remoteId,
  );

  test('版本化缓存身份区分协议、地址与账户，显示名称不影响归属', () {
    final original = source();
    final track = variant();
    String key(MediaSourceView s) =>
        CdArtworkCacheKeys.track(source: s, variant: track);
    String album(MediaSourceView s) =>
        CdArtworkCacheKeys.album(source: s, relativePath: track.relativePath);
    String directory(MediaSourceView s) => CdArtworkCacheKeys.directory(
      source: s,
      relativePath: track.relativePath,
    );
    final previous = [key(original), album(original), directory(original)];
    expect(previous, [
      key(source(label: '改名')),
      album(source(label: '改名')),
      directory(source(label: '改名')),
    ]);
    for (final changed in [
      source(location: 'https://fixture-new.invalid/dav'),
      source(username: 'another-user'),
      source(username: null),
      source(kind: MediaSourceKind.smb),
      source(updatedAtMs: 11),
    ]) {
      expect(key(changed), isNot(previous[0]));
      expect(album(changed), isNot(previous[1]));
      expect(directory(changed), isNot(previous[2]));
    }
    for (final value in previous) {
      expect(value, matches(RegExp(r'^[a-z_]+::v2::[0-9a-f]{64}$')));
      expect(value, isNot(contains(original.location)));
      expect(value, isNot(contains(original.username!)));
    }
    expect(() => key(source(id: 'wrong-source')), throwsArgumentError);
  });

  test('物理轨道与作品映射隔离，专辑目录共享且不折叠大小写', () {
    final s = source();
    final original = variant();
    String track(MediaVariantRecord v) =>
        CdArtworkCacheKeys.track(source: s, variant: v);
    String album(String path) =>
        CdArtworkCacheKeys.album(source: s, relativePath: path);
    expect(track(variant(path: r'CD\album\track.flac')), track(original));
    for (final changed in [
      variant(path: 'CD/album/other.flac'),
      variant(path: 'CD/Album/track.flac'),
      variant(owner: 'another-work'),
      variant(id: 'another-track'),
      variant(remoteId: 'new-remote-id'),
      variant(size: 2048),
    ]) {
      expect(track(changed), isNot(track(original)));
    }
    expect(album('CD/album/other.flac'), album(original.relativePath));
    expect(album('CD/Album/track.flac'), isNot(album(original.relativePath)));
    expect(album('CD/new/track.flac'), isNot(album(original.relativePath)));
    expect(
      CdArtworkCacheKeys.directory(
        source: s,
        relativePath: original.relativePath,
      ),
      isNot(album(original.relativePath)),
    );
  });

  test('真实磁盘缓存不读取旧来源或旧格式缓存，保留原文件且新来源可持久重读', () async {
    final parent = Directory('.dart_tool/konata-cd-cache-proof');
    await parent.create(recursive: true);
    final root = await parent.createTemp('case-');
    addTearDown(() => root.delete(recursive: true));
    final storage = PhotosStorage(overrideRoot: root);
    final v = variant();
    final oldKey = CdArtworkCacheKeys.track(source: source(), variant: v);
    final newKey = CdArtworkCacheKeys.track(
      source: source(location: 'https://fixture-new.invalid/dav'),
      variant: v,
    );
    const legacy = 'cd_cover::fixture-source::CD/album::fixture-track';
    const owner = 'fixture-work';
    const folder = PhotoSubfolder.thumbnails;
    final oldBytes = Uint8List.fromList([1, 2, 3]);
    final newBytes = Uint8List.fromList([4, 5, 6]);
    for (final key in [legacy, oldKey]) {
      await storage.writeArtwork(
        workId: owner,
        subfolder: folder,
        cacheKey: key,
        bytes: oldBytes,
      );
    }
    expect(
      await storage.readArtwork(
        workId: owner,
        subfolder: folder,
        cacheKey: newKey,
      ),
      isNull,
    );
    await storage.writeArtwork(
      workId: owner,
      subfolder: folder,
      cacheKey: newKey,
      bytes: newBytes,
    );
    final reopened = PhotosStorage(overrideRoot: root);
    expect(
      await reopened.readArtwork(
        workId: owner,
        subfolder: folder,
        cacheKey: newKey,
      ),
      newBytes,
    );
    for (final key in [legacy, oldKey]) {
      expect(
        await reopened.readArtwork(
          workId: owner,
          subfolder: folder,
          cacheKey: key,
        ),
        oldBytes,
      );
    }
  });
}
