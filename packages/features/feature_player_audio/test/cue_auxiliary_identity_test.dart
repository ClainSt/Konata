import 'dart:convert';
import 'dart:typed_data';

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('同一物理文件的 CUE 分轨并发读取各自歌词，不混用辅助结果', () async {
    final source = makeTestSource();
    final variant = makeTestCdVariant(
      id: 'shared-cue-audio',
      relativePath: 'CD/album.flac',
      fileSize: 4096,
    );
    AudioQueueItem track(int index, String title) => AudioQueueItem(
      itemId: 'shared-cue-audio#cue:$index',
      workId: variant.workId,
      sourceId: source.id,
      variantId: variant.id,
      title: title,
      artist: '',
      album: '合成专辑',
      albumKey: 'fixture-album',
      fileName: variant.fileName,
      relativePath: variant.relativePath,
      source: source,
      variant: variant,
      isCueTrack: true,
      cueTrackIndex: index,
      cueTrackTitle: title,
      cueSheetPath: 'CD/album.cue',
    );
    final gateway = FakeGatewayFactory({
      'CD/album.flac': Uint8List(4096),
      'CD/Opening.lrc': Uint8List.fromList(
        utf8.encode('[00:01.00]first lyric'),
      ),
      'CD/Ending.lrc': Uint8List.fromList(
        utf8.encode('[00:02.00]second lyric'),
      ),
      'CD/cover.png': Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10, 1]),
    });
    final assets = AudioPlaybackAssets();
    final firstItem = track(1, 'Opening');
    final secondItem = track(2, 'Ending');
    Future<ResolvedTrackAuxiliaryResult> load(AudioQueueItem item) =>
        assets.resolveTrackAuxiliary(item: item, gatewayFactory: gateway);
    final first = load(firstItem);
    final second = load(secondItem);
    // 同轨重复请求仍去重，不将另一逻辑轨的歌词归并到同一结果。
    expect(load(firstItem), same(first));
    final results = await Future.wait([first, second]);
    expect(results[0].extractedLyricsText, contains('first lyric'));
    expect(results[0].extractedLyricsText, isNot(contains('second lyric')));
    expect(results[1].extractedLyricsText, contains('second lyric'));
    expect(results[1].extractedLyricsText, isNot(contains('first lyric')));
    expect(results[0].coverCacheKey, results[1].coverCacheKey);
    expect(results[0].coverBytes, isNotNull);
    expect(results[1].coverBytes, results[0].coverBytes);
    final warm = await load(secondItem);
    expect(warm.extractedLyricsText, contains('second lyric'));
    expect(warm.coverCacheKey, results[0].coverCacheKey);
  });
}
