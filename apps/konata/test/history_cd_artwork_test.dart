import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  test('历史按实际媒体身份读取共享轨道缓存，拒绝旧来源与旧映射', () async {
    final parent = Directory('.dart_tool/konata-history-artwork-proof');
    await parent.create(recursive: true);
    final root = await parent.createTemp('case-');
    addTearDown(() => root.delete(recursive: true));
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final photos = PhotosStorage(overrideRoot: root);
    const owner = WorkId.trusted('fixture-work');
    const sourceId = SourceId.trusted('fixture-source');
    const variantId = VariantId.trusted('fixture-track');
    db.library.works.upsert(const WorkRecord(id: owner, title: '合成专辑'));
    MediaSourceRecord source(String location, {String label = '测试'}) =>
        MediaSourceRecord(
          id: sourceId,
          kind: MediaSourceKind.webdav,
          label: label,
          location: location,
          username: 'fixture-user',
        );
    MediaVariantRecord variant(String path) => MediaVariantRecord(
      id: variantId,
      workId: owner,
      sourceId: sourceId,
      relativePath: path,
      fileName: 'track.flac',
      fileSize: 1024,
      assetKind: AssetKind.cdAlbum,
    );
    final oldSource = source('https://fixture-old.invalid/dav');
    final newSource = source('https://fixture-new.invalid/dav');
    final track = variant('CD/album/track.flac');
    db.library.mediaSources.upsert(oldSource);
    db.library.mediaVariants.upsert(track);
    String key(MediaSourceRecord s, MediaVariantRecord v) =>
        CdArtworkCacheKeys.track(source: s.toReadView(), variant: v);
    Future<void> write(String key, Uint8List bytes) => photos
        .writeArtwork(
          workId: owner.value,
          subfolder: PhotoSubfolder.thumbnails,
          cacheKey: key,
          bytes: bytes,
        )
        .then((_) {});
    Future<Uint8List?> load(MediaVariantRecord snapshot) =>
        readHistoryCdArtwork(
          databases: db,
          photosStorage: photos,
          owner: owner,
          snapshot: snapshot,
        );
    final oldBytes = Uint8List.fromList([1, 2, 3]);
    final newBytes = Uint8List.fromList([4, 5, 6]);
    await write('cd_cover::fixture-source::CD/album::fixture-track', oldBytes);
    expect(await load(track), isNull);
    await write(key(oldSource, track), oldBytes);
    expect(await load(track), oldBytes);
    db.library.mediaSources.upsert(newSource);
    expect(await load(track), isNull);
    await write(key(newSource, track), newBytes);
    expect(await load(track), newBytes);
    db.library.mediaSources.upsert(source(newSource.location, label: '重命名'));
    expect(await load(track), newBytes);
    final moved = variant('CD/new/track.flac');
    db.library.mediaVariants.upsert(moved);
    expect(await load(track), isNull);
    expect(await load(moved), isNull);
    await write(key(newSource, moved), newBytes);
    expect(await load(moved), newBytes);
    db.library.mediaSources.softDelete(
      sourceId,
      deletedAtMs: 100,
      sourceDeviceId: 'fixture',
    );
    expect(await load(moved), isNull);
    expect(
      await photos.readArtwork(
        workId: owner.value,
        subfolder: PhotoSubfolder.thumbnails,
        cacheKey: key(oldSource, track),
      ),
      oldBytes,
    );
  });
}
