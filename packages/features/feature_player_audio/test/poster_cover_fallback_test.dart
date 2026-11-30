import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'test_fakes.dart';

Future<Uint8List> _poster({
  ui.Color background = const ui.Color(0xff242445),
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawColor(background, ui.BlendMode.src);
  // 上方合成头部与暖色面部，下方高频文字模拟版权信息。
  canvas.drawRect(
    const ui.Rect.fromLTWH(12, 3, 48, 26),
    ui.Paint()..color = const ui.Color(0xff111111),
  );
  canvas.drawRect(
    const ui.Rect.fromLTWH(20, 12, 32, 23),
    ui.Paint()..color = const ui.Color(0xfff2c6a0),
  );
  for (var y = 87; y < 108; y += 3) {
    canvas.drawRect(
      ui.Rect.fromLTWH(2, y.toDouble(), 68, 1),
      ui.Paint()..color = const ui.Color(0xffffffff),
    );
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(72, 108);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

AudioQueueItem _item(
  String id, {
  String? posterPath = '/test-poster.jpg',
  String? relativePath,
  MediaSourceView? sourceOverride,
}) {
  final source = sourceOverride ?? makeTestSource();
  final path = relativePath ?? 'CD/$id.cue';
  final variant = makeTestCdVariant(id: id, relativePath: path, fileSize: 4096);
  return AudioQueueItem(
    itemId: id,
    workId: variant.workId,
    sourceId: source.id,
    variantId: variant.id,
    title: id,
    artist: '',
    album: '测试专辑',
    albumKey: 'album',
    fileName: variant.fileName,
    relativePath: path,
    source: source,
    variant: variant,
    posterFallback: posterPath,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final reuseAssets in [true, false]) {
    test('同ID媒体源更换服务器不能读取旧封面：复用内存=$reuseAssets', () async {
      final parent = Directory('.dart_tool/konata-audio-source-artwork');
      await parent.create(recursive: true);
      final root = await parent.createTemp('case-');
      addTearDown(() => root.delete(recursive: true));
      final storage = PhotosStorage(overrideRoot: root);
      final oldPoster = await _poster();
      final newPoster = await _poster(background: const ui.Color(0xff723b40));
      expect(newPoster, isNot(orderedEquals(oldPoster)));
      final firstSource = makeTestSource();
      final secondSource = MediaSourceView(
        id: firstSource.id,
        kind: firstSource.kind,
        label: firstSource.label,
        location: 'https://replacement.invalid/music',
      );
      final firstAssets = AudioPlaybackAssets();
      final oldItem = _item(
        'same-track',
        relativePath: 'CD/song.flac',
        sourceOverride: firstSource,
        posterPath: null,
      );
      final old = await firstAssets.resolveTrackAuxiliary(
        item: oldItem,
        gatewayFactory: FakeGatewayFactory({
          'CD/song.flac': Uint8List(4096),
          'CD/cover.png': oldPoster,
        }),
        photosStorage: storage,
        probeLyrics: false,
      );
      expect(old.coverBytes, orderedEquals(oldPoster));
      final secondAssets = reuseAssets ? firstAssets : AudioPlaybackAssets();
      final next = await secondAssets.resolveTrackAuxiliary(
        item: _item(
          'same-track',
          relativePath: 'CD/song.flac',
          sourceOverride: secondSource,
          posterPath: null,
        ),
        gatewayFactory: FakeGatewayFactory({
          'CD/song.flac': Uint8List(4096),
          'CD/folder.png': newPoster,
        }),
        photosStorage: PhotosStorage(overrideRoot: root),
        probeLyrics: false,
      );
      expect(next.coverBytes, orderedEquals(newPoster));
      expect(next.coverCacheKey, isNot(old.coverCacheKey));
      expect(
        await storage.readArtwork(
          workId: oldItem.workId.value,
          subfolder: PhotoSubfolder.thumbnails,
          cacheKey: old.coverCacheKey!,
        ),
        orderedEquals(oldPoster),
      );
    });
  }

  test('竖版作品海报实际解码后防切头裁为方形且同作品切歌共用衍生字节', () async {
    final poster = await _poster();
    final original = Uint8List.fromList(poster);
    final alignment = await SmartCoverFraming.computeAlignmentFromBytes(
      poster,
      isPosterFallback: true,
    );
    expect(alignment.y, lessThan(-0.6));
    final requests = <String>[];
    final assets = AudioPlaybackAssets(
      posterLoader: (path, owner) async {
        requests.add('$path:$owner');
        return poster;
      },
    );
    final gateway = FakeGatewayFactory({});
    final first = await assets.resolveTrackAuxiliary(
      item: _item('one'),
      gatewayFactory: gateway,
      probeLyrics: false,
    );
    final second = await assets.resolveTrackAuxiliary(
      item: _item('two'),
      gatewayFactory: gateway,
      probeLyrics: false,
    );
    expect(first.cover, isA<MemoryAudioCover>());
    expect(first.coverCacheKey, startsWith('poster-square::'));
    expect(second.coverCacheKey, first.coverCacheKey);
    expect(second.coverBytes, same(first.coverBytes));
    expect(requests, hasLength(2));
    expect(poster, orderedEquals(original));
    final codec = await ui.instantiateImageCodec(first.coverBytes!);
    final image = (await codec.getNextFrame()).image;
    try {
      expect(image.width, 72);
      expect(image.height, 72);
      final pixels = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      const head = (5 * 72 + 36) * 4;
      const face = (20 * 72 + 36) * 4;
      expect(pixels.getUint8(head), 0x11);
      expect(pixels.getUint8(face), 0xf2);
    } finally {
      image.dispose();
      codec.dispose();
    }
  });

  test('有专辑目录封面时不请求海报，完全无图才显示唱片占位', () async {
    final poster = await _poster();
    var calls = 0;
    final assets = AudioPlaybackAssets(
      posterLoader: (_, _) async {
        calls++;
        return poster;
      },
    );
    final gateway = FakeGatewayFactory({
      'CD/song.flac': Uint8List(4096),
      'CD/cover.png': poster,
    });
    final dedicated = await assets.resolveTrackAuxiliary(
      item: _item('song', relativePath: 'CD/song.flac'),
      gatewayFactory: gateway,
      probeLyrics: false,
    );
    expect(dedicated.cover, isA<MemoryAudioCover>());
    expect(dedicated.coverCacheKey, startsWith('cd_cover::'));
    expect(dedicated.coverBytes, orderedEquals(poster));
    expect(calls, 0);
    final empty = await assets.resolveTrackAuxiliary(
      item: _item('empty', posterPath: null),
      gatewayFactory: FakeGatewayFactory({}),
      probeLyrics: false,
    );
    expect(empty.cover, isA<EmptyAudioCover>());
    expect(calls, 0);
  });
}
