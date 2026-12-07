import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_lyrics/feature_lyrics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/lyrics_test_helpers.dart';

const _title = '65535';
const _localArtist = '中川翔子 (Shoko Nakagawa)';
const _targetArtist = '中川 翔子';
const _coverArtist = '合成翻唱歌手';
const _lines = '[00:01.00]合成词第一行\n[00:08.00]合成词第二行\n[00:16.00]合成词第三行';
const _coverLines = '[00:01.00]翻唱测试第一行\n[00:08.00]翻唱测试第二行\n[00:16.00]翻唱测试第三行';
const _race = LyricRaceEngine(
  firstPaintGrace: Duration.zero,
  lowConfidencePaintAfter: Duration(milliseconds: 100),
  deadline: Duration(seconds: 2),
);

Map<String, Object> _lr(int id, String performer, String lines) => {
  'id': id,
  'trackName': _title,
  'artistName': performer,
  'duration': 193,
  'syncedLyrics': lines,
};

LyricResolveRequest _request(String artist) => LyricResolveRequest(
  trackKey: 'sample-recording',
  query: LyricSearchQuery(title: _title, artist: artist, durationSeconds: 193),
);

LyricCandidate _candidate(
  String artist, {
  String id = 'candidate',
  double duration = 193,
  String title = _title,
  LyricSource source = LyricSource.lrclib,
}) => LyricCandidate(
  source: source,
  sourceId: id,
  title: title,
  artist: artist,
  durationSeconds: duration,
  lrcContent: _lines,
);

FakeLyricCandidateSource _source(LyricCandidate candidate) =>
    FakeLyricCandidateSource(
      label: '合成',
      streamBuilder: (_) => Stream.value(candidate),
    );

