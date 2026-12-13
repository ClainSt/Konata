import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart' show MediaVariantRecord;

import 'test_fakes.dart';

class _CountingFactory extends FakeGatewayFactory {
  _CountingFactory(super.files);
  int headerReads = 0;
  int opened = 0;
  int closed = 0;
  bool failNext = false;
  Future<void> Function()? beforeClose;

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    opened++;
    return _CountingGateway(this);
  }
}

class _CountingGateway extends FakeByteRangeGateway {
  _CountingGateway(this.factory) : super(factory.files);

  final _CountingFactory factory;

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) {
    if (relativePath.endsWith('.flac')) {
      factory.headerReads++;
      if (factory.failNext) {
        factory.failNext = false;
        throw StateError('暂时不可用');
      }
    }
    return super.openByteRange(
      relativePath,
      start: start,
      endInclusive: endInclusive,
    );
  }

  @override
  Future<void> close() async {
    await factory.beforeClose?.call();
    factory.closed++;
    await super.close();
  }
}

AudioQueueItem _cueTrack(
  MediaSourceView source,
  MediaVariantRecord variant,
  int index,
  String title,
) => AudioQueueItem(
  itemId: '${variant.id.value}#cue:$index',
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
  cueSheetPath: variant.relativePath.replaceFirst('.flac', '.cue'),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final shared in [false, true]) {
    test('同一物理文件的 CUE 分轨并发读取各自歌词，不混用辅助结果，指定会话 $shared', () async {
      final source = makeTestSource();
      final variant = makeTestCdVariant(
        id: 'shared-cue-audio',
        relativePath: 'CD/album.flac',
        fileSize: 4096,
      );
      final gateway = _CountingFactory({
        'CD/album.flac': Uint8List(shared ? 256 * 1024 : 4096),
        'CD/Opening.lrc': Uint8List.fromList(
          utf8.encode('[00:01.00]first lyric'),
        ),
        'CD/Ending.lrc': Uint8List.fromList(
          utf8.encode('[00:02.00]second lyric'),
        ),
        'CD/cover.png': Uint8List.fromList([
          137,
          80,
          78,
          71,
          13,
          10,
          26,
          10,
          1,
        ]),
      });
      final assets = AudioPlaybackAssets();
      final firstItem = _cueTrack(source, variant, 1, 'Opening');
      final secondItem = _cueTrack(source, variant, 2, 'Ending');
      Object? session = shared ? Object() : null;
      Future<ResolvedTrackAuxiliaryResult> load(AudioQueueItem item) =>
          assets.resolveTrackAuxiliary(
            item: item,
            gatewayFactory: gateway,
            physicalSession: session,
          );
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
      expect(gateway.headerReads, shared ? 1 : 3);
      if (shared) {
        gateway.files['CD/Opening.lrc'] = Uint8List.fromList(
          utf8.encode('[00:01.00]updated'),
        );
        expect(
          (await load(firstItem)).extractedLyricsText,
          contains('updated'),
        );
        expect(gateway.headerReads, 1);
        session = Object();
        await load(firstItem);
        expect(gateway.headerReads, 2);
        assets.clearCaches();
        gateway.failNext = true;
        await load(secondItem);
        await load(firstItem);
        await load(secondItem);
        expect(gateway.headerReads, 4);
        assets.releaseCueHeader();
        // 模拟清单补出的宿主，短读长度恰好等于清单文件大小。
        gateway.files['CD/album.flac'] = Uint8List(4096);
        await load(firstItem);
        gateway.files['CD/album.flac'] = Uint8List(256 * 1024);
        await load(secondItem);
        expect(gateway.headerReads, 6);
        await load(_cueTrack(makeTestSource(), variant, 1, 'Opening'));
        final changed = makeTestCdVariant(
          id: 'different',
          relativePath: 'CD/album.flac',
        );
        await load(_cueTrack(source, changed, 2, 'Ending'));
        final revised = makeTestCdVariant(
          id: 'replacement',
          relativePath: 'CD/album.flac',
        );
        await load(_cueTrack(source, revised, 3, 'Next'));
        expect(gateway.headerReads, 9);
        final replacement = _CountingFactory(gateway.files);
        await assets.resolveTrackAuxiliary(
          item: _cueTrack(source, revised, 3, 'Next'),
          gatewayFactory: replacement,
          physicalSession: session,
        );
        expect(replacement.headerReads, 1);
        expect(replacement.closed, replacement.opened);
      }
      expect(gateway.closed, gateway.opened);
    });
  }

  test('先前会话在网关关闭后迟到，不能覆盖新会话已读取的目录和封面', () async {
    final source = makeTestSource();
    final variant = makeTestCdVariant(
      id: 'album',
      relativePath: 'CD/album.flac',
    );
    final assets = AudioPlaybackAssets();
    final gateway = _CountingFactory({
      'CD/album.flac': Uint8List(256 * 1024),
      'CD/cover.png': Uint8List.fromList([1, 2, 3]),
    });
    final ready = Completer<void>();
    final release = Completer<void>();
    gateway.beforeClose = () {
      gateway.beforeClose = null;
      ready.complete();
      return release.future;
    };
    Future<ResolvedTrackAuxiliaryResult> load(int session) =>
        assets.resolveTrackAuxiliary(
          item: _cueTrack(source, variant, 1, 'Opening'),
          gatewayFactory: gateway,
          physicalSession: session,
        );
    final old = load(1);
    await ready.future;
    assets.clearCaches();
    gateway.files['CD/Opening.lrc'] = Uint8List.fromList(
      utf8.encode('[00:01.00]new'),
    );
    gateway.files['CD/cover.png'] = Uint8List.fromList([4, 5, 6]);
    final current = await load(2);
    expect(current.coverBytes, [4, 5, 6]);
    expect(current.extractedLyricsText, contains('new'));
    release.complete();
    expect((await old).coverBytes, [1, 2, 3]);
    final next = await load(2);
    expect(next.coverBytes, [4, 5, 6]);
    expect(next.extractedLyricsText, contains('new'));
    expect(gateway.headerReads, 2);
    expect(gateway.closed, gateway.opened);
  });

  test('缓存的封面探测数据不会扩大后续歌词与标签探测范围', () async {
    // 将标题放在 64 KiB 之后的注释块内，仅首次封面探测可见。
    final bytes = Uint8List(256 * 1024)
      ..setAll(0, [
        ...ascii.encode('fLaC'),
        ...[1, 1, 0, 0],
        ...Uint8List(65536),
        ...[0x84, 0, 0, 22],
        ...[0, 0, 0, 0, 1, 0, 0, 0, 10, 0, 0, 0],
        ...ascii.encode('TITLE=Late'),
      ]);
    final source = makeTestSource();
    final variant = makeTestCdVariant(
      id: 'mother',
      relativePath: 'CD/mother.flac',
      fileSize: bytes.length,
    );
    final gateway = _CountingFactory({
      'CD/mother.flac': bytes,
      'CD/cover.png': Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10, 1]),
    });
    final assets = AudioPlaybackAssets();
    final session = Object();
    Future<ResolvedTrackAuxiliaryResult> load(int index) =>
        assets.resolveTrackAuxiliary(
          item: _cueTrack(source, variant, index, '曲目$index'),
          gatewayFactory: gateway,
          physicalSession: session,
        );
    expect((await load(1)).metadataTitle, 'Late');
    expect((await load(2)).metadataTitle, isNull);
    expect(gateway.headerReads, 1);
    expect(gateway.closed, gateway.opened);
  });
}
