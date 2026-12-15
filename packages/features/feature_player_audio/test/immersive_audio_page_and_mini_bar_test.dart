import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart'
    show kSecondaryMouseButton, PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'test_fakes.dart';

class _QueueTestController implements AudioPlaybackController {
  _QueueTestController(this.snapshot, this.playingListenable);

  @override
  final AudioPlaybackSnapshot snapshot;
  @override
  final ValueListenable<bool> playingListenable;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CountedQueue extends UnmodifiableListView<AudioQueueItem> {
  _CountedQueue(super.source);

  int reads = 0;

  @override
  AudioQueueItem operator [](int index) {
    reads++;
    return super[index];
  }
}

Widget _wrapWithApp(Widget child, {ThemeData? theme}) {
  return MaterialApp(
    theme: theme ?? KonataTheme.darkTheme(),
    home: Scaffold(body: child),
  );
}

/// 以同一可用舞台在验收基线的净边长作参照；只量实际正面与倒影，不含阴影外扩。
void _expectScaledCover(WidgetTester tester, {required bool dual}) {
  final stage = tester.getSize(
    find.byType(dual ? DesktopAudioDualStage : PortraitPhoneAudioStage),
  );
  final artwork = find
      .descendant(
        of: find.byType(ImmersiveCoverWithReflection),
        matching: find.byType(AudioCoverArtworkView),
      )
      .first;
  final face = tester.getRect(artwork);
  final reflection = tester.getRect(
    find.byKey(const ValueKey('immersive_cover_reflection')),
  );
  final double baseline;
  if (dual) {
    final gap = (stage.width * .032).clamp(22.0, 48.0);
    final inset = (stage.width * .038).clamp(24.0, 52.0);
    baseline = math.min(
      460,
      math.min(
        (stage.width - 2 * inset - gap) * .46,
        (stage.height - 20) / 1.24,
      ),
    );
  } else {
    final wide = stage.width >= 600;
    baseline = math.min(
      wide ? 460 : 380,
      math.min(stage.width - (wide ? 96 : 48), (stage.height - 16) / 1.2),
    );
  }
  final expected = baseline * .85;
  expect(face.width, closeTo(expected, .01));
  expect(face.height, closeTo(expected, .01));
  expect(reflection.width, closeTo(expected, .01));
  expect(reflection.height, closeTo(expected * (dual ? .24 : .2), .01));
  expect(reflection.left, closeTo(face.left, .01));
  expect(reflection.top, closeTo(face.bottom, .01));
}

Future<void> _captureAudioStage(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_AUDIO_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('audio_capture')),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      Directory(root).createSync(recursive: true);
      File('$root/$name.png').writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  });
}

final class _RelaySpy implements DesktopRelayGateway {
  final requests = <ExternalAudioAlbumRelayRequest>[];
  ExternalAudioProgressCallback? progress;
  bool missing = true;
  bool failLaunch = false;
  int stops = 0;

  @override
  Future<LaunchPlaybackResult> launchAudioAlbum(
    ExternalAudioAlbumRelayRequest request, {
    ExternalAudioProgressCallback? onTrackProgress,
  }) async {
    requests.add(request);
    progress = onTrackProgress;
    if (missing && !request.allowWithoutBeefweb) {
      return const LaunchPlaybackResult(
        launched: false,
        requiresBeefwebPrompt: true,
        message: '需要 Beefweb',
      );
    }
    if (failLaunch) {
      return const LaunchPlaybackResult(launched: false, message: '启动失败');
    }
    if (!missing) {
      await onTrackProgress?.call(
        request.initialTrack,
        17,
        60,
        isCompleted: false,
        isFinal: false,
      );
    }
    return const LaunchPlaybackResult(launched: true, message: '已移交外部播放器');
  }