void main() {
  for (final malformed in [false, true]) {
    test(
      malformed
          ? 'ORD-LYRIC-EDGE 后续搜索 JSON 损坏时保留手动候选'
          : 'ORD-LYRIC-EDGE 后续搜索超时时保留手动候选',
      () async {
        final fake = FakeLyricHttpTransport(
          (_, uri, headers, body) => switch (uri.path) {
            '/api/get' => FakeLyricHttpTransport.jsonResponse(
              _lr(42, _coverArtist, _coverLines),
            ),
            '/api/search' when malformed => FakeLyricHttpTransport.utf8Response(
              '{"broken":',
              statusCode: 200,
            ),
            '/api/search' => throw TimeoutException('合成搜索因超时未返回'),
            _ => throw StateError('不应请求其他地址'),
          },
        );
        final request = _request('中川翔子');
        final resolver = LyricsResolver(
          raceEngine: _race,
          sourcesFactory: () async => [
            LrclibCandidateSource(LrclibLyricProvider(fake)),
          ],
        );

        final auto = await resolver.resolve(request);
        expect(auto.sourceId, isEmpty);
        expect(auto.lrcDocument, isNull);

        final manual = await resolver.searchCandidatesManual(request.query);
        expect(fake.requestedUris.map((uri) => uri.path), [
          '/api/get',
          '/api/search',
          '/api/get',
          '/api/search',
        ]);
        expect(manual.map((item) => item.candidate.sourceId), ['42']);
        final recovered = manual.single.candidate;
        expect(recovered.lrcContent, contains('翻唱测试第二行'));
        expect(
          LyricCandidateScorer.identityEvidence(request.query, recovered),
          LyricIdentityEvidence.manualOnly,
        );
      },
    );
  }

  test('ORD-LYRIC-EDGE 现场和版本括注不是歌手别名', () async {
    for (final annotation in [
      'Live Version',
      'Acoustic Version',
      'Full Version',
      '现场版',
    ]) {
      final localArtist = annotation == '现场版'
          ? 'Shoko Nakagawa ($annotation)'
          : '中川翔子 ($annotation)';
      final candidate = _candidate(annotation, id: 'annotation-only');
      final request = _request(localArtist);
      final resolver = LyricsResolver(
        raceEngine: _race,
        sourcesFactory: () async => [_source(candidate)],
      );
      expect(
        LyricCandidateScorer.identityEvidence(request.query, candidate),
        LyricIdentityEvidence.manualOnly,
        reason: annotation,
      );
      expect((await resolver.resolve(request)).sourceId, isEmpty);
    }
    final request = _request('中川翔子 (Shoko Nakagawa) / Guest Singer');
    final known = _candidate('Guest Singer / Shoko Nakagawa', id: 'trusted');
    expect(
      LyricCandidateScorer.identityEvidence(request.query, known),
      LyricIdentityEvidence.confirmed,
    );
    expect(
      LyricCandidateScorer.identityEvidence(
        request.query,
        _candidate('Shoko Nakagawa'),
      ),
      LyricIdentityEvidence.manualOnly,
    );
  });

  test('ORD-LYRIC-BOUNDARY 有精确候选也不隐藏未知搜索异常', () async {
    final unexpected = StateError('合成的程序错误');
    final fake = FakeLyricHttpTransport(
      (_, uri, headers, body) => switch (uri.path) {
        '/api/get' => FakeLyricHttpTransport.jsonResponse(
          _lr(42, _coverArtist, _coverLines),
        ),
        '/api/search' => throw unexpected,
        _ => throw StateError('不应请求其他地址'),
      },
    );
    await expectLater(
      LrclibLyricProvider(fake).fetchCandidates(_request('中川翔子').query),
      throwsA(same(unexpected)),
    );
  });

  test('ORD-LYRIC-BOUNDARY 没有精确候选时保留响应格式错误', () async {
    final fake = FakeLyricHttpTransport(
      (_, uri, headers, body) => switch (uri.path) {
        '/api/get' => FakeLyricHttpTransport.utf8Response('', statusCode: 404),
        '/api/search' => FakeLyricHttpTransport.utf8Response(
          '{"broken":',
          statusCode: 200,
        ),
        _ => throw StateError('不应请求其他地址'),
      },
    );
    await expectLater(
      LrclibLyricProvider(fake).fetchCandidates(_request('中川翔子').query),
      throwsFormatException,
    );
  });

  testWidgets('数字正标题的可信歌手别名经过自动检索后真正显示歌词', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final fake = FakeLyricHttpTransport(
      (_, uri, headers, body) => FakeLyricHttpTransport.jsonResponse(
        uri.path.endsWith('/get')
            ? _lr(17, 'Shoko Nakagawa', _lines)
            : [_lr(17, 'Shoko Nakagawa', _lines)],
      ),
    );
    final controller = LyricDisplayController(
      resolver: LyricsResolver(
        sourcesFactory: () async => [
          LrclibCandidateSource(LrclibLyricProvider(fake)),
        ],
        cacheRepository: StorageLyricCacheRepository.fromBundle(db),
        raceEngine: _race,
      ),
      preferencesStore: LyricsPreferencesStore(ScopedPrefsStore(db.userState)),
    );
    addTearDown(controller.dispose);
    await tester.runAsync(
      () => controller.resolveForTrack(
        const LyricTrackQuery(
          trackKey: 'ordinary-numeric',
          title: _title,
          artist: _localArtist,
          durationSeconds: 193,
        ),
      ),
    );
    await tester.pumpWidget(
      wrapLyricsTestApp(
        child: SizedBox(
          width: 500,
          height: 460,
          child: ImmersiveLyricsViewport(
            itemId: 'ordinary-numeric',
            controller: controller,
          ),
        ),
      ),
    );
    expect(fake.requestedUris.first.queryParameters['track_name'], _title);
    expect(fake.requestedUris.first.queryParameters['duration'], '193');
    expect(controller.state.activeSourceId, '17');
    controller.updatePlaybackPosition(
      const Duration(seconds: 9),
      isPlaying: false,
    );
    await tester.pump();
    expect(find.text('合成词第二行', findRichText: true), findsWidgets);
    expect(find.text('当前曲目暂无同步歌词'), findsNothing);
    expect(controller.state.activeLyricIndex, 1);
  });

  test('同名同长度翻唱精确返回不应吞掉可采用的搜索候选', () async {
    final fake = FakeLyricHttpTransport(
      (_, uri, headers, body) => switch (uri.path) {
        '/api/get' => FakeLyricHttpTransport.jsonResponse(
          _lr(1, _coverArtist, _coverLines),
        ),
        '/api/search' => FakeLyricHttpTransport.jsonResponse([
          _lr(2, _targetArtist, _lines),
        ]),
        _ => throw StateError('不应请求其他地址'),
      },
    );
    final resolver = LyricsResolver(
      raceEngine: _race,
      sourcesFactory: () async => [
        LrclibCandidateSource(LrclibLyricProvider(fake)),
      ],
    );
    final result = await resolver.resolve(_request('中川翔子'));
    expect(fake.requestedUris.map((u) => u.path), ['/api/get', '/api/search']);
    expect(result.sourceId, '2');
    expect(result.lrcDocument, isNotNull);
    final candidates = await resolver.searchCandidatesManual(
      _request('中川翔子').query,
    );
    expect(
      candidates.map((c) => c.candidate.sourceId),
      containsAll(['1', '2']),
    );
  });

  test('专名等价仍要求全部演唱者、可信括注、同版本和原时长门槛', () async {
    final cases = <(String, LyricCandidate, bool)>[
      (_localArtist, _candidate(_targetArtist), true),
      (_localArtist, _candidate('Shoko Nakagawa'), true),
      ('Shoko Nakagawa (中川翔子)', _candidate(_targetArtist), true),
      (
        '$_localArtist / Guest Singer',
        _candidate('Guest Singer / Shoko Nakagawa'),
        true,
      ),
      ('$_localArtist / Guest Singer', _candidate('Shoko Nakagawa'), false),
      (_localArtist, _candidate('Shoko Nakagawa / Guest Singer'), false),
      (_localArtist, _candidate(_coverArtist), false),
      ('中川翔子', _candidate('Other Singer (中川翔子)'), false),
      ('原唱者 (另一位歌手)', _candidate('另一位歌手'), false),
      (_localArtist, _candidate('Shoko Nakagawa', duration: 196), false),
      (
        _localArtist,
        _candidate('Shoko Nakagawa', title: '65535 (Live)'),
        false,
      ),
      ('', _candidate(_targetArtist), false),
    ];
    for (final (local, candidate, accepted) in cases) {
      final resolver = LyricsResolver(
        raceEngine: _race,
        sourcesFactory: () async => [_source(candidate)],
      );
      final result = await resolver.resolve(_request(local));
      expect(
        result.sourceId,
        accepted ? candidate.sourceId : '',
        reason: [
          local,
          candidate.artist,
          candidate.title,
          candidate.durationSeconds,
        ].join(' / '),
      );
    }
  });

  test('无本地歌曲身份时同上游歌词仍不可自动采用，手选与时间轴偏移可重进', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final repo = StorageLyricCacheRepository.fromBundle(db);
    final chosen = _candidate(
      _targetArtist,
      id: 'manual-pick',
      source: LyricSource.netease,
    );
    final resolver = LyricsResolver(
      cacheRepository: repo,
      raceEngine: _race,
      sourcesFactory: () async => [
        _source(chosen),
        _source(
          _candidate(
            _targetArtist,
            id: 'manual-pick',
            source: LyricSource.amll,
          ),
        ),
      ],
    );
    final request = _request('');
    expect((await resolver.resolve(request)).sourceId, isEmpty);
    final manual = await resolver.applyManualCandidate(
      trackKey: request.trackKey,
      selected: ScoredLyricCandidate(chosen, 1.0),
    );
    expect(manual?.sourceId, 'manual-pick');
    await resolver.saveTrackOffset(request.trackKey, offsetMillis: 350);
    final replay = await resolver.resolve(request);
    expect(replay.sourceId, 'manual-pick');
    expect(replay.userEdited, isTrue);
    expect(replay.userOffsetLocked, isTrue);
    expect(replay.trackOffsetMillis, 350);
  });

  test('旧曲晚到不会改掉已切到新曲的内嵌歌词', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final pendingCandidate = Completer<LyricCandidate>();
    final started = Completer<void>();
    final controller = LyricDisplayController(
      resolver: LyricsResolver(
        raceEngine: _race,
        sourcesFactory: () async => [
          FakeLyricCandidateSource(
            label: '旧曲迟到',
            streamBuilder: (_) {
              started.complete();
              return Stream.fromFuture(pendingCandidate.future);
            },
          ),
        ],
      ),
      preferencesStore: LyricsPreferencesStore(ScopedPrefsStore(db.userState)),
    );
    addTearDown(controller.dispose);
    final old = controller.resolveForTrack(
      const LyricTrackQuery(
        trackKey: 'old-numeric',
        title: _title,
        artist: '中川翔子',
        durationSeconds: 193,
      ),
    );
    await started.future;
    await controller.resolveForTrack(
      const LyricTrackQuery(
        trackKey: 'new-track',
        title: '新曲',
        artist: '另一个标签',
        durationSeconds: 193,
        embeddedLrcText: _lines,
      ),
    );
    pendingCandidate.complete(_candidate('中川翔子'));
    await old;
    await pumpEventQueue();
    expect(controller.state.activeQuery?.trackKey, 'new-track');
    expect(controller.state.activeSourceId, 'embedded');
    expect(controller.state.lrcDocument, isNotNull);
  });

  test('零时长或缺失身份的失败不会污染后续补全标签的自动匹配', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final repo = StorageLyricCacheRepository.fromBundle(db);
    final resolver = LyricsResolver(
      cacheRepository: repo,
      raceEngine: _race,
      sourcesFactory: () async => [_source(_candidate('中川翔子'))],
    );

    final initial = await resolver.resolve(
      LyricResolveRequest(
        trackKey: 'untagged-65535',
        query: LyricSearchQuery(title: _title, artist: '', durationSeconds: 0),
      ),
    );
    expect(initial.sourceId, isEmpty);

    final enriched = await resolver.resolve(
      LyricResolveRequest(
        trackKey: 'untagged-65535',
        query: LyricSearchQuery(
          title: _title,
          artist: '中川翔子',
          album: '65535',
          durationSeconds: 193,
        ),
      ),
    );
    expect(enriched.sourceId, 'candidate');
    expect(enriched.lrcDocument, isNotNull);
  });

  test('Bangumi 关联音乐专辑标题可辅助无歌手单曲通过同专辑身份匹配', () async {
    final resolver = LyricsResolver(
      raceEngine: _race,
      bangumiMusicTracksLoader: (_) async => const [
        BangumiMusicTrack(
          subjectId: 441234,
          subjectTitle: '65535',
          relation: '片头曲',
          trackNumber: 1,
          title: '65535',
        ),
      ],
      sourcesFactory: () async => [
        _source(
          const LyricCandidate(
            source: LyricSource.netease,
            sourceId: 'ncm-65535',
            title: '65535',
            artist: '中川翔子',
            album: '65535',
            durationSeconds: 193,
            lrcContent: _lines,
            hasWordTiming: true,
          ),
        ),
      ],
    );
    final outcome = await resolver.resolve(
      LyricResolveRequest(
        trackKey: 'bgm-album-65535',
        bangumiSubjectId: 441234,
        query: LyricSearchQuery(
          title: _title,
          artist: '',
          album: '16bit的感动',
          durationSeconds: 193,
        ),
      ),
    );
    expect(outcome.sourceId, 'ncm-65535');
    expect(outcome.lrcDocument, isNotNull);
  });
}
