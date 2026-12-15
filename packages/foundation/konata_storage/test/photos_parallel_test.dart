import 'dart:io';
import 'dart:typed_data';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  test('并行保存自定义艺术图时，各自返回的文件均保留本次内容', () async {
    final root = await Directory.systemTemp.createTemp('konata_art_parallel_');
    addTearDown(() => root.delete(recursive: true));
    final photos = PhotosStorage(overrideRoot: root);
    const count = 24;
    final results = await Future.wait([
      for (var i = 0; i < count; ++i)
        photos.saveCustomArtwork(
          workId: 'one',
          subfolder: PhotoSubfolder.backdrops,
          bytes: Uint8List.fromList([1, 2, 3, i]),
        ),
    ]);
    final paths = {for (final file in results) file.path};
    final mismatches = [
      for (final (i, file) in results.indexed)
        if (!file.existsSync() || file.readAsBytesSync().last != i) i,
    ];
    expect(paths, hasLength(count));
    expect(mismatches, isEmpty);
    expect(root.listSync(recursive: true).whereType<File>(), hasLength(count));
  });
}
