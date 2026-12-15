import 'dart:async';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/src/data/detail_cd_artwork.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/detail_test_fixtures.dart';

/// 按请求的实际服务地址返回独立合成专辑目录，记录所有读取来源。
final class _SourceGatewayFactory implements MediaSourceGatewayFactoryPort {
  final requests = <String>[];
  final covers = <String, Uint8List>{};
  final audio = <String, Uint8List>{};
  Future<void> Function(MediaSourceView source)? beforeCreate;

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    requests.add(source.location);
    await beforeCreate?.call(source);
    final cover = covers[source.location];
    return FakeByteRangeGateway({
      'CD/album/cover.png': ?cover,
      'CD/album/track.flac': Uint8List(4096),
      ...audio,
    });
  }
}

void main() {
  const oldSource = MediaSource(
    id: 'fixture-source',
    kind: MediaSourceKind.webdav,
    label: '测试源',
    location: 'https://fixture-old.invalid/dav',
    username: 'fixture-user',
  );
  final newSource = oldSource.copyWith(
    location: 'https://fixture-new.invalid/dav',
  );
  const variant = MediaVariant(
    id: 'fixture-track',
    workId: 'fixture-work',
    sourceId: 'fixture-source',
    relativePath: 'CD/album/track.flac',
    fileName: 'track.flac',
    fileSize: 4096,
    assetKind: AssetKind.cdAlbum,
  );

  void storeSource(DetailTestHarness fixture, MediaSource source) {
    fixture.databases.library.mediaSources.upsert(
      MediaSourceRecord(
        id: SourceId.trusted(source.id),
        kind: source.kind,
        label: source.label,
        location: source.location,
        username: source.username,
        updatedAtMs: source.updatedAtMs,
      ),
    );
  }

  void storeVariant(DetailTestHarness fixture, MediaVariant value) {
    fixture.databases.library.mediaVariants.upsert(
      MediaVariantRecord(
        id: VariantId.trusted(value.id),
        workId: WorkId.trusted(value.workId),
        sourceId: SourceId.trusted(value.sourceId),
        relativePath: value.relativePath,
        fileName: value.fileName,
        fileSize: value.fileSize,
        remoteFileId: value.remoteFileId,
        assetKind: AssetKind.cdAlbum,
      ),
    );
  }

  Future<DetailTestHarness> fixture() async {
    final harness = await DetailTestHarness.create();
    harness.databases.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('fixture-work'), title: '合成专辑'),
    );
    storeSource(harness, oldSource);
    storeVariant(harness, variant);
    return harness;
  }

  DetailCdArtworkService service(
    DetailTestHarness fixture,
    _SourceGatewayFactory gateway,
  ) => DetailCdArtworkService(
    databases: fixture.databases,
    photosStorage: fixture.photosStorage,
    gatewayFactory: gateway,
  );

  MediaSource configured({
    int revision = 0,
    String? id,
    MediaSourceKind? kind,
  }) => MediaSource(
    id: id ?? oldSource.id,
    location: oldSource.location,
    label: oldSource.label,
    username: oldSource.username,
    kind: kind ?? oldSource.kind,
    updatedAtMs: revision,
  );

  MediaVariant other(int index, {bool sameAlbum = true, MediaSource? source}) =>
      MediaVariant(
        id: 'second-track-$index',
        workId: variant.workId,
        sourceId: source?.id ?? oldSource.id,
        relativePath: 'CD/${sameAlbum ? 'album' : index}/$index.flac',
        fileName: '$index.flac',
        fileSize: 4096,
        assetKind: AssetKind.cdAlbum,
      );

  Uint8List embedded(Uint8List bytes) {
    final header = ByteData(40)
      ..setUint32(0, 0x664c6143)
      ..setUint32(4, 0x86000000 | (32 + bytes.length))
      ..setUint32(8, 3)
      ..setUint32(36, bytes.length);
    return Uint8List.fromList([...header.buffer.asUint8List(), ...bytes]);
  }

  Future<void> cacheTrack(
    DetailTestHarness harness,
    MediaVariant track,
    Uint8List bytes,
  ) async {
    final db = harness.databases.library;
    await harness.photosStorage.writeArtwork(
      workId: track.workId,
      subfolder: PhotoSubfolder.thumbnails,
      cacheKey: CdArtworkCacheKeys.track(
        source: db.mediaSources
            .findById(SourceId.trusted(track.sourceId))!
            .toReadView(),
        variant: db.mediaVariants.findById(VariantId.trusted(track.id))!,
      ),
      bytes: bytes,
    );
  }

  final firstBytes = Uint8List.fromList([...kMinimalValidPngBytes, 1]);
  final secondBytes = Uint8List.fromList([...kMinimalValidPngBytes, 2]);

  for (final restart in [false, true]) {
    test('同目录不同音轨不得复用彼此的内嵌封面，重建服务=$restart', () async {
      final harness = await fixture();
      final gateway = _SourceGatewayFactory();
      final second = other(2);
      storeVariant(harness, second);
      gateway.audio[variant.relativePath] = embedded(firstBytes);
      gateway.audio[second.relativePath] = embedded(secondBytes);
      final loader = service(harness, gateway);
      expect(await loader.load(variant, oldSource), firstBytes);
      final next = restart ? service(harness, gateway) : loader;
      expect(await next.load(second, oldSource), secondBytes);
      expect(
        await service(harness, gateway).load(variant, oldSource),
        firstBytes,
      );
      expect(gateway.requests, hasLength(2));
    });
  }

  test('目录封面已在内存时仍须优先使用下一曲的播放器专属缓存', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    final second = other(2);
    storeVariant(harness, second);
    gateway.covers[oldSource.location] = firstBytes;
    final loader = service(harness, gateway);
    expect(await loader.load(variant, oldSource), firstBytes);
    await cacheTrack(harness, second, secondBytes);
    expect(await loader.load(second, oldSource), secondBytes);
    expect(gateway.requests, hasLength(1));
  });

  test('来源配置更新后拒绝过期页面并绕过旧目录和曲目缓存', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    final loader = service(harness, gateway);
    final next = configured(revision: 2);
    gateway.covers[oldSource.location] = firstBytes;
    expect(await loader.load(variant, oldSource), firstBytes);
    await cacheTrack(harness, variant, firstBytes);
    storeSource(harness, next);
    gateway.covers[oldSource.location] = secondBytes;
    expect(await loader.load(variant, oldSource), isNull);
    expect(await loader.load(variant, next), secondBytes);
    expect(gateway.requests, hasLength(2));
  });

  test('不同来源并发，同一来源已经落盘的音轨不等待慢网关', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    final loader = service(harness, gateway);
    final different = configured(id: 'another');
    final second = other(2, source: different);
    final third = other(3);
    storeSource(harness, different);
    storeVariant(harness, second);
    storeVariant(harness, third);
    await cacheTrack(harness, third, secondBytes);
    final entered = Completer<void>();
    final release = Completer<void>();
    gateway.covers[oldSource.location] = firstBytes;
    gateway.beforeCreate = (source) async {
      if (source.id != different.id) {
        entered.complete();
        await release.future;
      }
    };
    final pending = loader.load(variant, oldSource);
    try {
      await entered.future.timeout(const Duration(seconds: 3));
      final results = await Future.wait([
        loader.load(second, different),
        loader.load(third, oldSource),
      ]).timeout(const Duration(seconds: 2));
      expect(results, [firstBytes, secondBytes]);
    } finally {
      release.complete();
      expect(await pending, firstBytes);
    }
    expect(gateway.requests, hasLength(2));
  });

  test('同一专辑多轨并发读取只请求一次目录封面', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    final loader = service(harness, gateway);
    gateway.covers[oldSource.location] = firstBytes;
    final batch = List.generate(8, (index) => other(index));
    for (final track in batch) {
      storeVariant(harness, track);
    }
    expect(
      await Future.wait(batch.map((track) => loader.load(track, oldSource))),
      everyElement(firstBytes),
    );
    expect(gateway.requests, hasLength(1));
  });

  test('此前没有封面，播放器稍后写入的专属缓存能立即显示', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    final loader = service(harness, gateway);
    expect(await loader.load(variant, oldSource), isNull);
    expect(await loader.load(variant, oldSource), isNull);
    expect(gateway.requests, hasLength(1));
    await cacheTrack(harness, variant, firstBytes);
    expect(await loader.load(variant, oldSource), firstBytes);
    expect(gateway.requests, hasLength(1));
  });

  for (final (kind, limit) in [
    (MediaSourceKind.local, 4),
    (MediaSourceKind.smb, 2),
    (MediaSourceKind.webdav, 1),
    (MediaSourceKind.cloudDrive, 1),
  ]) {
    test('并发探测不同专辑和重复请求时遵守同来源上限 $kind', () async {
      final harness = await fixture();
      final source = configured(kind: kind);
      storeSource(harness, source);
      final gateway = _SourceGatewayFactory();
      final loader = service(harness, gateway);
      final ready = Completer<void>();
      final resume = Completer<void>();
      var active = 0;
      var peak = 0;
      gateway.covers[source.location] = firstBytes;
      gateway.beforeCreate = (_) async {
        active++;
        if (active > peak) peak = active;
        if (active == limit && !ready.isCompleted) ready.complete();
        await resume.future;
        active--;
      };
      final batch = List.generate(8, (index) => other(index, sameAlbum: false));
      for (final track in batch) {
        storeVariant(harness, track);
      }
      final pending = Future.wait([
        for (final track in [...batch, ...batch]) loader.load(track, source),
      ]);
      try {
        await ready.future.timeout(const Duration(seconds: 3));
      } finally {
        resume.complete();
      }
      expect(await pending, everyElement(firstBytes));
      expect(gateway.requests, hasLength(batch.length));
      expect(peak, limit);
    });
  }

  for (final reuseService in [true, false]) {
    test('详情专辑封面不复用旧服务地址：复用实例=$reuseService', () async {
      final harness = await fixture();
      final gateway = _SourceGatewayFactory();
      final oldBytes = Uint8List.fromList([...kMinimalValidPngBytes, 1]);
      final newBytes = Uint8List.fromList([...kMinimalValidPngBytes, 2]);
      gateway.covers[oldSource.location] = oldBytes;
      gateway.covers[newSource.location] = newBytes;
      final previous = service(harness, gateway);
      expect(await previous.load(variant, oldSource), oldBytes);
      storeSource(harness, newSource);
      final next = reuseService ? previous : service(harness, gateway);
      expect(await next.load(variant, newSource), newBytes);
      expect(gateway.requests, [oldSource.location, newSource.location]);
      expect(
        await next.load(variant, newSource.copyWith(label: '重命名')),
        newBytes,
      );
      expect(gateway.requests, hasLength(2));
      // 即使旧请求已经缓存，过期的源快照也不能再次读出旧封面。
      expect(await previous.load(variant, oldSource), isNull);
      expect(gateway.requests, hasLength(2));
    });
  }

  test('详情优先读取播放器同身份轨道缓存，不命中旧版来源键', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    final source = harness.databases.library.mediaSources.findById(
      const SourceId.trusted('fixture-source'),
    )!;
    final track = harness.databases.library.mediaVariants.findById(
      const VariantId.trusted('fixture-track'),
    )!;
    final legacy = Uint8List.fromList([...kMinimalValidPngBytes, 1]);
    final actual = Uint8List.fromList([...kMinimalValidPngBytes, 2]);
    final network = Uint8List.fromList([...kMinimalValidPngBytes, 3]);
    gateway.covers[oldSource.location] = network;
    await harness.photosStorage.writeArtwork(
      workId: variant.workId,
      subfolder: PhotoSubfolder.thumbnails,
      cacheKey: 'cd_cover::fixture-source::CD/album::fixture-track',
      bytes: legacy,
    );
    expect(await service(harness, gateway).load(variant, oldSource), network);
    final key = CdArtworkCacheKeys.track(
      source: source.toReadView(),
      variant: track,
    );
    await harness.photosStorage.writeArtwork(
      workId: variant.workId,
      subfolder: PhotoSubfolder.thumbnails,
      cacheKey: key,
      bytes: actual,
    );
    expect(await service(harness, gateway).load(variant, oldSource), actual);
    expect(gateway.requests, [oldSource.location]);
  });

  test('读取期间媒体源变更，旧请求返回的图片不得显示', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    final oldBytes = Uint8List.fromList([...kMinimalValidPngBytes, 1]);
    final newBytes = Uint8List.fromList([...kMinimalValidPngBytes, 2]);
    gateway.covers[oldSource.location] = oldBytes;
    gateway.covers[newSource.location] = newBytes;
    final entered = Completer<void>();
    final resume = Completer<void>();
    gateway.beforeCreate = (source) async {
      if (source.location != oldSource.location) return;
      entered.complete();
      await resume.future;
    };
    final loader = service(harness, gateway);
    final pending = loader.load(variant, oldSource);
    try {
      await entered.future.timeout(const Duration(seconds: 5));
      storeSource(harness, newSource);
    } finally {
      resume.complete();
    }
    expect(await pending, isNull);
    expect(await loader.load(variant, newSource), newBytes);
    expect(gateway.requests, [oldSource.location, newSource.location]);
  });

  test('旧映射及已删除物理记录不得读取历史专辑缓存', () async {
    final harness = await fixture();
    final gateway = _SourceGatewayFactory();
    gateway.covers[oldSource.location] = kMinimalValidPngBytes;
    final loader = service(harness, gateway);
    expect(await loader.load(variant, oldSource), kMinimalValidPngBytes);
    final moved = variant.copyWith(relativePath: 'CD/new/track.flac');
    storeVariant(harness, moved);
    expect(await loader.load(variant, oldSource), isNull);
    expect(gateway.requests, hasLength(1));
    expect(await loader.load(moved, oldSource), kMinimalValidPngBytes);
    expect(gateway.requests, hasLength(2));
    harness.databases.library.mediaVariants.softDelete(
      VariantId.trusted(variant.id),
      deletedAtMs: 100,
      sourceDeviceId: 'fixture',
    );
    expect(await loader.load(moved, oldSource), isNull);
    expect(gateway.requests, hasLength(2));
  });
}
