import 'dart:async';

import 'package:feature_lyrics/feature_lyrics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/lyrics_test_helpers.dart';

void main() {
  const manual = LyricCandidate(
    source: LyricSource.lrclib,
    sourceId: 'selected',
    title: '同じ空',
    artist: 'Singer',
    durationSeconds: 210,
    lrcContent: kSampleJapaneseLrc,
  );
  const song = LyricTrackQuery(
    trackKey: 'song',
    title: '同じ空',
    artist: 'Singer',
    durationSeconds: 210,
    embeddedLrcText: kSampleJapaneseLrc,
  );
  final query = LyricSearchQuery(
    title: song.title,
    artist: song.artist,
    durationSeconds: 210,
  );
  final req = LyricResolveRequest(trackKey: song.trackKey, query: query);
  const selected = ScoredLyricCandidate(manual, 1);

  late KonataDatabaseBundle db;
  late StorageLyricCacheRepository repo;
  late List<LyricCandidateSource> sources;
  late LyricsResolver resolver;
  late LyricDisplayController controller;

  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    repo = StorageLyricCacheRepository.fromBundle(db);
    sources = [];
    resolver = LyricsResolver(
      cacheRepository: repo,
      sourcesFactory: () async => sources,
    );
    controller = LyricDisplayController(
      resolver: resolver,
      preferencesStore: LyricsPreferencesStore(ScopedPrefsStore(db.userState)),
    );
  });
  tearDown(() async {
    controller.dispose();
    await db.close();
  });

  test('一个歌词源超时且另一个正常返回空，网络恢复后下一次播放仍可命中', () async {
    var online = false;
    final slow = FakeLyricCandidateSource(
      label: '网络波动',
      streamBuilder: (_) => online
          ? Stream.value(manual)
          : Stream.error(TimeoutException('模拟网络超时')),
    );
    sources.addAll([
      slow,
      FakeLyricCandidateSource(
        label: '空响应',
        streamBuilder: (_) => const Stream.empty(),
      ),
    ]);
    final first = await resolver.resolve(req);
    expect(first.lrcDocument, isNull);
    online = true;
    final second = await resolver.resolve(req);
    expect(slow.callCount, 2);
    expect(second.sourceId, 'selected');
  });

  for (final isManual in [false, true]) {
    test('一个来源在创建请求时就失败不妨碍其余来源提供候选，手动检索 $isManual', () async {
      sources.addAll([
        FakeLyricCandidateSource(
          label: '初始化失败',
          streamBuilder: (_) => throw StateError('模拟初始化失败'),
        ),
        FakeLyricCandidateSource(
          label: '可用来源',
          streamBuilder: (_) => Stream.value(manual),
        ),
      ]);
      if (isManual) {
        expect(
          (await resolver.searchCandidatesManual(
            query,
          )).single.candidate.sourceId,
          'selected',
        );
      } else {
        expect((await resolver.resolve(req)).sourceId, 'selected');
      }
    });
  }

  testWidgets('手动搜索达到时间上限后取消所有仍在等待的来源', (tester) async {
    final waiting = StreamController<LyricCandidate>();
    final release = Completer<void>();
    waiting.onCancel = () => release.future;
    sources.add(
      FakeLyricCandidateSource(
        label: '挂起',
        streamBuilder: (_) => waiting.stream,
      ),
    );
    List<ScoredLyricCandidate>? result;
    final searching = resolver
        .searchCandidatesManual(query)
        .then((items) => result = items);
    await tester.pump();
    expect(waiting.hasListener, isTrue);
    await tester.pump(
      LyricLookupConfig.raceDeadline + const Duration(milliseconds: 1),
    );
    final finished = result;
    final listening = waiting.hasListener;
    release.complete();
    unawaited(waiting.close());
    unawaited(searching);
    await tester.pump();
    expect(finished, isEmpty);
    expect(listening, isFalse);
  });

  test('某个文件手选的歌词不会当作另一文件的自动匹配结果', () async {
    await controller.resolveForTrack(song);
    expect(await controller.selectCandidate(selected), isTrue);
    final second = await resolver.resolve(
      LyricResolveRequest(trackKey: 'other', query: query),
    );
    expect(second.lrcDocument, isNull);
  });

  test('缓存库无法写入不应丢失用户库中已保存的手选，也不影响解除锁定', () async {
    await controller.resolveForTrack(song);
    db.cache.engine.execute('''
CREATE TRIGGER fail_cache BEFORE INSERT ON lyric_cache_entries
BEGIN SELECT RAISE(ABORT, '仅缓存写入失败'); END;
''');
    expect(await controller.selectCandidate(selected), isTrue);
    await controller.resolveForTrack(song);
    expect(controller.state.isUserEdited, isTrue);
    await controller.resetToAutoMatch();
    expect(controller.state.isUserEdited, isFalse);
    await controller.resolveForTrack(song);
    expect(controller.state.isUserEdited, isFalse);
  });

  test('手选保存失败时不标记已锁定，重播后显示一致', () async {
    await controller.resolveForTrack(song);
    db.userState.engine.execute('''
CREATE TRIGGER fail_lock BEFORE INSERT ON lyric_user_overrides
BEGIN SELECT RAISE(ABORT, '模拟写入失败'); END;
''');
    expect(await controller.selectCandidate(selected), isFalse);
    expect(controller.state.isUserEdited, isFalse);
    expect(controller.state.activeSourceId, 'embedded');
    await controller.resolveForTrack(song);
    expect(controller.state.isUserEdited, isFalse);
  });

  test('解除手动选择失败时仍保留原值与锁定标记', () async {
    await controller.resolveForTrack(song);
    expect(await controller.selectCandidate(selected), isTrue);
    db.userState.engine.execute('''
CREATE TRIGGER fail_unlock BEFORE UPDATE ON lyric_user_overrides
BEGIN SELECT RAISE(ABORT, '模拟写入失败'); END;
''');
    await controller.resetToAutoMatch();
    expect(controller.state.isUserEdited, isTrue);
    expect(controller.state.activeSourceId, 'selected');
    await controller.resolveForTrack(song);
    expect(controller.state.isUserEdited, isTrue);
  });

  test('手选尚未完成时调整单曲偏移，重播应保留新偏移', () async {
    await controller.resolveForTrack(song);
    await controller.setTrackOffsetMillis(100);
    final change = controller.selectCandidate(selected);
    await controller.setTrackOffsetMillis(300);
    expect(await change, isTrue);
    expect(controller.state.offsetSnapshot.trackOffsetMillis, 300);
    await controller.resolveForTrack(song);
    expect(controller.state.offsetSnapshot.trackOffsetMillis, 300);
  });
}