  @override
  Future<void> stopActiveExternalAudioSession({int beefwebPort = 8880}) async {
    stops++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

double _contrast(Color a, Color b) {
  final x = Color.alphaBlend(a, b).computeLuminance();
  final y = b.computeLuminance();
  return x > y ? (x + .05) / (y + .05) : (y + .05) / (x + .05);
}

void main() {
  ({
    KonataDatabaseBundle db,
    ScopedPrefsStore store,
    AudioPlaybackPreferences prefsRepo,
    UnifiedPlaybackEngine engine,
    AudiophileSafetyCoordinator safetyCoordinator,
    List<FakeLibMpvClient> clients,
    AudioPlaybackController controller,
  })
  createHarness({
    bool withLibrary = false,
    PlaybackHostWindowPort windowPort = const NoopPlaybackHostWindowPort(),
    LyricDisplayPort? lyricPort,
    DesktopRelayGateway? relay,
    Map<String, Uint8List> extraFiles = const {},
  }) {
    final db = KonataDatabaseBundle.openInMemory();
    final store = ScopedPrefsStore(db.userState);
    final prefsRepo = AudioPlaybackPreferences(store: store);
    final engine = UnifiedPlaybackEngine();
    final safetyCoordinator = AudiophileSafetyCoordinator(
      engine: engine,
      isWindowsOverride: true,
    );
    final clients = <FakeLibMpvClient>[];
    final files = <String, Uint8List>{
      'CD/01. First Song.flac': Uint8List.fromList([1, 2, 3]),
      'CD/02. Second Song.flac': Uint8List.fromList([4, 5, 6]),
      ...extraFiles,
    };
    final controller = AudioPlaybackController(
      preferences: prefsRepo,
      assets: AudioPlaybackAssets(),
      engine: engine,
      safetyCoordinator: safetyCoordinator,
      gatewayFactory: FakeGatewayFactory(files),
      streamBridge: FakeStreamBridge(),
      windowPort: windowPort,
      lyricPort: lyricPort,
      desktopRelayGateway: relay,
      database: withLibrary ? db : null,
      playbackRecordDao: db.userState.playbackRecords,
      isWindowsOverride: true,
      mpvClientFactoryOverride: () {
        final c = FakeLibMpvClient();
        clients.add(c);
        return c;
      },
    );
    return (
      db: db,
      store: store,
      prefsRepo: prefsRepo,
      engine: engine,
      safetyCoordinator: safetyCoordinator,
      clients: clients,
      controller: controller,
    );
  }

  group('音频断点归属', () {
    final work = makeTestWork();
    final alt = makeTestWork(id: 'alt');
    final source = makeTestSource();
    final original = makeTestCdVariant(
      id: 'v1',
      relativePath: 'CD/01. First Song.flac',
    );

    for (final when in ['预取前', '预取后', '正要切换', '仅改标题']) {
      test('预取归属 $when 媒体库变化后只接受仍存在的下一首', () async {
        final h = createHarness(withLibrary: true);
        addTearDown(() async {
          h.controller.dispose();
          await h.db.close();
        });
        final library = h.db.library;
        library.mediaSources.upsert(
          MediaSourceRecord(
            id: source.id,
            kind: source.kind,
            label: source.label,
            location: source.location,
          ),
        );
        library.works.upsert(work);
        final next = makeTestCdVariant(
          id: 'v2',
          relativePath: 'CD/02. Second Song.flac',
        );
        library.mediaVariants.upsert(original);
        library.mediaVariants.upsert(next);
        void changeFile() => library.mediaVariants.upsert(
          makeTestCdVariant(id: 'v2', relativePath: 'CD/03. Changed.flac'),
        );
        await h.controller.playCdCollection(
          work: work,
          variants: [original, next],
          sources: [source],
          initialVariant: original,
        );
        final client = h.clients.single;
        final initial = client.getPropertyInt64('playlist/0/id')!;
        if (when == '预取前') changeFile();
        client.emitEvent(MpvStartFileEvent(initial));
        client.emitEvent(const MpvFileLoadedEvent());
        await pumpEventQueue();
        if (when != '预取前') {
          expect(client.getPropertyInt64('playlist-count'), 2);
          final appended = client.getPropertyInt64('playlist/1/id')!;
          if (when == '仅改标题') {
            library.works.upsert(makeTestWork(title: '新名'));
          } else {
            changeFile();
          }
          if (when == '正要切换') {
            client.emitEvent(MpvStartFileEvent(appended));
            client.emitEvent(const MpvFileLoadedEvent());
            client.emitTimePos(30);
          }
          await pumpEventQueue();
        }
        if (when == '仅改标题') {
          expect(client.getPropertyInt64('playlist-count'), 2);
          expect(h.engine.prefetchStreamLease, isNotNull);
        } else {
          expect(client.getPropertyInt64('playlist-count'), 1);
          expect(h.engine.prefetchStreamLease, isNull);
          expect(h.controller.snapshot.currentItem?.variantId, original.id);
          expect(h.db.userState.playbackRecords.listRecent(), isEmpty);
        }
      });
    }

    for (final external in [false, true]) {
      for (final change in [
        '删除作品',
        '转移文件',
        '改名换路径',
        '切换源',
        '切换账号',
        '原编号冲突',
        '仅改标题',
        '回调混入其他列表',
      ]) {
        if (!external && change == '回调混入其他列表') continue;
        test('${external ? "外部" : "内置"}播放后$change', () async {
          final relay = _RelaySpy()..missing = false;
          final h = createHarness(relay: relay, withLibrary: true);
          addTearDown(() async {
            h.controller.dispose();
            await h.db.close();
          });
          final library = h.db.library;
          void saveSource({String? location, String? username}) =>
              library.mediaSources.upsert(
                MediaSourceRecord(
                  id: source.id,
                  kind: source.kind,
                  label: source.label,
                  location: location ?? source.location,
                  username: username,
                ),
              );
          saveSource();
          library.works.upsert(work);
          library.works.upsert(alt);
          library.mediaVariants.upsert(original);
          final records = h.db.userState.playbackRecords;
          final episode = EpisodeId('cd::v1');
          if (change == '原编号冲突') {
            records.upsert(
              PlaybackRecordEntity(
                id: 'cd::${work.id.value}::v1',
                workId: alt.id,
                episodeId: episode,
                variantId: original.id,
                playedAtMs: 1,
                positionSeconds: 8,
              ),
            );
          }
          if (external) {
            final result = await h.controller.relayCdCollectionToDesktop(
              work: work,
              variants: [original],
              sources: [source],
              initialVariant: original,
            );
            expect(result?.launched, isTrue);
            expect(
              records
                  .findLatestByEpisode(episode, workId: work.id)
                  ?.positionSeconds,
              17,
            );
          } else {
            await h.controller.playCdCollection(
              work: work,
              variants: [original],
              sources: [source],
              initialVariant: original,
            );
            final client = h.clients.single;
            client.emitDuration(100);
            client.emitTimePos(17);
            await pumpEventQueue();
            await h.controller.persistBeforeSuspend();
            expect(
              records
                  .findLatestByEpisode(episode, workId: work.id)
                  ?.positionSeconds,
              17,
            );
          }

          switch (change) {
            case '删除作品':
              library.works.softDelete(work.id, deletedAtMs: 200);
            case '转移文件':
              library.mediaVariants.upsert(
                makeTestCdVariant(
                  id: 'v1',
                  relativePath: original.relativePath,
                  workId: alt.id.value,
                ),
              );
            case '改名换路径':
              library.mediaVariants.upsert(
                makeTestCdVariant(id: 'v1', relativePath: 'CD/other.flac'),
              );
            case '切换源':
              saveSource(location: 'https://replacement.invalid/cd');
            case '切换账号':
              saveSource(username: 'another');
            case '仅改标题':
              library.works.upsert(makeTestWork(title: '新歌名'));
          }
          if (external) {
            final originalTrack = relay.requests.single.initialTrack;
            await relay.progress!(
              change != '回调混入其他列表'
                  ? originalTrack
                  : ExternalAudioTrackDescriptor(
                      recordId: 'alien',
                      episodeId: EpisodeId('cd::elsewhere'),
                      variant: makeTestCdVariant(
                        id: 'elsewhere',
                        relativePath: 'CD/other.flac',
                      ),
                      title: 'other',
                      performer: '',
                      albumTitle: '',
                      trackNumber: 1,
                      isCueSubtrack: false,
                    ),
              42,
              100,
              isCompleted: false,
              isFinal: true,
            );
          } else {
            h.clients.single.emitTimePos(42);
            await pumpEventQueue();
            await h.controller.stopAndClose();
          }
          expect(
            records
                .findLatestByEpisode(episode, workId: work.id)
                ?.positionSeconds,
            ['原编号冲突', '仅改标题'].contains(change) ? 42 : 17,
          );
          expect(
            records
                .findLatestByEpisode(episode, workId: alt.id)
                ?.positionSeconds,
            change == '原编号冲突' ? 8 : null,
          );
          expect(
            records.findLatestByEpisode(EpisodeId('cd::elsewhere')),
            isNull,
          );
        });
      }
    }
  });

  test('多文件清单 外部接力按清单中的独立文件和时间轴选择曲目', () async {
    final relay = _RelaySpy()..missing = false;
    const cueText = '''
FILE "Disc1/track.flac" WAVE
  TRACK 01 AUDIO
    INDEX 01 00:00:00
FILE "Disc2/track.flac" WAVE
  TRACK 02 AUDIO
    INDEX 01 00:10:00
''';
    final h = createHarness(
      relay: relay,
      extraFiles: {'CD/Set.cue': Uint8List.fromList(cueText.codeUnits)},
    );
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final cue = makeTestCdVariant(id: 'set', relativePath: 'CD/Set.cue');
    final variants = [
      cue,
      for (final id in [1, 2])
        makeTestCdVariant(
          id: 'file-$id',
          relativePath: 'CD/Disc$id/track.flac',
        ),
    ];
    final result = await h.controller.relayCdCollectionToDesktop(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
      initialVariant: cue,
      initialCueTrackIndex: 2,
      startPositionSeconds: 4,
    );
    expect(result?.launched, isTrue);
    final session = relay.requests.single;
    expect(session.initialTrackIndex, 1);
    expect(session.tracks.first.cueEndSeconds, isNull);
    expect(session.initialTrack.variant.id, variants.last.id);
    expect(session.initialTrack.cueStartSeconds, 10);
    expect(session.exactStartSeconds, 4);
    final history = h.db.userState.playbackRecords.listRecent().single;
    expect(history.variantId, cue.id);
    expect(history.episodeId, EpisodeId('cd::set#cue:2'));
  });

  test('默认外部音频直接接力，无内置客户端且保留选中轨及断点', () async {
    final relay = _RelaySpy()..missing = false;
    final h = createHarness(relay: relay);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final variants = [
      makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
    ];
    final result = await h.controller.relayCdCollectionToDesktop(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
      initialVariant: variants.last,
      startPositionSeconds: 8,
    );
    expect(result?.launched, isTrue);
    expect(h.clients, isEmpty);
    expect(h.controller.activeListenable.value, isFalse);
    final request = relay.requests.single;
    expect(request.tracks.length, 2);
    expect(request.initialTrack.variant.id.value, 'v2');
    expect(request.exactStartSeconds, 8);
    expect(
      h.db.userState.playbackRecords
          .listAllWithTombstones()
          .single
          .positionSeconds,
      17,
    );
  });

  test('直接接力仅选同源同专辑的普通音轨，编号保留在原队列中的位置', () async {
    final relay = _RelaySpy()..missing = false;
    final h = createHarness(relay: relay);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final variants = [
      makeTestCdVariant(id: 'other', relativePath: 'CD/A/01.flac'),
      makeTestCdVariant(id: 'first', relativePath: 'CD/B/01.flac'),
      makeTestCdVariant(
        id: 'remote',
        relativePath: 'CD/B/02.flac',
        sourceId: 'other',
      ),
      makeTestCdVariant(id: 'cue', relativePath: 'CD/B/03.cue'),
      makeTestCdVariant(id: 'paired', relativePath: 'CD/B/03.flac'),
      makeTestCdVariant(id: 'last', relativePath: 'CD/B/04.flac'),
    ];
    final result = await h.controller.relayCdCollectionToDesktop(
      work: makeTestWork(),
      variants: variants,
      sources: [
        makeTestSource(),
        makeTestSource(id: 'other'),
      ],
      initialVariant: variants.last,
    );
    expect(result?.launched, isTrue);
    final request = relay.requests.single;
    expect(request.tracks.map((t) => t.variant.id.value), ['first', 'last']);
    expect(request.tracks.map((t) => t.trackNumber), [2, 5]);
    expect(request.initialTrackIndex, 1);
    expect(request.initialTrack.recordId, endsWith('::last'));
    expect(h.clients, isEmpty);
  });

  test('默认外部音频缺组件及启动失败不创建新解码会话', () async {
    final relay = _RelaySpy();
    final h = createHarness(relay: relay);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final variants = [
      makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
    ];
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
    );
    await h.controller.setPlaying(true);
    final result = await h.controller.relayCdCollectionToDesktop(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
      initialVariant: variants.last,
    );
    expect(result?.requiresBeefwebPrompt, isTrue);
    expect(h.clients.length, 1);
    expect(h.controller.playingListenable.value, isTrue);
    expect(
      h.controller.snapshotListenable.value.currentItem?.variant.id.value,
      'v1',
    );
    relay.missing = false;
    relay.failLaunch = true;
    final failed = await h.controller.relayCdCollectionToDesktop(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
      initialVariant: variants.last,
    );
    expect(failed?.launched, isFalse);
    expect(h.clients.length, 1);
    expect(h.controller.playingListenable.value, isTrue);
    final invalid = await h.controller.relayCdCollectionToDesktop(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
      initialVariant: variants.last,
      initialCueTrackIndex: 9,
    );
    expect(invalid?.launched, isFalse);
    expect(relay.requests.length, 2);
    expect(h.controller.playingListenable.value, isTrue);
  });

  test('外部接力只更新当前作品导入的音轨断点，不动另一部作品同名标识', () async {
    final relay = _RelaySpy()..missing = false;
    final h = createHarness(relay: relay);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final records = h.db.userState.playbackRecords;
    final track = makeTestCdVariant(
      id: 'v1',
      relativePath: 'CD/01. Track.flac',
    );
    for (final other in [false, true]) {
      records.upsert(
        PlaybackRecordEntity(
          id: other ? 'other' : 'imported',
          canonicalKey: other ? 'other-key' : 'imported-key',
          workId: other ? WorkId('another') : makeTestWork().id,
          episodeId: EpisodeId('cd::v1'),
          variantId: track.id,
          playedAtMs: other ? 200 : 100,
          positionSeconds: 9,
        ),
      );
    }
    final result = await h.controller.relayCdCollectionToDesktop(
      work: makeTestWork(),
      variants: [track],
      sources: [makeTestSource()],
      initialVariant: track,
    );
    expect(result?.launched, isTrue);
    expect(
      {
        for (final r in records.listRecent())
          r.id: (r.canonicalKey, r.positionSeconds),
      },
      {'other': ('other-key', 9), 'imported': ('imported-key', 17)},
    );
  });

  test('专辑接力保留真实曲目身份及独立进度，失败恢复内置会话', () async {
    final relay = _RelaySpy()
      ..missing = false
      ..failLaunch = true;
    final h = createHarness(relay: relay);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final variants = [
      makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
    ];
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
      initialVariant: variants[1],
      startPositionSeconds: 8,
    );
    await h.controller.setPlaying(true);
    final failed = await h.controller.relayActiveToDesktop();
    expect(failed?.launched, isFalse);
    expect(h.controller.playingListenable.value, isTrue);
    expect(h.controller.activeListenable.value, isTrue);
    relay.failLaunch = false;
    final success = await h.controller.relayActiveToDesktop();
    expect(success?.launched, isTrue);
    expect(h.controller.activeListenable.value, isFalse);
    final request = relay.requests.last;
    expect(request.tracks.length, 2);
    expect(request.initialTrack.variant.id.value, 'v2');
    expect(request.initialTrackIndex, 1);
    final records = h.db.userState.playbackRecords.listAllWithTombstones();
    expect(
      records.singleWhere((r) => r.variantId.value == 'v2').positionSeconds,
      17,
    );
    await relay.progress!(
      request.tracks.first,
      23,
      60,
      isCompleted: false,
      isFinal: false,
    );
    expect(
      h.db.userState.playbackRecords
          .listAllWithTombstones()
          .singleWhere((r) => r.variantId.value == 'v1')
          .positionSeconds,
      23,
    );
    final oldProgress = relay.progress!;
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: variants,
      sources: [makeTestSource()],
    );
    expect(relay.stops, 1);
    await oldProgress(
      request.tracks[1],
      44,
      60,
      isCompleted: false,
      isFinal: true,
    );
    expect(
      h.db.userState.playbackRecords
          .listAllWithTombstones()
          .singleWhere((r) => r.variantId.value == 'v2')
          .positionSeconds,
      17,
    );
  });

  for (final mismatched in [false, true]) {
    test('CUE 接力 ${mismatched ? "拒绝错误物理文件关联" : "保留分轨身份与相对时间"}', () async {
      final relay = _RelaySpy()..missing = false;
      final cue =
          '''
TITLE "Audit Album"
FILE "album.flac" WAVE
  TRACK 01 AUDIO
    TITLE "First"
    INDEX 01 00:00:00
${mismatched ? 'FILE "other.flac" WAVE' : ''}
  TRACK 02 AUDIO
    TITLE "Second"
    INDEX 01 00:30:00
''';
      final h = createHarness(
        relay: relay,
        extraFiles: {
          'CD/album.cue': Uint8List.fromList(cue.codeUnits),
          'CD/album.flac': Uint8List.fromList([1, 2, 3]),
        },
      );
      addTearDown(() async {
        h.controller.dispose();
        await h.db.close();
      });
      final audio = makeTestCdVariant(
        id: 'album',
        relativePath: 'CD/album.flac',
      );
      final manifest = makeTestCdVariant(
        id: 'cue',
        relativePath: 'CD/album.cue',
      );
      await h.controller.playCdCollection(
        work: makeTestWork(),
        variants: [audio, manifest],
        sources: [makeTestSource()],
        initialVariant: manifest,
        initialCueTrackIndex: 2,
        startPositionSeconds: 8,
      );
      final before = h.controller.snapshotListenable.value;
      expect(before.currentItem?.cueTrackIndex, 2);
      expect(before.currentItem?.startSeconds, 30);
      final result = await h.controller.relayActiveToDesktop();
      if (mismatched) {
        expect(result?.launched, isFalse);
        expect(relay.requests, isEmpty);
        expect(h.controller.activeListenable.value, isTrue);
      } else {
        expect(result?.launched, isTrue);
        final request = relay.requests.single;
        expect(request.initialTrackIndex, 1);
        expect(request.tracks.length, 2);
        expect(request.parsedCueSheet?.tracks.length, 2);
        expect(request.initialTrack.cueStartSeconds, 30);
        expect(request.initialTrack.recordId, endsWith('album#cue:2'));
        expect(request.initialTrack.variant.id.value, 'album');
        expect(request.exactStartSeconds, closeTo(8, 0.1));
        expect(
          h.db.userState.playbackRecords
              .listAllWithTombstones()
              .singleWhere((r) => r.id == request.initialTrack.recordId)
              .positionSeconds,
          17,
        );
        expect(h.controller.activeListenable.value, isFalse);
      }
    });
  }

  testWidgets('外部接力缺组件提示取消及显式降级', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final relay = _RelaySpy();
    final h = createHarness(relay: relay);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    await h.controller.setPlaying(true);
    await tester.pumpWidget(
      _wrapWithApp(
        ImmersiveAudioPage(
          controller: h.controller,
          paletteCache: ArtworkPaletteCache(),
          alignmentCache: SmartCoverAlignmentCache(),
          desktopRelayAvailable: true,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    final button = find.byKey(const ValueKey('audio_top_external_relay'));
    expect(button, findsOneWidget);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Foobar2000 未安装 Beefweb'), findsOneWidget);
    expect(relay.requests.single.tracks.length, 2);
    expect(relay.requests.single.allowWithoutBeefweb, isFalse);
    expect(h.controller.playingListenable.value, isTrue);
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(h.controller.activeListenable.value, isTrue);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('仅启动播放器'));
    for (var i = 0; i < 30 && h.controller.activeListenable.value; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      // 原生句柄释放涉及真实异步队列，推进真实事件循环后再刷新测试帧。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(relay.requests.length, 3);
    expect(relay.requests.last.allowWithoutBeefweb, isTrue);
    expect(h.controller.activeListenable.value, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空闲音频安全弹窗显示检测拒绝和重新锁定结果', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    await tester.pumpWidget(
      _wrapWithApp(
        SingleChildScrollView(
          child: SettingsAudioPanel(
            preferences: h.prefsRepo,
            controller: h.controller,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('硬件核验与解锁'));
    await tester.pumpAndSettle();
    final unlock = find.widgetWithText(KonataPillButton, '解锁当次会话满幅输出');
    expect(tester.widget<KonataPillButton>(unlock).onPressed, isNull);
    final feedback = find.byKey(const ValueKey('audio_safety_action_feedback'));
    await tester.tap(find.text('检测当前硬件直通链路'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(feedback).data, contains('未检测到正在运行的音频会话'));
    await tester.tap(find.text('恢复并重新锁定 -12 dBFS 安全天花板'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(feedback).data, contains('安全门锁已恢复'));
    expect(h.prefsRepo.read().audiophileSafetyLimiterEnabled, isTrue);
    expect(tester.widget<KonataPillButton>(unlock).onPressed, isNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('模拟独占输出的安全弹窗检测、解锁与重锁均反馈实际滤镜状态', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    h.prefsRepo.update((p) => p.copyWith(exclusiveAudioOutput: true));
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    await tester.pumpWidget(
      _wrapWithApp(
        SingleChildScrollView(
          child: SettingsAudioPanel(
            preferences: h.prefsRepo,
            controller: h.controller,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('硬件核验与解锁'));
    await tester.pumpAndSettle();
    final unlock = find.widgetWithText(KonataPillButton, '解锁当次会话满幅输出');
    final feedback = find.byKey(const ValueKey('audio_safety_action_feedback'));
    final mpv = h.clients.single;
    expect(tester.widget<KonataPillButton>(unlock).onPressed, isNull);
    expect(
      mpv.currentAf,
      contains(AudiophileSafetyPolicy.postDspSafetyLimiterFilter),
    );
    await tester.tap(find.text('检测当前硬件直通链路'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(feedback).data, contains('缺少当前设备的物理电平核验'));
    expect(tester.widget<KonataPillButton>(unlock).onPressed, isNull);
    h.safetyCoordinator.setBackendMeterVerified(
      true,
      deviceFingerprint: 'win:wasapi-exclusive',
    );
    await tester.tap(find.text('检测当前硬件直通链路'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(feedback).data, contains('已有独立电平核验'));
    expect(tester.widget<KonataPillButton>(unlock).onPressed, isNotNull);
    await tester.tap(unlock);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(feedback).data, contains('本次会话已解锁'));
    expect(mpv.currentAf, isEmpty);
    expect(h.prefsRepo.read().audiophileSafetyLimiterEnabled, isTrue);
    await tester.tap(find.text('恢复并重新锁定 -12 dBFS 安全天花板'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(feedback).data, contains('安全门锁已恢复'));
    expect(
      mpv.currentAf,
      contains(AudiophileSafetyPolicy.postDspSafetyLimiterFilter),
    );
    expect(tester.widget<KonataPillButton>(unlock).onPressed, isNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('ImmersiveAudioPage 桌面双栏无歌词视口时优雅降级，并隔离叶子进度时钟更新', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final spyWindow = SpyHostWindowPort();
    addTearDown(spyWindow.dispose);
    final h = createHarness(windowPort: spyWindow);
    h.prefsRepo.update((p) => p.copyWith(exclusiveAudioOutput: true));
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });

    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
      ],
      sources: [makeTestSource()],
    );

    var outerBuilds = 0;
    await tester.pumpWidget(
      _wrapWithApp(
        Builder(
          builder: (context) {
            outerBuilds++;
            return ImmersiveAudioPage(
              controller: h.controller,
              paletteCache: ArtworkPaletteCache(),
              alignmentCache: SmartCoverAlignmentCache(),
              desktopMiniWindowSupported: true,
              lyricsViewportBuilder: null,
            );
          },
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    expect(outerBuilds, 1);
    expect(find.text('First Song'), findsWidgets);
    expect(find.textContaining('未接入实时歌词视图插件'), findsOneWidget);
    expect(find.text('-12 dBFS'), findsOneWidget);

    // 高频推进叶子时钟仅局部重绘进度条，严禁引起外部宿主重建。
    final mpv = h.clients.single;
    mpv.emitDuration(240.0);
    mpv.emitTimePos(65.0);
    await tester.pump(Duration.zero);
    await tester.pump();
    expect(find.text('01:05'), findsOneWidget);
    expect(outerBuilds, 1);

    // 模拟缩窗后的真实视口，确认仍使用同一音频实例、曲目及播放位置。
    final loadCount = mpv.commands.where((c) => c.first == 'loadfile').length;
    final trackId = h.controller.snapshot.currentItem!.itemId;
    await tester.tap(find.byIcon(Icons.picture_in_picture_alt_rounded));
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(72, 72));
    await tester.pump();
    expect(spyWindow.enterMiniCount, 1);
    expect(spyWindow.enterAudioMiniCount, 1);
    expect(spyWindow.lastMiniWidth, 72);
    expect(spyWindow.lastMiniHeight, 72);
    final initialDisc = find.byKey(const ValueKey('mini_audio_disc_surface'));
    expect(initialDisc, findsOneWidget);
    expect(find.byKey(const ValueKey('audio_playing_bars')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('mini_audio_expanded_capsule')),
      findsNothing,
    );
    await tester.tap(initialDisc);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(336, 76));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('audio_desktop_mini_stage')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('mini_audio_expanded_capsule')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('salt_smoke_playback_capsule')),
      findsNothing,
    );
    expect(find.text('First Song'), findsOneWidget);
    final title = find.byKey(const ValueKey('mini_audio_track_title'));

    expect(tester.widget<Text>(title).textAlign, TextAlign.start);
    final titleArea = find
        .ancestor(of: title, matching: find.byType(Align))
        .first;
    expect(tester.getSize(titleArea).width, greaterThanOrEqualTo(90));
    expect(find.byKey(const ValueKey('audio_playing_bars')), findsNothing);
    // 模拟窗口尺寸事件与胶囊形态暂时不同步，不能出现溢出。
    await tester.binding.setSurfaceSize(const Size(72, 88));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.binding.setSurfaceSize(const Size(336, 76));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(h.clients.single, same(mpv));
    expect(h.controller.currentTrackPositionSeconds, closeTo(65, 0.1));
    spyWindow.blurEvents.add(null);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(72, 72));
    await tester.pump();
    expect(initialDisc, findsOneWidget);
    expect(spyWindow.lastMiniWidth, 72);
    await tester.tap(initialDisc);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(336, 76));
    await tester.pump();
    spyWindow.moveEvents.add(null);
    await tester.pump();
    expect(spyWindow.snapCount, 1);
    expect(
      find.byKey(const ValueKey('mini_audio_expanded_capsule')),
      findsOneWidget,
    );
    spyWindow.nextDockSide = DesktopMiniDockSide.left;
    spyWindow.moveEvents.add(null);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(40, 88));
    await tester.pump();
    expect(find.byKey(const ValueKey('mini_audio_tucked_tab')), findsOneWidget);
    expect(find.byIcon(Icons.chevron_right_rounded), findsOneWidget);
    spyWindow.nextDockSide = null;
    spyWindow.moveEvents.add(null);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(72, 72));
    await tester.pump();
    expect(initialDisc, findsOneWidget);
    expect(find.byKey(const ValueKey('mini_audio_tucked_tab')), findsNothing);
    expect(spyWindow.lastMiniWidth, 72);
    expect(spyWindow.lastMiniHeight, 72);
    await tester.tap(find.byKey(const ValueKey('mini_audio_disc_surface')));
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(336, 76));
    await tester.pump();
    spyWindow.nextDockSide = DesktopMiniDockSide.right;
    spyWindow.moveEvents.add(null);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(40, 88));
    await tester.pump();
    expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);
    spyWindow.nextDockSide = null;
    spyWindow.moveEvents.add(null);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(72, 72));
    await tester.pump();
    expect(initialDisc, findsOneWidget);
    expect(find.byKey(const ValueKey('mini_audio_tucked_tab')), findsNothing);
    expect(spyWindow.lastMiniWidth, 72);
    expect(spyWindow.lastMiniHeight, 72);
    spyWindow.nextDockSide = DesktopMiniDockSide.right;
    spyWindow.moveEvents.add(null);
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(40, 88));
    await tester.pump();
    expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mini_audio_tucked_tab')));
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(72, 72));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('mini_audio_disc_surface')));
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(336, 76));
    await tester.pump();
    await tester.tap(find.byTooltip('收起'));
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(72, 72));
    await tester.pump();
    expect(spyWindow.lastMiniWidth, 72);
    expect(spyWindow.lastMiniHeight, 72);
    expect(
      find.byKey(const ValueKey('mini_audio_disc_surface')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey('mini_audio_disc_surface')),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(40, 88));
    await tester.pump();
    expect(spyWindow.lastMiniWidth, 40);
    expect(spyWindow.lastMiniHeight, 88);
    expect(find.byKey(const ValueKey('mini_audio_tucked_tab')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mini_audio_tucked_tab')));
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(72, 72));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('mini_audio_disc_surface')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('mini_audio_disc_surface')));
    await tester.pump();
    await tester.binding.setSurfaceSize(const Size(336, 76));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('mini_audio_expanded_capsule')),
      findsOneWidget,
    );
    await tester.tap(find.text('First Song'));
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    await tester.pump();
    expect(spyWindow.exitMiniCount, 1);
    expect(
      find.byKey(const ValueKey('audio_desktop_mini_stage')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('salt_smoke_playback_capsule')),
      findsOneWidget,
    );
    expect(h.controller.snapshot.currentItem!.itemId, trackId);
    expect(mpv.commands.where((c) => c.first == 'loadfile').length, loadCount);
  });

  testWidgets(
    'ImmersiveAudioPage 支持外挂歌词视口注入、过滤 PlayerMediaMode.audio 扩展侧栏及竖屏封面切换',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final h = createHarness(lyricPort: SpyLyricDisplayPort());
      addTearDown(() async {
        h.controller.dispose();
        await h.db.close();
      });

      await h.controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        ],
        sources: [makeTestSource()],
      );

      final extraPanels = <PlayerSidePanelContribution>[
        PlayerSidePanelContribution(
          id: 'lyric_calibration',
          label: '歌词时间轴校准',
          iconKey: 'lyrics',
          order: 10,
          supportedModes: const <PlayerMediaMode>{PlayerMediaMode.audio},
          viewBuilder: (ctx) => Text(
            '校准面板:${ctx.arguments['title']}',
            key: const ValueKey('injected_audio_side_panel_body'),
          ),
        ),
        PlayerSidePanelContribution(
          id: 'video_subtitle_only',
          label: '仅视频字幕面板',
          iconKey: 'player',
          order: 20,
          supportedModes: const <PlayerMediaMode>{PlayerMediaMode.video},
          viewBuilder: (_) => const Text('不应展示在音频舞台'),
        ),
      ];

      await tester.pumpWidget(
        _wrapWithApp(
          ImmersiveAudioPage(
            controller: h.controller,
            paletteCache: ArtworkPaletteCache(),
            alignmentCache: SmartCoverAlignmentCache(),
            extraSidePanels: extraPanels,
            lyricsViewportBuilder: (_, viewport) => Text(
              '自定义歌词视口:${viewport.trackKey}',
              key: const ValueKey('custom_lyrics_viewport'),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('custom_lyrics_viewport')),
        findsOneWidget,
      );
      // 验证只渲染 audio 侧栏图标按钮，video 侧栏已被过滤。
      expect(find.byIcon(KonataIconRegistry.resolve('lyrics')), findsOneWidget);
      expect(find.byIcon(KonataIconRegistry.resolve('player')), findsNothing);

      // 点击动态注入的音频侧栏按钮应打开玻璃侧边抽屉。
      await tester.tap(find.byIcon(KonataIconRegistry.resolve('lyrics')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.byKey(const ValueKey('injected_audio_side_panel_body')),
        findsOneWidget,
      );
      expect(find.text('校准面板:First Song'), findsOneWidget);

      // 切换至手机竖屏尺寸验证封面 <-> 歌词切换。
      await tester.binding.setSurfaceSize(const Size(400, 800));
      await tester.pump();
      expect(find.byKey(const ValueKey('portrait_cover')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('portrait_cover')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('portrait_lyrics')), findsOneWidget);
    },
  );

  test('桌面音频小窗等待宿主确认，进入失败后恢复宿主', () async {
    final host = SpyHostWindowPort()..enterMiniGate = Completer<void>();
    final h = createHarness(windowPort: host);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final entering = h.controller.setDesktopMiniWindow(true);
    final confirmedBeforeReturn = h.controller.snapshot.isDesktopMiniWindow;
    final layoutBeforeReturn = h.controller.snapshot.layoutDesktopMiniWindow;
    host.enterMiniGate!.complete();
    await entering;
    expect(confirmedBeforeReturn, isFalse);
    expect(layoutBeforeReturn, isTrue);
    expect(h.controller.snapshot.isDesktopMiniWindow, isTrue);
    await h.controller.setDesktopMiniWindow(false);
    host.failEnterMiniAfterApplied = true;
    await expectLater(
      h.controller.setDesktopMiniWindow(true),
      throwsStateError,
    );
    expect(host.desktopMiniMode, isFalse);
    expect(h.controller.snapshot.isDesktopMiniWindow, isFalse);
    expect(h.controller.snapshot.layoutDesktopMiniWindow, isFalse);
    host.failExitMini = true;
    await expectLater(
      h.controller.setDesktopMiniWindow(true),
      throwsStateError,
    );
    expect(host.desktopMiniMode, isTrue);
    expect(h.controller.snapshot.isDesktopMiniWindow, isFalse);
    expect(h.controller.snapshot.layoutDesktopMiniWindow, isTrue);
    await expectLater(
      h.controller.setDesktopMiniWindow(true),
      throwsStateError,
    );
    await expectLater(h.controller.stopAndClose(), throwsStateError);
    host.failExitMini = false;
    await h.controller.setDesktopMiniWindow(false);
    expect(host.desktopMiniMode, isFalse);
    expect(h.controller.snapshot.layoutDesktopMiniWindow, isFalse);
  });

  test('音频缩窗期间关闭优先，恢复窗口后只释放一次旧会话', () async {
    final host = SpyHostWindowPort()..enterMiniGate = Completer<void>();
    final h = createHarness(windowPort: host);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    final mpv = h.clients.single;
    final entering = h.controller.setDesktopMiniWindow(true);
    final closing = h.controller.stopAndClose();
    final secondClose = h.controller.stopAndClose();
    final all = Future.wait([entering, closing, secondClose]);
    final remainedActive = h.controller.activeListenable.value;
    host.enterMiniGate!.complete();
    await all;
    expect(remainedActive, isTrue);
    expect(host.desktopMiniMode, isFalse);
    expect(host.exitMiniCount, 1);
    expect(h.controller.snapshot.layoutDesktopMiniWindow, isFalse);
    expect(h.controller.activeListenable.value, isFalse);
    expect(mpv.isDisposed, isTrue);
  });

  test('桌面音频小窗失败时回滚状态，保留原播放会话并允许重试', () async {
    final host = SpyHostWindowPort();
    final h = createHarness(windowPort: host);
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    final mpv = h.clients.single;
    mpv.emitDuration(240);
    mpv.emitTimePos(65);
    await Future<void>.delayed(Duration.zero);
    final loads = mpv.commands.where((c) => c.first == 'loadfile').length;
    host.failEnterMini = true;
    await expectLater(
      h.controller.setDesktopMiniWindow(true),
      throwsStateError,
    );
    expect(h.controller.snapshot.isDesktopMiniWindow, isFalse);
    host.failEnterMini = false;
    await h.controller.setDesktopMiniWindow(true);
    host.failEnterMini = true;
    await expectLater(
      h.controller.resizeDesktopMiniWindow(width: 72, height: 72),
      throwsStateError,
    );
    expect(h.controller.snapshot.isDesktopMiniWindow, isTrue);
    host.failEnterMini = false;
    await h.controller.resizeDesktopMiniWindow(width: 72, height: 72);
    expect(host.lastMiniWidth, 72);
    host.failExitMini = true;
    await expectLater(
      h.controller.setDesktopMiniWindow(false),
      throwsStateError,
    );
    expect(h.controller.snapshot.isDesktopMiniWindow, isTrue);
    await expectLater(h.controller.stopAndClose(), throwsStateError);
    expect(h.controller.snapshot.isDesktopMiniWindow, isTrue);
    expect(h.controller.activeListenable.value, isTrue);
    expect(mpv.isDisposed, isFalse);
    host.failExitMini = false;
    await h.controller.setDesktopMiniWindow(false);
    expect(h.controller.snapshot.isDesktopMiniWindow, isFalse);
    expect(h.clients.single, same(mpv));
    expect(mpv.commands.where((c) => c.first == 'loadfile').length, loads);
    expect(h.controller.currentTrackPositionSeconds, closeTo(65, 0.1));
  });
  testWidgets('队列保留外组编号、分轨缩进与截断曲名的全文提示', (tester) async {
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    const title = 'Watch Me (Long Version for the Special Anniversary Concert)';
    final source = makeTestSource();
    final album = makeTestCdVariant(id: 'album', relativePath: 'CD/album.flac');
    final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
      work: makeTestWork(),
      variants: [
        album,
        makeTestCdVariant(id: 'cue', relativePath: 'CD/album.cue'),
        makeTestCdVariant(id: 'bonus', relativePath: 'CD/Bonus.flac'),
      ],
      sourceById: {source.id.value: source},
      initialVariant: album,
      initialCueSheet: CueParser.parseText('''
TITLE "专辑"
FILE "album.flac" WAVE
  TRACK 01 AUDIO
    TITLE "$title"
    INDEX 01 00:00:00
'''),
    );
    await tester.pumpWidget(
      _wrapWithApp(
        Center(
          child: SizedBox(
            width: 300,
            height: 400,
            child: AudioQueueListView(
              controller: h.controller,
              snapshot: AudioPlaybackSnapshot(queue: queue, currentIndex: -1),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('01'), findsOneWidget);
    expect(find.text('02'), findsOneWidget);
    final track = find.text(title);
    expect(tester.widget<Text>(track).maxLines, 1);
    expect(
      tester.getTopLeft(track).dx,
      greaterThan(tester.getTopLeft(find.text('Bonus')).dx),
    );
    await tester.longPress(track);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text(title, findRichText: true), findsNWidgets(2));
  });
  testWidgets('桌面音量和静音单独更新，码率不重建舞台，采样率变化仍更新音频规格', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    await tester.pumpWidget(
      _wrapWithApp(
        ImmersiveAudioPage(
          controller: h.controller,
          paletteCache: ArtworkPaletteCache(),
          alignmentCache: SmartCoverAlignmentCache(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    AudioPlaybackCapsule capsule() =>
        tester.widget(find.byType(AudioPlaybackCapsule));
    KonataVolumeControl level() =>
        tester.widget(find.byType(KonataVolumeControl));
    final before = capsule();
    final beforeBody = tester.widget<DesktopAudioDualStage>(
      find.byType(DesktopAudioDualStage),
    );
    level().onVolumeChanged(0.37);
    await tester.pump();
    expect(level().volume, closeTo(0.37, 0.001));
    level().onToggleMute();
    await tester.pump();
    expect(level().isMuted, isTrue);
    expect(capsule(), same(before));
    final client = h.clients.single;
    client.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-bitrate',
        replyUserdata: 16,
        format: MpvFormat.int64,
        intValue: 726000,
      ),
    );
    await tester.pump();
    expect(h.controller.snapshotListenable.value.bitrateKbps, 726);
    expect(capsule(), same(before));
    client.properties['audio-params/samplerate'] = 96000;
    client.emitEvent(const MpvAudioReconfigEvent());
    await tester.pump();
    await tester.pump();
    expect(capsule().snapshot.formattedAudioSpec, contains('96 kHz'));
    expect(
      tester.widget<DesktopAudioDualStage>(find.byType(DesktopAudioDualStage)),
      same(beforeBody),
    );
    expect(level().isMuted, isTrue);
    expect(level().volume, closeTo(0.37, 0.001));
  });

  testWidgets('横屏时长晚到时按显示位数改排双时钟，播放位置仍由独立叶子更新', (tester) async {
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    await tester.pumpWidget(
      _wrapWithApp(
        Center(
          child: SizedBox(
            width: 700,
            child: AudioPlaybackCapsule(
              controller: h.controller,
              snapshot: h.controller.snapshot,
              platform: KonataPlatform.windows,
              sidePanels: const [],
              onToggleQueue: () {},
              onOpenSidePanel: (_) {},
            ),
          ),
        ),
      ),
    );
    final client = h.clients.single;
    final line = find.byKey(const ValueKey('salt_smoke_top_progress_line'));
    Future<void> tick() async {
      await tester.pump();
      await tester.pump();
    }

    client.emitDuration(3599.499);
    client.emitTimePos(59.001);
    await tick();
    expect(find.text('59:59'), findsOneWidget);
    final previous = tester.widget<Text>(find.text('00:59'));
    final original = tester.widget<GestureDetector>(line);
    client.emitTimePos(59.499);
    await tick();
    expect(tester.widget<Text>(find.text('00:59')), same(previous));
    client.emitTimePos(59.5);
    await tick();
    expect(find.text('01:00'), findsOneWidget);
    expect(tester.widget<GestureDetector>(line), same(original));
    client.emitDuration(3599.5);
    await tick();
    expect(find.text('/ 01:00:00'), findsOneWidget);
    client.emitDuration(240);
    await tick();
    expect(find.text('04:00'), findsOneWidget);
    final rect = tester.getRect(line);
    final gesture = await tester.startGesture(
      rect.centerLeft + const Offset(30, 0),
    );
    await gesture.moveBy(const Offset(80, 0));
    await gesture.moveTo(rect.center);
    await tick();
    client.emitTimePos(61.5);
    await tick();
    expect(find.text('01:02'), findsOneWidget);
    final commands = client.commands.where((c) => c.first == 'seek');
    final count = commands.length;
    await gesture.cancel();
    await tick();
    expect(commands, hasLength(count));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('同一控制器切换音轨后丢弃旧拖动，小窗只随曲名和封面更新', (tester) async {
    final h = createHarness();
    final c = h.controller;
    addTearDown(() async {
      c.dispose();
      await h.db.close();
    });
    await c.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    c.setLoopMode(AudioLoopMode.loopOne);
    final client = h.clients.single;
    client.emitDuration(240);
    Future<void> tick() async {
      await tester.pump();
      await tester.pump();
    }

    await tester.pumpWidget(
      _wrapWithApp(
        Center(
          child: SizedBox(
            width: 700,
            child: ListenableBuilder(
              listenable: c.stageListenable,
              builder: (_, _) => AudioPlaybackCapsule(
                controller: c,
                snapshot: c.snapshot,
                platform: KonataPlatform.windows,
                sidePanels: const [],
                onToggleQueue: () {},
                onOpenSidePanel: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tick();
    final line = find.byKey(const ValueKey('salt_smoke_top_progress_line'));
    final finger = await tester.startGesture(tester.getCenter(line));
    await finger.moveBy(const Offset(60, 0));
    await tick();
    await c.playQueueIndex(1);
    client.emitDuration(200);
    await tick();
    expect(c.snapshot.currentItem!.itemId, 'v2');
    final seeks = client.commands.where((cmd) => cmd.first == 'seek');
    final previousCount = seeks.length;
    await finger.moveBy(const Offset(70, 0));
    await finger.up();
    await tick();
    expect(seeks, hasLength(previousCount));
    await tester.tap(line);
    await tick();
    expect(seeks.last, contains('100.000'));

    await tester.pumpWidget(
      _wrapWithApp(
        MiniAudioBar(
          controller: c,
          initialVisualState: FloatingMiniVisualState.expanded,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tick();
    final title = find.byKey(const ValueKey('mini_audio_track_title'));
    final label = tester.widget<Text>(title);
    expect(label.data, 'Second Song');
    client.properties['audio-params/samplerate'] = 96000;
    client.emitEvent(const MpvAudioReconfigEvent());
    await tick();
    expect(c.snapshot.sampleRateHz, 96000);
    expect(tester.widget<Text>(title), same(label));
    await c.setPlaying(false);
    await tick();
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    await c.playQueueIndex(0);
    await tick();
    expect(tester.widget<Text>(title).data, 'First Song');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('补齐标签只刷新相应曲目，跨曲目合并帧仍展示各自最新内容', (tester) async {
    final h = createHarness();
    final controller = h.controller;
    addTearDown(() async {
      controller.dispose();
      await h.db.close();
    });
    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    controller.setLoopMode(AudioLoopMode.loopOne);
    final client = h.clients.single;
    await tester.pumpWidget(
      _wrapWithApp(
        ListenableBuilder(
          listenable: controller.stageListenable,
          builder: (context, _) => AudioQueueListView(
            controller: controller,
            snapshot: controller.snapshot,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    final initial = controller.snapshot;
    final second = find.text(initial.queue[1].title);
    final before = tester.widget<Text>(second);
    Future<void> reportAlbum(String album) async {
      client.properties['metadata/by-key/album'] = album;
      client.emitEvent(const MpvFileLoadedEvent());
      await Future<void>.value();
    }

    await reportAlbum('初版专辑');
    await tester.pump();
    expect(find.text('初版专辑'), findsOneWidget);
    expect(tester.widget<Text>(second), same(before));
    final firstUpdate = controller.snapshot;
    expect(firstUpdate.queue[1], same(initial.queue[1]));
    await reportAlbum('首曲修订版');
    await controller.playQueueIndex(1, manualSelection: true);
    await reportAlbum('次曲修订版');
    await tester.pump();
    await tester.pump();
    expect(find.text('初版专辑'), findsNothing);
    expect(find.text('首曲修订版'), findsOneWidget);
    expect(find.text('次曲修订版'), findsOneWidget);
    expect(firstUpdate.queue.first.album, '初版专辑');
    expect(initial.queue.first.album, isNot('初版专辑'));
    expect(controller.snapshot.currentIndex, 1);
    await tester.tap(find.text('首曲修订版'));
    await tester.pump();
    expect(controller.snapshot.currentIndex, 0);
  });

  testWidgets('同路径清单按点击行独立展开和收起，不切换正在播放的另一来源', (tester) async {
    const cue = '''
FILE "album.flac" WAVE
  TRACK 01 AUDIO
    TITLE "Opening"
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    TITLE "Ending"
    INDEX 01 00:30:00
''';
    final h = createHarness(
      extraFiles: {
        'CD/album.cue': Uint8List.fromList(cue.codeUnits),
        'CD/album.flac': Uint8List.fromList([1, 2, 3]),
      },
    );
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final variants = [
      for (final id in ['a', 'b']) ...[
        makeTestCdVariant(id: id, sourceId: id, relativePath: 'CD/album.flac'),
        makeTestCdVariant(
          id: 'cue$id',
          sourceId: id,
          relativePath: 'CD/album.cue',
        ),
      ],
    ];
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: variants,
      sources: [
        makeTestSource(id: 'a'),
        makeTestSource(id: 'b'),
      ],
      initialVariant: variants.first,
      initialCueTrackIndex: 1,
    );
    h.controller.setLoopMode(AudioLoopMode.loopOne);
    await tester.pumpWidget(
      _wrapWithApp(
        ListenableBuilder(
          listenable: h.controller.stageListenable,
          builder: (context, _) => AudioQueueListView(
            controller: h.controller,
            snapshot: h.controller.snapshot,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('收起'), findsOneWidget);
    expect(find.text('展开'), findsOneWidget);
    await tester.tap(find.text('展开'));
    await tester.pump();
    await tester.pump();
    expect(find.text('收起'), findsNWidgets(2));
    expect(find.text('Opening'), findsNWidgets(2));
    final firstGroup = h.controller.snapshot.queue.first.sourceId.value;
    await tester.tap(
      firstGroup == 'a' ? find.text('收起').last : find.text('收起').first,
    );
    await tester.pump();
    expect(find.text('展开'), findsOneWidget);
    expect(find.text('Opening'), findsOneWidget);
    expect(h.controller.snapshot.currentItem!.itemId, 'a#cue:1');
    expect(
      h.controller.snapshot.queue
          .singleWhere((q) => !q.isCueTrack)
          .sourceId
          .value,
      'b',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('音量和切歌复用只读队列，展开头不抢首轨高亮，同长度替换立即生效', (tester) async {
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final source = makeTestSource();
    final audio = makeTestCdVariant(id: 'album', relativePath: 'CD/album.flac');
    final tracks = AudioPlaybackQueueBuilder.buildInitialQueue(
      work: makeTestWork(),
      variants: [
        audio,
        makeTestCdVariant(id: 'cue', relativePath: 'CD/album.cue'),
        makeTestCdVariant(id: 'bonus', relativePath: 'CD/bonus.flac'),
      ],
      sourceById: {source.id.value: source},
      initialVariant: audio,
      initialCueSheet: const CueSheet(
        title: '专辑',
        tracks: [
          CueTrack(trackNumber: 1, title: '开场', fileName: 'album.flac'),
          CueTrack(
            trackNumber: 2,
            title: '终幕',
            fileName: 'album.flac',
            startSeconds: 60,
          ),
        ],
      ),
    );
    final queue = _CountedQueue(tracks);
    const expanded = {'cd/album.cue'};
    final controller = _QueueTestController(
      AudioPlaybackSnapshot(queue: queue, expandedCuePaths: expanded),
      h.controller.playingListenable,
    );
    Future<void> show(
      List<AudioQueueItem> items,
      int index, {
      bool open = true,
      Set<String>? paths,
      double volume = 82,
    }) async {
      await tester.pumpWidget(
        _wrapWithApp(
          AudioQueueListView(
            controller: controller,
            snapshot: AudioPlaybackSnapshot(
              queue: items,
              currentIndex: index,
              volume: volume,
              expandedCuePaths: paths ?? (open ? expanded : const {}),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    final bars = find.byKey(const ValueKey('audio_playing_bars'));
    void expectActive(String title) {
      expect(bars, findsOneWidget);
      expect(
        (tester.getCenter(bars).dy - tester.getCenter(find.text(title)).dy)
            .abs(),
        lessThan(18),
      );
    }

    await show(queue, 0);
    expectActive('开场');
    expect(find.text('01'), findsOneWidget);
    expect(find.text('收起'), findsOneWidget);
    queue.reads = 0;
    await show(queue, 0, volume: 60);
    await show(queue, 1);
    expectActive('终幕');
    expect(queue.reads, 0);
    await show(queue, -1);
    expect(bars, findsNothing);
    await show(queue, queue.length);
    expect(bars, findsNothing);
    final paths = {...expanded};
    await show(queue, 0, paths: paths);
    paths.clear();
    await show(queue, 0, paths: paths);
    expect(find.text('展开'), findsOneWidget);
    final external = [tracks.first.copyWith(title: '新开场'), ...tracks.skip(1)];
    final renamed = _CountedQueue(external);
    await show(renamed, 0);
    expect(find.text('开场'), findsNothing);
    expectActive('新开场');
    external[0] = external[0].copyWith(title: '更新开场');
    await show(renamed, 0, open: false);
    expectActive('更新开场');
    expect(find.text('展开'), findsOneWidget);
    final collapsed = AudioPlaybackQueueBuilder.collapseCueTracksInQueue(
      queue: tracks,
      currentIndex: 2,
      cueRelativePath: 'CD/album.cue',
    ).queue;
    await show(collapsed, 0, open: false);
    expectActive('展开');
    expect(find.text('终幕'), findsNothing);
    collapsed[1] = collapsed[1].copyWith(title: '赠曲');
    await show(collapsed, 1, open: false);
    expectActive('赠曲');
    await show(const [], -1);
    expect(find.text('当前播放队列为空'), findsOneWidget);
  });

  testWidgets('长队列定位当前曲目，普通重建不抢占滚动，换曲重新定位且边缘渐隐', (tester) async {
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    final source = makeTestSource();
    final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
      work: makeTestWork(),
      variants: [
        for (var i = 0; i < 48; i++)
          makeTestCdVariant(
            id: 'track_$i',
            relativePath: 'CD/${i.toString().padLeft(2, '0')}. Song $i.flac',
          ),
      ],
      sourceById: {source.id.value: source},
    );
    AudioPlaybackSnapshot snapshot(int index) =>
        AudioPlaybackSnapshot(queue: queue, currentIndex: index);
    Widget app(int index) => _wrapWithApp(
      Center(
        child: SizedBox(
          width: 300,
          height: 280,
          child: AudioQueueListView(
            controller: h.controller,
            snapshot: snapshot(index),
          ),
        ),
      ),
    );
    await tester.pumpWidget(app(40));
    await tester.pump();
    final list = find.byType(ListView);
    final scroll = tester.widget<ListView>(list).controller!;
    expect(scroll.offset, greaterThan(0));
    final current = find.text(queue[40].title);
    expect(current, findsOneWidget);
    expect(tester.getRect(list).contains(tester.getCenter(current)), isTrue);
    expect(find.byType(ShaderMask), findsOneWidget);
    expect(find.byKey(const ValueKey('audio_playing_bars')), findsOneWidget);
    scroll.jumpTo(0);
    await tester.pump();
    await tester.pumpWidget(app(40));
    await tester.pump();
    expect(scroll.offset, 0);
    await tester.pumpWidget(app(25));
    await tester.pump();
    expect(scroll.offset, greaterThan(0));
    expect(
      tester
          .getRect(list)
          .contains(tester.getCenter(find.text(queue[25].title))),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });
  testWidgets('MiniAudioBar 拖拽直连叶子 ValueNotifier<Offset> 且支持点击展开胶囊控制与暂停止钟', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });

    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
      ],
      sources: [makeTestSource()],
    );

    final dragOffset = ValueNotifier<Offset>(const Offset(180, 180));
    addTearDown(dragOffset.dispose);

    var outerBuilds = 0;
    var expandCalled = 0;
    await tester.pumpWidget(
      _wrapWithApp(
        Builder(
          builder: (context) {
            outerBuilds++;
            return MiniAudioBar(
              controller: h.controller,
              dragOffsetNotifier: dragOffset,
              onExpandFullStage: () => expandCalled++,
            );
          },
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    final discFinder = find.byKey(const ValueKey('mini_audio_disc_surface'));
    expect(discFinder, findsOneWidget);

    // 拖拽悬浮唱片：坐标直接写入叶子 ValueNotifier<Offset> 且外层不重建。
    await tester.drag(discFinder, const Offset(80, 50));
    await tester.pump();
    expect(dragOffset.value.dx, greaterThan(180));
    expect(outerBuilds, 1);

    // 多次指针移动后吸右边，纵向位置不随速度或吸附动画跳至顶端。
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    dragOffset.value = const Offset(700, 280);
    await tester.pump();
    final gesture = await tester.startGesture(tester.getCenter(discFinder));
    await gesture.moveBy(const Offset(50, 10));
    await tester.pump();
    await gesture.moveBy(const Offset(30, -10));
    await tester.pump();
    await gesture.moveBy(const Offset(120, 0));
    await gesture.up();
    await tester.pump();
    final rightEar = find.byKey(const ValueKey('mini_audio_tucked_tab'));
    expect(rightEar, findsOneWidget);
    expect(dragOffset.value.dy, closeTo(280, 1));
    expect(tester.getRect(rightEar).right, closeTo(900, 1));
    await tester.tap(rightEar);
    await tester.pump();
    expect(discFinder, findsOneWidget);
    expect(dragOffset.value.dy, closeTo(280, 1));

    // 点击圆盘展开胶囊播控条并验证切歌与进入全屏舞台。
    await tester.tap(discFinder);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('mini_audio_expanded_capsule')),
      findsOneWidget,
    );
    expect(find.text('First Song'), findsOneWidget);
    expect(find.byKey(const ValueKey('audio_playing_bars')), findsNothing);
    expect(find.text('CD'), findsNothing);

    await tester.tapAt(const Offset(80, 80));
    await tester.pump();
    expect(discFinder, findsOneWidget);
    expect(
      find.byKey(const ValueKey('mini_audio_expanded_capsule')),
      findsNothing,
    );
    await tester.tap(discFinder);
    await tester.pump();
    await tester.tap(find.text('First Song'));
    await tester.pump();
    expect(expandCalled, 1);

    // 贴边时仍展示播放状态；暂停后停止持续重绘。
    await tester.drag(
      find.byKey(const ValueKey('mini_audio_expanded_capsule')),
      const Offset(-900, 0),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('mini_audio_tucked_tab')), findsOneWidget);
    expect(find.byKey(const ValueKey('audio_playing_bars')), findsOneWidget);
    await h.controller.setPlaying(false);
    await tester.pumpAndSettle();
    expect(tester.binding.transientCallbackCount, 0);
    await tester.tap(find.byKey(const ValueKey('mini_audio_tucked_tab')));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('mini_audio_disc_surface')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  test('独立视频接管前结束音频浮窗且随后视频句柄不受影响', () async {
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
      ],
      sources: [makeTestSource()],
    );
    final old = h.clients.single;
    await h.controller.pauseForVideoSession();
    expect(h.controller.activeListenable.value, isFalse);
    expect(h.controller.snapshot.isActive, isFalse);
    expect(old.isDisposed, isTrue);

    final lease = await h.engine.acquireExclusiveNativeClient(
      stage: PlaybackStageKind.video,
      factoryOverride: FakeLibMpvClient.new,
    );
    await h.controller.pauseForVideoSession();
    expect(h.engine.activeNativeClient, same(lease.client));
    expect(lease.client.isDisposed, isFalse);
    await h.engine.releaseNativeClient(lease.client);
  });

  testWidgets('手机 375dp 音频设置标题与下拉框、滑杆同排对齐', (tester) async {
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(375, 834);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrapWithApp(
        SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: SettingsAudioPanel(
            preferences: h.prefsRepo,
            controller: h.controller,
            isDesktopPlatform: false,
            isAndroidPlatform: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final rows = <(Finder, Finder)>[
      (
        find.text('重采样精度'),
        find.byKey(const ValueKey('audio_resampler_precision')),
      ),
      (find.text('回放增益'), find.byKey(const ValueKey('audio_replay_gain'))),
      (
        find.textContaining('前置增益 ('),
        find.byKey(const ValueKey('audio_preamp_slider')),
      ),
      (
        find.textContaining('起播音量 ('),
        find.byKey(const ValueKey('audio_volume_slider')),
      ),
    ];
    double? right;
    for (final (label, control) in rows) {
      await tester.ensureVisible(control);
      await tester.pumpAndSettle();
      final l = tester.getRect(label);
      final r = tester.getRect(control);
      expect(l.right, lessThanOrEqualTo(r.left));
      expect(l.center.dy, inInclusiveRange(r.top, r.bottom));
      if (right != null) expect(r.right, closeTo(right, 0.1));
      right = r.right;
    }
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byKey(const ValueKey('audio_replay_gain')));
    await tester.tap(find.byKey(const ValueKey('audio_replay_gain')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('按单曲').last);
    await tester.pumpAndSettle();
    expect(h.prefsRepo.read().replayGainMode, AudioReplayGainMode.track);
  });

  testWidgets('SettingsAudioPanel 与 featurePlayerAudioManifest 正确协同持久化和装配', (
    tester,
  ) async {
    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });

    await tester.pumpWidget(
      _wrapWithApp(
        SingleChildScrollView(
          child: SettingsAudioPanel(
            preferences: h.prefsRepo,
            controller: h.controller,
            isDesktopPlatform: true,
            isAndroidPlatform: true,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('输出与安全保护'), findsOneWidget);
    expect(find.text('增益与音量'), findsOneWidget);
    expect(find.text('桌面端外部音频转发接力'), findsNothing);
    expect(find.textContaining('Beefweb'), findsNothing);
    expect(featurePlayerAudioManifest.settingsSections.single.title, '音频');
    final precision = find.byKey(const ValueKey('audio_resampler_precision'));
    await tester.ensureVisible(precision);
    await tester.pumpAndSettle();
    expect(tester.getSize(precision).width, lessThan(150));
    await tester.tap(precision);
    await tester.pumpAndSettle();
    final precisionMenu = find.descendant(
      of: find.byType(CompositedTransformFollower),
      matching: find.byType(KonataGlassPanel),
    );
    expect(tester.getSize(precisionMenu).width, lessThan(150));
    await tester.tap(
      find.descendant(of: precisionMenu, matching: find.text('24-bit (高精)')),
    );
    await tester.pumpAndSettle();
    expect(h.prefsRepo.read().audioResamplerPrecision, 24);

    final engine = find.byKey(const ValueKey('audio_engine_selector'));
    expect(engine, findsOneWidget);
    await tester.ensureVisible(engine);
    await tester.tap(find.descendant(of: engine, matching: find.text('外部播放器')));
    await tester.pumpAndSettle();
    expect(
      h.prefsRepo.read().preferredAudioEngine,
      PreferredPlaybackEngine.desktopRelay,
    );
    await tester.tap(
      find.descendant(of: engine, matching: find.text('内置流光音频')),
    );
    await tester.pumpAndSettle();
    expect(
      h.prefsRepo.read().preferredAudioEngine,
      PreferredPlaybackEngine.builtinLibmpv,
    );

    // 校验声明式清单与 Riverpod Provider 正常注入解析。
    expect(featurePlayerAudioManifest.id, 'feature_player_audio');
    expect(featurePlayerAudioManifest.settingsSections.length, 1);
    expect(
      featurePlayerAudioManifest.settingsSections.first.id,
      'audio_playback',
    );

    final container = ProviderContainer(
      overrides: [
        featurePlayerAudioDependenciesProvider.overrideWithValue(
          FeaturePlayerAudioDependencies(
            engine: h.engine,
            safetyCoordinator: h.safetyCoordinator,
            prefsStore: h.store,
            gatewayFactory: FakeGatewayFactory(const <String, Uint8List>{}),
            streamBridge: FakeStreamBridge(),
            isWindowsOverride: true,
            mpvClientFactoryOverride: FakeLibMpvClient.new,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final providedCtrl = container.read(audioPlaybackControllerProvider);
    expect(providedCtrl, isA<AudioPlaybackController>());
  });

  for (final scenario in [
    (
      label: 'Windows宽窗',
      size: const Size(1440, 900),
      platform: KonataPlatform.windows,
      scale: 1.0,
    ),
    (
      label: 'Windows实际最小窗口',
      size: const Size(947, 613.5),
      platform: KonataPlatform.windows,
      scale: 1.0,
    ),
    (
      label: 'Android平板实际横屏',
      size: const Size(1219.2, 812.8),
      platform: KonataPlatform.androidTablet,
      scale: 1.0,
    ),
    (
      label: 'Android平板横屏',
      size: const Size(1024, 700),
      platform: KonataPlatform.androidTablet,
      scale: 1.0,
    ),
    (
      label: 'Android手机横屏',
      size: const Size(780, 390),
      platform: KonataPlatform.androidPhone,
      scale: 1.0,
    ),
    (
      label: 'Windows宽窗大字',
      size: const Size(1440, 900),
      platform: KonataPlatform.windows,
      scale: 2.0,
    ),
    (
      label: 'Android平板横屏大字',
      size: const Size(1024, 700),
      platform: KonataPlatform.androidTablet,
      scale: 2.0,
    ),
    (
      label: 'Android手机横屏大字',
      size: const Size(780, 390),
      platform: KonataPlatform.androidPhone,
      scale: 2.0,
    ),
    (
      label: 'Android短横屏',
      size: const Size(640, 360),
      platform: KonataPlatform.androidPhone,
      scale: 1.0,
    ),
  ]) {
    testWidgets('横屏播控信息与边缘进度统一：${scenario.label}', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = scenario.scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      if (Platform.environment['KONATA_AUDIO_CAPTURE'] != null) {
        await tester.runAsync(() async {
          final font = FontLoader('KonataNotoCJK')
            ..addFont(
              File(
                '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
              ).readAsBytes().then(ByteData.sublistView),
            );
          await font.load();
          final iconPath = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
          if (iconPath != null) {
            final icons = FontLoader(
              'MaterialIcons',
            )..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
            await icons.load();
          }
        });
      }
      await tester.binding.setSurfaceSize(scenario.size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final h = createHarness();
      addTearDown(() async {
        h.controller.dispose();
        await h.db.close();
      });
      await h.controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(
            id: 'v1',
            relativePath: 'CD/专辑目录/01. First Song.flac',
          ),
        ],
        sources: [makeTestSource()],
      );
      final mpv = h.clients.single;
      mpv.emitEvent(
        const MpvPropertyChangeEvent(
          name: 'audio-codec-name',
          replyUserdata: 14,
          format: MpvFormat.string,
          stringValue: 'flac',
        ),
      );
      mpv.emitEvent(
        const MpvPropertyChangeEvent(
          name: 'audio-params/samplerate',
          replyUserdata: 12,
          format: MpvFormat.int64,
          intValue: 96000,
        ),
      );
      mpv.emitEvent(
        const MpvPropertyChangeEvent(
          name: 'audio-params/format',
          replyUserdata: 13,
          format: MpvFormat.string,
          stringValue: 's24',
        ),
      );
      mpv.emitDuration(240.0);
      mpv.emitTimePos(65.0);
      await tester.pump();
      final trackId = h.controller.snapshot.currentItem?.itemId;
      final loadCount = mpv.commands.where((c) => c.first == 'loadfile').length;
      await tester.pumpWidget(
        _wrapWithApp(
          RepaintBoundary(
            key: const ValueKey('audio_capture'),
            child: ImmersiveAudioPage(
              controller: h.controller,
              paletteCache: ArtworkPaletteCache(),
              alignmentCache: SmartCoverAlignmentCache(),
              platform: scenario.platform,
              lyricsViewportBuilder: (_, viewport) => const SizedBox.expand(),
              onMinimizeToMiniBar: () {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await _captureAudioStage(tester, scenario.label);
      _expectScaledCover(tester, dual: true);
      final capsule = find.byKey(const ValueKey('salt_smoke_playback_capsule'));
      final play = find.byKey(
        const ValueKey('audio_desktop_play_pause_button'),
      );
      final queue = find.byKey(const ValueKey('audio_desktop_queue_button'));
      final title = find.byKey(const ValueKey('audio_track_heading_title'));
      final badge = find.byKey(const ValueKey('audio_format_badge'));
      final progress = find.byKey(
        const ValueKey('salt_smoke_top_progress_line'),
      );
      final volume = find.byType(KonataVolumeControl);
      debugPrint(
        '${scenario.label} 胶囊=${capsule.evaluate().length} 音量=${volume.evaluate().length} 曲名=${tester.getRect(title)}',
      );
      expect(tester.takeException(), isNull);
      expect(capsule, findsOneWidget);
      expect(find.descendant(of: capsule, matching: title), findsOneWidget);
      expect(find.descendant(of: capsule, matching: badge), findsOneWidget);
      final c = tester.getRect(capsule);
      final p = tester.getRect(play);
      final t = tester.getRect(title);
      final f = tester.getRect(badge);
      final edge = tester.getRect(progress);
      debugPrint('${scenario.label} 胶囊=$c 曲名=$t 格式=$f 播放=$p 进度=$edge');
      expect(t.width, greaterThanOrEqualTo(64));
      expect(f.width, greaterThanOrEqualTo(96));
      expect(t.right, lessThanOrEqualTo(p.left));
      expect(f.left, greaterThanOrEqualTo(p.right));
      expect((t.center.dy - p.center.dy).abs(), lessThan(1.0));
      expect((f.center.dy - p.center.dy).abs(), lessThan(1.0));
      expect((edge.top - c.top).abs(), lessThanOrEqualTo(2.0));
      expect(find.text('专辑目录'), findsNothing);
      expect(play.hitTestable(), findsOneWidget);
      expect(queue.hitTestable(), findsOneWidget);
      if (scenario.platform == KonataPlatform.windows) {
        expect(volume, findsOneWidget);
        expect(
          tester.getRect(volume).left,
          greaterThanOrEqualTo(tester.getRect(queue).right),
        );
      } else {
        expect(volume, findsNothing);
      }
      await tester.tap(queue);
      await tester.pump(const Duration(milliseconds: 300));
      expect(h.controller.snapshot.currentItem?.itemId, trackId);
      expect(h.clients.single, same(mpv));
      expect(h.controller.currentTrackPositionSeconds, closeTo(65, .1));
      expect(
        mpv.commands.where((c) => c.first == 'loadfile').length,
        loadCount,
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final scenario in [
    (
      label: 'phone-390-1x',
      size: const Size(390, 780),
      scale: 1.0,
      platform: KonataPlatform.androidPhone,
    ),
    (
      label: 'tablet-813-1x',
      size: const Size(812.8, 1219.2),
      scale: 1.0,
      platform: KonataPlatform.androidTablet,
    ),
    (
      label: 'windows-580-1x',
      size: const Size(580, 700),
      scale: 1.0,
      platform: KonataPlatform.windows,
    ),
    (
      label: 'phone-320-2x',
      size: const Size(320, 700),
      scale: 2.0,
      platform: KonataPlatform.androidPhone,
    ),
    (
      label: 'tablet-813-2x',
      size: const Size(813, 1219),
      scale: 2.0,
      platform: KonataPlatform.androidTablet,
    ),
    (
      label: 'windows-580-2x',
      size: const Size(580, 700),
      scale: 2.0,
      platform: KonataPlatform.windows,
    ),
  ]) {
    testWidgets('竖屏长曲名同排与全名提示：${scenario.label}', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = scenario.scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      if (Platform.environment['KONATA_AUDIO_CAPTURE'] != null) {
        await tester.runAsync(() async {
          final font = FontLoader('KonataNotoCJK')
            ..addFont(
              File(
                '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
              ).readAsBytes().then(ByteData.sublistView),
            );
          await font.load();
          final iconPath = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
          if (iconPath != null) {
            final icons = FontLoader(
              'MaterialIcons',
            )..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
            await icons.load();
          }
        });
      }
      await tester.binding.setSurfaceSize(scenario.size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final h = createHarness();
      addTearDown(() async {
        h.controller.dispose();
        await h.db.close();
      });
      await h.controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(
            id: 'v1',
            relativePath:
                'CD/专辑目录/01. Watch Me (Long Version for the Special Anniversary Concert).flac',
          ),
        ],
        sources: [makeTestSource()],
      );
      final mpv = h.clients.single;
      mpv.emitEvent(
        const MpvPropertyChangeEvent(
          name: 'audio-codec-name',
          replyUserdata: 14,
          format: MpvFormat.string,
          stringValue: 'flac',
        ),
      );
      mpv.emitEvent(
        const MpvPropertyChangeEvent(
          name: 'audio-params/samplerate',
          replyUserdata: 12,
          format: MpvFormat.int64,
          intValue: 96000,
        ),
      );
      mpv.emitEvent(
        const MpvPropertyChangeEvent(
          name: 'audio-params/format',
          replyUserdata: 13,
          format: MpvFormat.string,
          stringValue: 's24',
        ),
      );
      mpv.emitDuration(240.0);
      mpv.emitTimePos(65.0);
      await tester.pump();
      final current = h.controller.snapshot.currentItem!;
      final loadCount = mpv.commands.where((c) => c.first == 'loadfile').length;
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('audio_capture'),
          child: _wrapWithApp(
            ImmersiveAudioPage(
              controller: h.controller,
              paletteCache: ArtworkPaletteCache(),
              alignmentCache: SmartCoverAlignmentCache(),
              platform: scenario.platform,
              lyricsViewportBuilder: (_, viewport) => const SizedBox.expand(),
              onMinimizeToMiniBar: () {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final title = find.byKey(const ValueKey('audio_track_heading_title'));
      final format = find.byKey(const ValueKey('audio_portrait_format_badge'));
      final track = find.byKey(const ValueKey('audio_leaf_scrubber_track'));
      final play = find.byKey(
        const ValueKey('audio_portrait_play_pause_button'),
      );
      final queue = find.byKey(const ValueKey('audio_portrait_queue_button'));
      _expectScaledCover(tester, dual: false);
      final titleRect = tester.getRect(title);
      final formatRect = tester.getRect(format);
      final trackRect = tester.getRect(track);
      debugPrint(
        '${scenario.label} 曲名=$titleRect 格式=$formatRect 进度=$trackRect 播放=${tester.getRect(play)}',
      );
      await _captureAudioStage(tester, scenario.label);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('salt_smoke_playback_capsule')),
        findsNothing,
      );
      final renderedTitle = tester.widget<Text>(title);
      expect(renderedTitle.maxLines, 1);
      expect(renderedTitle.overflow, TextOverflow.ellipsis);
      expect(renderedTitle.data, current.title);
      expect(titleRect.left, closeTo(trackRect.left, 2));
      expect(formatRect.right, closeTo(trackRect.right, 2));
      expect(titleRect.right, lessThanOrEqualTo(formatRect.left));
      expect((titleRect.center.dy - formatRect.center.dy).abs(), lessThan(1));
      expect(titleRect.bottom, lessThanOrEqualTo(trackRect.top));
      expect(formatRect.bottom, lessThanOrEqualTo(trackRect.top));
      expect(find.text('专辑目录'), findsNothing);
      expect(play.hitTestable(), findsOneWidget);
      expect(queue.hitTestable(), findsOneWidget);
      if (scenario.platform == KonataPlatform.androidTablet) {
        expect(tester.getSize(play).width, greaterThan(60));
        expect(tester.getSize(queue).width, greaterThanOrEqualTo(56));
      }
      if (scenario.platform == KonataPlatform.windows) {
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(titleRect.center);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(current.title), findsNWidgets(2));
        final tip = find.text(current.title).last;
        final tipRect = tester.getRect(tip);
        expect(tipRect.bottom, lessThanOrEqualTo(titleRect.top));
        expect(tipRect.left, greaterThanOrEqualTo(12));
        expect(tipRect.right, lessThanOrEqualTo(scenario.size.width - 12));
        await _captureAudioStage(tester, '${scenario.label}-full-title');
        await mouse.removePointer();
      } else {
        await tester.longPress(title);
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(current.title), findsNWidgets(2));
        final tip = find.text(current.title).last;
        final tipRect = tester.getRect(tip);
        expect(tipRect.bottom, lessThanOrEqualTo(titleRect.top));
        expect(tipRect.left, greaterThanOrEqualTo(12));
        expect(tipRect.right, lessThanOrEqualTo(scenario.size.width - 12));
        await _captureAudioStage(tester, '${scenario.label}-full-title');
      }
      await tester.pumpWidget(const SizedBox.shrink());
      expect(h.controller.snapshot.currentItem?.itemId, current.itemId);
      expect(h.clients.single, same(mpv));
      expect(h.controller.currentTrackPositionSeconds, closeTo(65, .1));
      expect(
        mpv.commands.where((c) => c.first == 'loadfile').length,
        loadCount,
      );
    });
  }

  for (final (label, size, platform, wide) in const [
    ('桌面宽窗', Size(1440, 900), KonataPlatform.windows, true),
    ('桌面窄窗', Size(560, 720), KonataPlatform.windows, false),
    ('手机竖屏', Size(390, 780), KonataPlatform.androidPhone, false),
  ]) {
    testWidgets('底部播控随明暗主题切换而舞台不变：$label', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final h = createHarness();
      addTearDown(() async {
        h.controller.dispose();
        await h.db.close();
      });
      await h.controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        ],
        sources: [makeTestSource()],
      );
      final mpv = h.clients.single;
      mpv.emitDuration(240.0);
      mpv.emitTimePos(65.0);
      await tester.pump();
      final track = h.controller.snapshot.currentItem;
      final loadCount = mpv.commands.where((c) => c.first == 'loadfile').length;
      final stage = ImmersiveAudioPage(
        controller: h.controller,
        paletteCache: ArtworkPaletteCache(),
        alignmentCache: SmartCoverAlignmentCache(),
        platform: platform,
        lyricsViewportBuilder: (_, viewport) => const SizedBox.expand(),
      );
      const captureKey = ValueKey('audio_theme_switch_raster');
      final play = find.byKey(
        ValueKey(
          wide
              ? 'audio_desktop_play_pause_button'
              : 'audio_portrait_play_pause_button',
        ),
      );
      final progress = find.byKey(
        ValueKey(
          wide ? 'salt_smoke_top_progress_line' : 'audio_leaf_scrubber_track',
        ),
      );
      final queue = find.byKey(
        ValueKey(
          wide ? 'audio_desktop_queue_button' : 'audio_portrait_queue_button',
        ),
      );
      final stageBackdrop = find.byKey(
        const ValueKey('salt_audio_aurora_backdrop'),
      );
      Rect? previousPlay;
      Color? initialBackdrop;
      for (final dark in [false, true, false]) {
        await tester.pumpWidget(
          _wrapWithApp(
            RepaintBoundary(key: captureKey, child: stage),
            theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        final palette = dark ? KonataPalette.dark : KonataPalette.light;
        final backdrop = tester.widget<ColoredBox>(stageBackdrop).color;
        initialBackdrop ??= backdrop;
        expect(backdrop, initialBackdrop);
        expect(backdrop.computeLuminance(), lessThan(.04));
        final playRect = tester.getRect(play);
        previousPlay ??= playRect;
        expect(playRect, previousPlay);
        expect(playRect.width, wide ? 40 : 60);
        expect(play.hitTestable(), findsOneWidget);
        final ink = tester
            .widget<Icon>(
              find.descendant(of: play, matching: find.byType(Icon)),
            )
            .color!;
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(captureKey),
        );
        final sample = boundary.globalToLocal(
          Offset(playRect.center.dx, playRect.bottom - 5),
        );
        final painted = await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final bytes = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            final index =
                (sample.dy.floor() * image.width + sample.dx.floor()) * 4;
            return Color.fromARGB(
              bytes.getUint8(index + 3),
              bytes.getUint8(index),
              bytes.getUint8(index + 1),
              bytes.getUint8(index + 2),
            );
          } finally {
            image.dispose();
          }
        });
        expect(painted, isNotNull);
        expect(
          painted!.computeLuminance(),
          dark ? lessThan(.15) : greaterThan(.48),
        );
        expect(ink.r, closeTo(palette.textPrimary.r, .001));
        final heading = tester
            .widget<Text>(
              find.byKey(const ValueKey('audio_track_heading_title')),
            )
            .style!
            .color!;
        expect(_contrast(ink, painted), greaterThan(3));
        expect(_contrast(heading, painted), greaterThan(4.5));
        expect(tester.widget<GestureDetector>(progress).onTapDown, isNotNull);
        expect(h.controller.snapshot.currentItem, same(track));
        expect(h.controller.currentTrackPositionSeconds, closeTo(65, .1));
      }
      expect(
        Focus.of(tester.element(find.byType(AudioAuroraBackdrop))).hasFocus,
        isTrue,
      );
      final wasPlaying = h.controller.playingListenable.value;
      await tester.tap(play);
      await tester.pump();
      expect(h.controller.playingListenable.value, isNot(wasPlaying));
      final queueState = find.byKey(
        ValueKey(
          wide ? 'audio_desktop_queue_stage' : 'audio_portrait_queue_stage',
        ),
      );
      await tester.tap(queue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(queueState, findsOneWidget);
      expect(tester.widget<KonataCapsuleIconButton>(queue).tooltip, '歌词');
      await tester.tap(queue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(queueState, findsNothing);
      final progressRect = tester.getRect(progress);
      await tester.tapAt(
        Offset(
          progressRect.left + progressRect.width / 2,
          progressRect.center.dy,
        ),
      );
      await tester.pump();
      expect(h.controller.currentTrackPositionSeconds, closeTo(120.0, 2));
      expect(mpv.commands.lastWhere((c) => c.first == 'seek'), [
        'seek',
        '120.000',
        'absolute',
      ]);
      expect(h.controller.snapshot.currentItem, same(track));
      expect(
        mpv.commands.where((c) => c.first == 'loadfile').length,
        loadCount,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Salt 级舞台在浅色系统主题下保持恒定深邃暗底、纯白发光排版、无白边倒影与烟熏顶边胶囊', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });

    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
      ],
      sources: [makeTestSource()],
    );

    final mpv = h.clients.single;
    mpv.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-codec-name',
        replyUserdata: 14,
        format: MpvFormat.string,
        stringValue: 'flac',
      ),
    );
    mpv.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-params/samplerate',
        replyUserdata: 12,
        format: MpvFormat.int64,
        intValue: 96000,
      ),
    );
    mpv.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-params/format',
        replyUserdata: 13,
        format: MpvFormat.string,
        stringValue: 's24',
      ),
    );
    await tester.pump();

    await tester.pumpWidget(
      _wrapWithApp(
        theme: KonataTheme.lightTheme(),
        ImmersiveAudioPage(
          controller: h.controller,
          paletteCache: ArtworkPaletteCache(),
          alignmentCache: SmartCoverAlignmentCache(),
          desktopRelayAvailable: true,
          onMinimizeToMiniBar: () {},
        ),
      ),
    );
    await tester.pump();

    // 1. 外部传入浅色主题时，背景基底仍锁定恒定深邃暗光域，绝不漂白成浅灰底墙。
    final backdrop = tester.widget<ColoredBox>(
      find.byKey(const ValueKey('salt_audio_aurora_backdrop')),
    );
    expect(backdrop.color.computeLuminance(), lessThan(0.04));

    // 2. 封面默认关闭硬白边，水面倒影具备高斯模糊层。
    final coverArt = tester.widget<AudioCoverArtworkView>(
      find.byType(AudioCoverArtworkView).first,
    );
    expect(coverArt.showBorder, isFalse);
    expect(find.byType(ImageFiltered), findsWidgets);

    // 3. 宽屏底部呈现超轻烟熏玻璃顶边发光进度胶囊，右侧一键切换歌词/队列。
    final glassFinder = find.byKey(
      const ValueKey('salt_smoke_playback_capsule'),
    );
    expect(glassFinder, findsOneWidget);
    final glass = tester.widget<KonataGlassCapsule>(glassFinder);
    expect(glass.backdropFilter, KonataTheme.blurFilterOverlay);
    expect(glass.showBorder, isTrue);
    expect(
      find.descendant(
        of: glassFinder,
        matching: find.byType(KonataAdaptiveBackdropBlur),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('salt_smoke_top_progress_line')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('desktop_tab_queue_chip')), findsNothing);
    final format = find.byKey(const ValueKey('audio_format_badge'));
    expect(format, findsOneWidget);
    expect(
      find.descendant(
        of: glassFinder,
        matching: find.byKey(const ValueKey('audio_track_heading_title')),
      ),
      findsOneWidget,
    );
    await tester.tap(format);
    await tester.pump();
    expect(find.text('音频安全设置'), findsNothing);
    expect(
      find.byKey(const ValueKey('salt_smoke_playback_capsule')),
      findsOneWidget,
    );
    final playPause = find.byKey(
      const ValueKey('audio_desktop_play_pause_button'),
    );
    final playButton = tester.widget<KonataCapsuleIconButton>(playPause);
    expect(playButton.highlighted, isFalse);
    expect(playButton.showHoverBackground, isFalse);
    expect(playButton.fixedSize, 40);
    final menu = find.byKey(const ValueKey('audio_top_menu_button'));
    final closedMenu = tester.widget<KonataCapsuleIconButton>(menu);
    expect(closedMenu.highlighted, isFalse);
    expect(closedMenu.showHoverBackground, isFalse);
    expect(closedMenu.fixedSize, 36);
    await tester.tap(menu);
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey('audio_unified_menu_overlay')),
      findsOneWidget,
    );
    final menuPanel = tester.widget<KonataGlassPanel>(
      find
          .descendant(
            of: find.byKey(const ValueKey('audio_unified_menu_overlay')),
            matching: find.byType(KonataGlassPanel),
          )
          .first,
    );
    expect(menuPanel.backdropFilter, KonataTheme.blurFilterOverlay);
    expect(menuPanel.insetContentForBorder, isFalse);
    expect(menuPanel.surfaceColor, const Color(0xE014111C));
    expect(menuPanel.corners, BorderRadius.circular(22));
    final openedMenu = tester.widget<KonataCapsuleIconButton>(menu);
    expect(openedMenu.highlighted, isFalse);
    expect(openedMenu.showHoverBackground, isFalse);
    expect(openedMenu.icon, closedMenu.icon);
    await tester.tap(menu);
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey('audio_unified_menu_overlay')),
      findsNothing,
    );
    final queue = find.byKey(const ValueKey('audio_desktop_queue_button'));
    expect(queue, findsOneWidget);
    expect(tester.widget<KonataCapsuleIconButton>(queue).highlighted, isFalse);
    expect(
      tester.widget<KonataCapsuleIconButton>(queue).icon,
      Icons.queue_music_rounded,
    );
    expect(
      find.byKey(const ValueKey('immersive_cover_reflection')),
      findsOneWidget,
    );
    await tester.tap(queue);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey('audio_desktop_queue_stage')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('audio_desktop_lyrics_stage')),
      findsNothing,
    );
    expect(find.byType(KonataGlassSideSheet), findsNothing);
    expect(tester.widget<KonataCapsuleIconButton>(queue).highlighted, isFalse);
    expect(
      tester.widget<KonataCapsuleIconButton>(queue).icon,
      Icons.lyrics_outlined,
    );
    expect(find.byKey(const ValueKey('audio_playing_bars')), findsOneWidget);
    expect(find.text('Second Song'), findsOneWidget);
    await tester.tap(queue);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey('audio_desktop_lyrics_stage')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('audio_desktop_queue_stage')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 手机随视口旋转、竖屏无作品详情、保留格式徽标与统一播放菜单', (tester) async {
    final recordedOrientations = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'SystemChrome.setPreferredOrientations') {
            recordedOrientations.add(call.arguments);
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await tester.binding.setSurfaceSize(const Size(390, 780));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final h = createHarness();
    addTearDown(() async {
      h.controller.dispose();
      await h.db.close();
    });

    await h.controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
      ],
      sources: [makeTestSource()],
    );

    final mpv = h.clients.single;
    mpv.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-codec-name',
        replyUserdata: 14,
        format: MpvFormat.string,
        stringValue: 'flac',
      ),
    );
    mpv.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-params/samplerate',
        replyUserdata: 12,
        format: MpvFormat.int64,
        intValue: 96000,
      ),
    );
    mpv.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-params/format',
        replyUserdata: 13,
        format: MpvFormat.string,
        stringValue: 's32',
      ),
    );
    mpv.emitEvent(
      const MpvPropertyChangeEvent(
        name: 'audio-bitrate',
        replyUserdata: 16,
        format: MpvFormat.int64,
        intValue: 726000,
      ),
    );
    await tester.pump();

    expect(h.controller.snapshot.bitrateKbps, 726);
    expect(h.controller.snapshot.bitDepth, 32);

    final extraPanels = <PlayerSidePanelContribution>[
      PlayerSidePanelContribution(
        id: 'lyrics_control',
        label: '歌词换源与校准',
        iconKey: 'lyrics',
        order: 10,
        supportedModes: const <PlayerMediaMode>{PlayerMediaMode.audio},
        viewBuilder: (ctx) => Column(
          key: const ValueKey('embedded_lyrics_menu_slot'),
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('已内嵌:${ctx.arguments['embedded']}'),
            const Text('双语开关 / -0.2s / 归零 / +0.2s'),
          ],
        ),
      ),
    ];

    await tester.pumpWidget(
      _wrapWithApp(
        theme: KonataTheme.lightTheme(),
        ImmersiveAudioPage(
          controller: h.controller,
          paletteCache: ArtworkPaletteCache(),
          alignmentCache: SmartCoverAlignmentCache(),
          platform: KonataPlatform.androidPhone,
          extraSidePanels: extraPanels,
          onMinimizeToMiniBar: () {},
          lyricsViewportBuilder: (_, viewport) => Center(
            child: Text(
              'Pure Lyrics:${viewport.trackKey}',
              key: const ValueKey('pure_portrait_lyrics_view'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final bars = tester.widget<KonataSystemBars>(find.byType(KonataSystemBars));
    expect(bars.statusSurface, KonataTheme.cinemaObsidian);
    expect(bars.navigationSurface, KonataTheme.cinemaObsidian);
    expect(bars.paintSafeArea, isTrue);
    final playPause = find.byKey(
      const ValueKey('audio_portrait_play_pause_button'),
    );
    final playButton = tester.widget<KonataCapsuleIconButton>(playPause);
    expect(playButton.highlighted, isFalse);
    expect(playButton.showHoverBackground, isFalse);
    expect(playButton.fixedSize, 60);
    expect(playButton.size, 34);
    final expectedIcon = h.controller.playingListenable.value
        ? Icons.pause_rounded
        : Icons.play_arrow_rounded;
    expect(playButton.icon, expectedIcon);
    expect(tester.getSize(playPause), const Size(60, 60));

    // 进入音频舞台不覆盖系统方向，随真实视口切换布局。
    expect(recordedOrientations, isEmpty);

    // 2. 封面态顶栏中央留空，彻底移除「作品详情」按钮，格式徽标直接位于曲名右侧。
    expect(
      find.byKey(const ValueKey('portrait_top_empty_center')),
      findsOneWidget,
    );
    expect(find.textContaining('作品详情'), findsNothing);
    final titleRect = tester.getRect(find.text('First Song'));
    void expectOrdinarySpec(Finder badge) {
      expect(tester.widget<KonataSpecBadge>(badge).label, 'FLAC · 96 kHz');
      final tooltip = find
          .ancestor(of: badge, matching: find.byType(KonataTooltip))
          .first;
      expect(
        tester.widget<KonataTooltip>(tooltip).message,
        '源编码：FLAC · 解码采样率：96 kHz',
      );
    }

    final badgeFinder = find.byKey(
      const ValueKey('audio_portrait_format_badge'),
    );
    expect(badgeFinder, findsOneWidget);
    expectOrdinarySpec(badgeFinder);
    final badgeRect = tester.getRect(badgeFinder);
    expect(
      tester.getRect(find.byKey(const ValueKey('audio_track_heading'))).bottom,
      lessThanOrEqualTo(
        tester
            .getRect(find.byKey(const ValueKey('audio_leaf_scrubber_track')))
            .top,
      ),
    );
    expect(badgeRect.left, greaterThanOrEqualTo(titleRect.right - 2.0));
    expect((badgeRect.center.dy - titleRect.center.dy).abs(), lessThan(24.0));

    // 3. 轻触封面切入歌词态：顶部中央淡入迷你封面返回胶囊，轻触返回封面。
    await tester.tap(find.byKey(const ValueKey('portrait_cover')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey('pure_portrait_lyrics_view')),
      findsOneWidget,
    );
    final miniPillFinder = find.byKey(
      const ValueKey('portrait_top_mini_cover_pill'),
    );
    expect(miniPillFinder, findsOneWidget);
    await tester.tap(miniPillFinder);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('portrait_cover')), findsOneWidget);

    // 4. 点击右上角菜单：统一呈现无损输出链路信息及 embedded=true 动态歌词面板。
    final menu = find.byKey(const ValueKey('audio_top_menu_button'));
    final closedMenu = tester.widget<KonataCapsuleIconButton>(menu);
    expect(closedMenu.highlighted, isFalse);
    expect(closedMenu.showHoverBackground, isFalse);
    expect(closedMenu.fixedSize, 44);
    await tester.tap(menu);
    await tester.pump(const Duration(milliseconds: 220));
    final menuPanel = tester.widget<KonataGlassPanel>(
      find
          .descendant(
            of: find.byKey(const ValueKey('audio_unified_menu_overlay')),
            matching: find.byType(KonataGlassPanel),
          )
          .first,
    );
    expect(menuPanel.backdropFilter, KonataTheme.blurFilterOverlay);
    expect(menuPanel.insetContentForBorder, isFalse);
    expect(
      menuPanel.corners,
      const BorderRadius.vertical(top: Radius.circular(24)),
    );
    final openedMenu = tester.widget<KonataCapsuleIconButton>(menu);
    expect(openedMenu.highlighted, isFalse);
    expect(openedMenu.showHoverBackground, isFalse);
    expect(openedMenu.icon, closedMenu.icon);
    expect(
      find.byKey(const ValueKey('audio_unified_menu_overlay')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('audio_lossless_chain_card')),
      findsOneWidget,
    );
    expect(find.textContaining('源编码：FLAC'), findsOneWidget);
    expect(find.textContaining('解码采样率：96 kHz'), findsOneWidget);
    expect(find.textContaining('输出模式：'), findsOneWidget);
    expect(find.textContaining('726 kbps'), findsNothing);
    expect(find.textContaining('32 bit'), findsNothing);
    final embedded = find.byKey(const ValueKey('embedded_lyrics_menu_slot'));
    final menuBefore = tester.widget<Column>(embedded);
    for (final rate in [48000, 96000]) {
      mpv.emitEvent(
        MpvPropertyChangeEvent(
          name: 'audio-params/samplerate',
          replyUserdata: 12,
          format: MpvFormat.int64,
          intValue: rate,
        ),
      );
      await tester.pump();
      await tester.pump();
      final label = '${rate ~/ 1000} kHz';
      expect(find.textContaining('解码采样率：$label'), findsOneWidget);
      expect(find.text('FLAC · $label'), findsOneWidget);
      expect(tester.widget<Column>(embedded), same(menuBefore));
    }
    expect(
      find.byKey(const ValueKey('embedded_lyrics_menu_slot')),
      findsOneWidget,
    );
    expect(find.text('已内嵌:true'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 多视口与横竖屏切换保留当前会话和队列面板，禁止播放器重建。
    await tester.tap(menu);
    await tester.pump(const Duration(milliseconds: 300));
    mpv.emitDuration(240.0);
    mpv.emitTimePos(65.0);
    await tester.pump();
    final rotationTrack = h.controller.snapshot.currentItem!.itemId;
    final rotationLoadCount = mpv.commands
        .where((c) => c.first == 'loadfile')
        .length;
    await tester.tap(find.byKey(const ValueKey('audio_portrait_queue_button')));
    await tester.pump(const Duration(milliseconds: 300));
    for (final scenario in <({Size size, KonataPlatform platform})>[
      (size: const Size(390, 780), platform: KonataPlatform.androidPhone),
      (size: const Size(780, 380), platform: KonataPlatform.androidPhone),
      (size: const Size(768, 1024), platform: KonataPlatform.androidTablet),
      (size: const Size(1024, 700), platform: KonataPlatform.androidTablet),
      (size: const Size(1440, 900), platform: KonataPlatform.windows),
    ]) {
      await tester.binding.setSurfaceSize(scenario.size);
      await tester.pumpWidget(
        _wrapWithApp(
          theme: KonataTheme.lightTheme(),
          ImmersiveAudioPage(
            controller: h.controller,
            paletteCache: ArtworkPaletteCache(),
            alignmentCache: SmartCoverAlignmentCache(),
            platform: scenario.platform,
            extraSidePanels: extraPanels,
            desktopRelayAvailable: true,
            onMinimizeToMiniBar: () {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final wide = scenario.size.width >= scenario.size.height;
      expect(
        find.byKey(
          ValueKey(
            wide ? 'audio_desktop_queue_stage' : 'audio_portrait_queue_stage',
          ),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          ValueKey(
            wide
                ? 'salt_smoke_playback_capsule'
                : 'salt_portrait_bottom_controls',
          ),
        ),
        findsOneWidget,
      );
      final mountedBadge = find.byKey(
        ValueKey(wide ? 'audio_format_badge' : 'audio_portrait_format_badge'),
      );
      expect(mountedBadge, findsOneWidget);
      expectOrdinarySpec(mountedBadge);
      expect(h.controller.snapshot.currentItem!.itemId, rotationTrack);
      expect(h.clients.single, same(mpv));
      expect(h.controller.currentTrackPositionSeconds, closeTo(65, .1));
      expect(
        mpv.commands.where((c) => c.first == 'loadfile').length,
        rotationLoadCount,
      );
      if (scenario.platform != KonataPlatform.windows) {
        expect(find.byType(KonataVolumeControl), findsNothing);
      }
      expect(recordedOrientations, isEmpty);
      expect(tester.takeException(), isNull);
    }

    // 页面销毁同样不覆盖系统方向设置。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(recordedOrientations, isEmpty);
  });

  for (final desktop in [false, true]) {
    testWidgets('音频小窗随宿主主题切换且播放会话不变：$desktop', (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final window = SpyHostWindowPort();
      final h = createHarness(windowPort: window);
      addTearDown(() async {
        h.controller.dispose();
        await h.db.close();
        await window.dispose();
      });
      await h.controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01. First Song.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Second Song.flac'),
        ],
        sources: [makeTestSource()],
      );
      if (desktop) await h.controller.setDesktopMiniWindow(true);
      final originalClient = h.clients.single;
      final originalTrack = h.controller.snapshot.currentItem!.itemId;
      final paletteCache = ArtworkPaletteCache();
      final alignmentCache = SmartCoverAlignmentCache();
      final offset = ValueNotifier(const Offset(180.0, 180.0));
      addTearDown(offset.dispose);
      Widget host(bool dark) => MaterialApp(
        theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
        themeAnimationDuration: Duration.zero,
        home: Scaffold(
          body: desktop
              ? ImmersiveAudioPage(
                  controller: h.controller,
                  paletteCache: paletteCache,
                  alignmentCache: alignmentCache,
                  desktopMiniWindowSupported: true,
                )
              : MiniAudioBar(
                  controller: h.controller,
                  dragOffsetNotifier: offset,
                  desktopMiniWindowSupported: true,
                ),
        ),
      );

      final disc = find.byKey(const ValueKey('mini_audio_disc_surface'));
      final expanded = find.byKey(
        const ValueKey('mini_audio_expanded_capsule'),
      );
      final title = find.byKey(const ValueKey('mini_audio_track_title'));
      await tester.pumpWidget(host(true));
      await tester.pump();
      expect(disc, findsOneWidget);
      await tester.tap(disc);
      await tester.pump();
      expect(expanded, findsOneWidget);
      final initialBounds = tester.getRect(expanded);
      final initialElement = tester.element(expanded);

      for (final dark in [true, false, true]) {
        await tester.pumpWidget(host(dark));
        await tester.pump(const Duration(milliseconds: 300));
        final glassFinder = find.descendant(
          of: expanded,
          matching: find.byType(KonataGlassCapsule),
        );
        final capsule = tester.widget<KonataGlassCapsule>(glassFinder);
        final palette = tester.element(glassFinder).palette;
        expect(palette.isDark, dark);
        expect(capsule.solidBackdropColor, isNotNull);
        expect(capsule.solidBackdropColor!.a, 1);
        final material = tester
            .widgetList<DecoratedBox>(
              find.descendant(
                of: glassFinder,
                matching: find.byType(DecoratedBox),
              ),
            )
            .map((box) => box.decoration)
            .whereType<BoxDecoration>()
            .firstWhere((decoration) => decoration.gradient != null);
        final gradient = material.gradient! as LinearGradient;
        final foreground = tester.widget<Text>(title).style!.color!;
        final buttons = tester.widgetList<KonataCapsuleIconButton>(
          find.descendant(
            of: expanded,
            matching: find.byType(KonataCapsuleIconButton),
          ),
        );
        for (final color in gradient.colors) {
          final background = Color.alphaBlend(
            color,
            capsule.solidBackdropColor!,
          );
          expect(_contrast(foreground, background), greaterThanOrEqualTo(4.5));
          for (final button in buttons) {
            expect(
              _contrast(button.color, background),
              greaterThanOrEqualTo(3),
            );
          }
        }
        expect(tester.element(expanded), same(initialElement));
        expect(tester.getRect(expanded), initialBounds);
        expect(h.clients.single, same(originalClient));
        expect(h.controller.snapshot.currentItem!.itemId, originalTrack);
        expect(tester.takeException(), isNull);
      }
      await tester.tap(find.byTooltip('下一曲'));
      await tester.pump();
      expect(h.controller.snapshot.currentItem!.itemId, isNot(originalTrack));
      expect(find.text('Second Song'), findsOneWidget);
      await tester.tap(find.byTooltip('收起'));
      await tester.pump();
      expect(disc, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
