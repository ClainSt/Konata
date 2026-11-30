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
