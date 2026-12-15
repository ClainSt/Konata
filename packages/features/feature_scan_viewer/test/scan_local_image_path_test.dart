import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late MediaSourceView local;
  late ScanLightboxLoader loader;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('scan_local_image_');
    for (final name in ['album', 'album/child']) {
      final folder = await Directory(
        p.join(root.path, name),
      ).create(recursive: true);
      await File(p.join(folder.path, 'page 01.jpg')).writeAsString(name);
    }
    local = MediaSourceView(
      id: SourceId('src'),
      kind: MediaSourceKind.local,
      label: '扫图测试',
      location: root.path,
    );
    loader = ScanLightboxLoader(gatewayFactory: MediaSourceGatewayFactory());
  });
  tearDown(() async => root.delete(recursive: true));

  Future<String?> resolve(String relative, {String sourceId = 'src'}) =>
      loader.resolveExistingLocalPath(
        variant: MediaVariant(
          id: 'image',
          workId: 'work',
          sourceId: sourceId,
          relativePath: relative,
          fileName: 'page 01.jpg',
          assetKind: AssetKind.scanGallery,
          fileSize: 5,
        ),
        source: local,
      );

  test('系统查看器与扫图预读保留同名文件各自的子目录', () async {
    for (final path in ['album//page 01.jpg', r'album\.\page 01.jpg']) {
      final value = await resolve(path);
      expect(await File(value!).readAsString(), 'album');
    }
    final page = await resolve(r'album\child\page 01.jpg');
    expect(await File(page!).readAsString(), 'album/child');
    expect(await resolve('album/missing.jpg'), isNull);
  });

  for (final path in [
    'album/child/../page 01.jpg',
    '../album/page 01.jpg',
    '/album/page 01.jpg',
    r'\album\page 01.jpg',
  ]) {
    test('不把错误路径拼成另一个实际存在的同名文件 $path', () async {
      expect(await resolve(path), isNull);
    });
  }

  test('换源后不能凭相同相对路径打开新来源文件', () async {
    expect(await resolve('album/page 01.jpg', sourceId: 'different'), isNull);
  });

  test('大图直读也不能从错误的来源加载同名文件', () async {
    const page = MediaVariant(
      id: 'image',
      workId: 'work',
      sourceId: 'different',
      fileSize: 5,
      relativePath: 'album/page 01.jpg',
      fileName: 'page 01.jpg',
      assetKind: AssetKind.scanGallery,
    );
    await expectLater(
      loader.startLoad(variant: page, source: local).future,
      throwsStateError,
    );
  });
  test('本地空来源不能退回应用工作目录', () {
    expect(
      () => LocalSourceGateway(
        rootPath: '',
      ).resolveAbsolutePath('album/page 01.jpg'),
      throwsArgumentError,
    );
  });
  test('本地源网关拒绝非法文件路径，空路径仍然可以枚举根目录', () async {
    final gateway = LocalSourceGateway(rootPath: root.path);
    expect((await gateway.listDirectory('')).single.name, 'album');
    expect(gateway.resolveAbsolutePath('.'), root.path);
    for (final path in [
      'album/../page 01.jpg',
      '/album/page 01.jpg',
      r'C:\album\page 01.jpg',
      r'album\D:\page 01.jpg',
      'album/\u0000page 01.jpg',
    ]) {
      expect(
        () => gateway.resolveAbsolutePath(path),
        throwsArgumentError,
        reason: path,
      );
    }
  });
}
