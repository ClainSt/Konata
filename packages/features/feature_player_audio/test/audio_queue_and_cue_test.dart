import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'test_fakes.dart';

void main() {
  const sampleCue = '''
PERFORMER "結束バンド"
TITLE "結束バンド (CD)"
FILE "album.flac" WAVE
  TRACK 01 AUDIO
    TITLE "青春コンプレックス"
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    TITLE "ひとりぼっち東京"
    INDEX 01 03:23:00
  TRACK 03 AUDIO
    TITLE "Distortion!!"
    INDEX 01 07:15:00
''';

  group('AudioPlaybackQueueBuilder 纯队列与 CUE 构建测试', () {
    group('精确定位', () {
      final source = makeTestSource();
      final work = makeTestWork();
      final sheet = CueParser.parseText(sampleCue);
      final upper = makeTestCdVariant(id: 'A', relativePath: 'CD/Album.flac');
      final lower = makeTestCdVariant(id: 'a', relativePath: 'CD/album.flac');
      final upperCue = makeTestCdVariant(id: 'C', relativePath: 'CD/Album.cue');
      final lowerCue = makeTestCdVariant(id: 'c', relativePath: 'CD/album.cue');

      List<AudioQueueItem> build(List<MediaVariantRecord> files) =>
          AudioPlaybackQueueBuilder.buildInitialQueue(
            work: work,
            variants: files,
            sourceById: {source.id.value: source},
          );

      test('文件编号优先于同路径和仅大小写不同的其他版本', () {
        final duplicate = makeTestCdVariant(
          id: 'dup',
          relativePath: upper.relativePath,
        );
        final queue = build([upper, lower, duplicate]);
        for (final selected in [upper, lower, duplicate]) {
          final index = AudioPlaybackQueueBuilder.resolveTargetQueueIndex(
            queue: queue,
            initialVariant: selected,
          );
          expect(queue[index].variantId, selected.id);
        }
      });

      test('文件编号失效后优先同源且大小写一致的路径', () {
        final queue = build([upper, lower]);
        for (final selected in [upper, lower]) {
          final index = AudioPlaybackQueueBuilder.resolveTargetQueueIndex(
            queue: queue,
            initialVariant: makeTestCdVariant(
              id: 'old',
              relativePath: '/${selected.relativePath}',
            ),
          );
          expect(queue[index].variantId, selected.id);
        }
      });

      test('同源同名的两份清单分开配对，恢复单轨只展开对应版本', () {
        final queue = build([upper, upperCue, lower, lowerCue]);
        expect(queue, hasLength(2));
        for (final (audio, cue) in [(upper, upperCue), (lower, lowerCue)]) {
          expect(
            queue
                .singleWhere((item) => item.variantId == audio.id)
                .cueSheetPath,
            cue.relativePath,
          );
          for (final selected in [cue, audio]) {
            final expanded = AudioPlaybackQueueBuilder.expandInitialCue(
              queue: queue,
              work: work,
              initialVariant: selected,
              sheet: sheet,
            );
            expect(expanded, hasLength(4));
            final hit = AudioPlaybackQueueBuilder.resolveTargetQueueIndex(
              queue: expanded,
              initialVariant: selected,
              initialCueTrackIndex: 2,
            );
            expect(expanded[hit].variantId, audio.id);
            expect(expanded[hit].cueTrackIndex, 2);
            expect(expanded[hit].cueSheetPath, cue.relativePath);
          }
        }
      });

      test('大小写不同目录中的异名清单各自找唯一的同目录音频', () {
        final queue = build([
          for (final path in [
            'CD/main.flac',
            'CD/Disc.cue',
            'cd/alt.flac',
            'cd/Track.cue',
          ])
            makeTestCdVariant(id: path, relativePath: path),
        ]);
        expect(queue, hasLength(2));
        expect(
          {for (final item in queue) item.relativePath: item.cueSheetPath},
          {'CD/main.flac': 'CD/Disc.cue', 'cd/alt.flac': 'cd/Track.cue'},
        );
      });

      test('同名但不同编码的文件按原大小写配对', () {
        final queue = build([
          upper,
          upperCue,
          lowerCue,
          makeTestCdVariant(id: 'wav', relativePath: 'CD/album.wav'),
        ]);
        expect(queue, hasLength(2));
        expect(
          {for (final item in queue) item.relativePath: item.cueSheetPath},
          {
            'CD/Album.flac': upperCue.relativePath,
            'CD/album.wav': lowerCue.relativePath,
          },
        );
      });

      test('多个模糊候选不展开未选中的清单', () {
        final queue = build([upper, lower, upperCue, lowerCue]);
        expect(
          AudioPlaybackQueueBuilder.expandInitialCue(
            queue: queue,
            work: work,
            sheet: sheet,
            initialVariant: makeTestCdVariant(
              id: 'old',
              relativePath: 'CD/ALBUM.CUE',
            ),
          ),
          same(queue),
        );
      });

      test('旧版本共用清单时仍须按文件编号选择分轨', () {
        final queue = AudioPlaybackQueueBuilder.expandInitialCue(
          queue: build([upper, lower, upperCue]),
          work: work,
          initialVariant: upperCue,
          sheet: sheet,
        );
        expect(queue, hasLength(6));
        for (final selected in [upper, lower]) {
          final index = AudioPlaybackQueueBuilder.resolveTargetQueueIndex(
            queue: queue,
            initialVariant: selected,
            initialCueTrackIndex: 2,
          );
          expect(queue[index].variantId, selected.id);
          expect(queue[index].cueTrackIndex, 2);
        }
      });
    });

    test('历史展开保留同源同路径的全部版本、其他来源与孤立清单，不修改原队列', () {
      final work = makeTestWork();
      final a = makeTestSource(id: 'a'), b = makeTestSource(id: 'b');
      final sheet = CueParser.parseText(sampleCue);
      final first = makeTestCdVariant(
        id: 'audio1',
        sourceId: 'a',
        relativePath: 'CD/Album.flac',
      );
      final cue = makeTestCdVariant(
        id: 'cue',
        sourceId: 'a',
        relativePath: 'CD/Album.cue',
      );
      final orphan = makeTestCdVariant(
        id: 'orphan',
        sourceId: 'b',
        relativePath: 'Alt/Album.cue',
      );
      final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
        work: work,
        variants: [
          first,
          cue,
          orphan,
          makeTestCdVariant(
            id: 'audio2',
            sourceId: 'a',
            relativePath: r'CD\ALBUM.FLAC',
          ),
          makeTestCdVariant(
            id: 'audio3',
            sourceId: 'b',
            relativePath: 'CD/Album.flac',
          ),
          makeTestCdVariant(
            id: 'other',
            sourceId: 'b',
            relativePath: 'CD/Album.cue',
          ),
        ],
        sourceById: {'a': a, 'b': b},
      );
      expect(queue, hasLength(4));
      for (final variant in [first, cue]) {
        final expanded = AudioPlaybackQueueBuilder.expandInitialCue(
          queue: queue,
          work: work,
          initialVariant: variant,
          sheet: sheet,
        );
        expect(expanded, hasLength(8));
        expect(queue.every((item) => !item.isCueTrack), isTrue);
        expect(expanded.last.variantId, orphan.id);
        for (final id in ['audio1', 'audio2']) {
          final tracks = expanded.where((item) => item.variantId.value == id);
          expect(tracks.map((item) => item.cueTrackIndex), [1, 2, 3]);
          expect(tracks.map((item) => item.startSeconds), [0, 203, 435]);
          expect(tracks.map((item) => item.endSeconds), [203, 435, null]);
          expect(
            tracks.every((item) => item.cueSheetPath == cue.relativePath),
            isTrue,
          );
        }
        expect(
          expanded
              .where((item) => item.sourceId == b.id)
              .every((item) => !item.isCueTrack),
          isTrue,
        );
        expect(
          AudioPlaybackQueueBuilder.expandInitialCue(
            queue: expanded,
            work: work,
            initialVariant: variant,
            sheet: sheet,
          ),
          same(expanded),
        );
      }
      expect(
        AudioPlaybackQueueBuilder.expandInitialCue(
          queue: queue,
          work: work,
          initialVariant: orphan,
          sheet: sheet,
        ),
        same(queue),
      );
    });

    test('专辑筛选保持路径大小写、多碟通用名和原始排序，失效时回退全部', () {
      final source = makeTestSource();
      final variants = [
        for (final path in [
          'CD/Album/Disc 2/Track02.flac',
          'CD/ALBUM/CD1/Track01.flac',
          'CD/Other/03. Song.flac',
          '/CD/Album/CD1/04. Finale.flac',
        ])
          makeTestCdVariant(id: 'file-$path', relativePath: path),
      ];
      List<AudioQueueItem> build(String key) =>
          AudioPlaybackQueueBuilder.buildInitialQueue(
            work: makeTestWork(),
            variants: variants,
            sourceById: {source.id.value: source},
            activeAlbumKey: key,
          );
      final filtered = build('  CD/album ');
      expect(filtered.map((v) => v.album), ['Album', 'ALBUM', 'Album']);
      expect(filtered.map((v) => v.title), [
        'Finale',
        'ALBUM · Disc 1 · Track01',
        'Album · Disc 2 · Track02',
      ]);
      expect(build('CD/removed').last.title, 'Song');
      expect(build('CD/removed'), hasLength(4));
      expect(variants.first.relativePath, 'CD/Album/Disc 2/Track02.flac');
    });

    test('两个源的同一路径独立建队，异名回退与分轨定位不跨源', () {
      final a = makeTestSource(id: 'a');
      final b = makeTestSource(id: 'b');
      final cue = makeTestCdVariant(
        id: 'cue',
        sourceId: 'b',
        relativePath: 'CD/album.cue',
      );
      final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
        work: makeTestWork(),
        variants: [
          for (final source in ['a', 'b'])
            makeTestCdVariant(
              id: source,
              sourceId: source,
              relativePath: 'CD/album.flac',
            ),
          cue,
          makeTestCdVariant(
            id: 'other',
            sourceId: 'a',
            relativePath: 'Alt/Other.cue',
          ),
          makeTestCdVariant(
            id: 'only',
            sourceId: 'b',
            relativePath: 'Alt/Only.flac',
          ),
        ],
        sourceById: {'a': a, 'b': b},
        initialVariant: cue,
        initialCueSheet: CueParser.parseText(sampleCue),
      );
      final standalone = queue.singleWhere((v) => v.variantId.value == 'a');
      expect(standalone.cueSheetPath, isNull);
      expect(
        queue.singleWhere((v) => v.variantId.value == 'only').cueSheetPath,
        isNull,
      );
      expect(queue.last.variantId.value, 'other');
      final tracks = queue.where((v) => v.variantId.value == 'b');
      expect(tracks.map((v) => v.cueTrackIndex), [1, 2, 3]);
      final target = AudioPlaybackQueueBuilder.resolveTargetQueueIndex(
        queue: [standalone, ...tracks],
        initialVariant: tracks.first.variant,
      );
      expect(target, 1);
    });

    test('同名音频优先，目录中有多首候选时保留孤立清单', () {
      final source = makeTestSource();
      final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
        work: makeTestWork(),
        variants: [
          for (final path in [
            'Disc/A.wav',
            'Disc/A.flac',
            'Disc/B.flac',
            'Disc/a.CUE',
            'Disc/Other.cue',
            'single/Only.ape',
            r'/Single\Whole.cue',
            'empty/NoAudio.cue',
          ])
            makeTestCdVariant(id: 'v$path', relativePath: path),
        ],
        sourceById: {source.id.value: source},
      );
      expect(queue.map((item) => (item.relativePath, item.cueSheetPath)), [
        ('Disc/A.flac', 'Disc/a.CUE'),
        ('Disc/A.wav', null),
        ('Disc/B.flac', null),
        ('single/Only.ape', r'/Single\Whole.cue'),
        ('Disc/Other.cue', 'Disc/Other.cue'),
        ('empty/NoAudio.cue', 'empty/NoAudio.cue'),
      ]);
    });

    test('批量异名清单仅配对同目录唯一音频并保持队列顺序', () {
      final work = makeTestWork();
      final source = makeTestSource();
      final albums = List.generate(
        200,
        (i) => 'CD/专辑${i.toString().padLeft(3, '0')}',
      );
      final variants = [
        for (final album in albums.reversed) ...[
          makeTestCdVariant(id: 'cue-$album', relativePath: '$album/Disc.cue'),
          makeTestCdVariant(
            id: 'audio-$album',
            relativePath: '$album/Album.flac',
          ),
        ],
      ];
      final times = <int>[];
      for (var round = 0; round <= 5; round++) {
        final watch = Stopwatch()..start();
        final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
          work: work,
          variants: variants,
          sourceById: {source.id.value: source},
        );
        watch.stop();
        if (round > 0) times.add(watch.elapsedMicroseconds);
        expect(queue.map((item) => (item.relativePath, item.cueSheetPath)), [
          for (final album in albums) ('$album/Album.flac', '$album/Disc.cue'),
        ]);
      }
      stdout.writeln('异名清单配对建队（微秒）$times');
    });

    test('支持过滤非 CD 资产、配对整轨 .cue、自动展开虚拟分轨与安全折叠', () {
      final work = makeTestWork();
      final source = makeTestSource();
      final variants = [
        MediaVariantRecord(
          id: VariantId('v_vid'),
          workId: work.id,
          sourceId: source.id,
          relativePath: 'EP01.mkv',
          fileName: 'EP01.mkv',
          fileSize: 1024,
          assetKind: AssetKind.video,
        ),
        makeTestCdVariant(id: 'v_album', relativePath: 'CD/album.flac'),
        makeTestCdVariant(id: 'v_cue', relativePath: 'CD/album.cue'),
        makeTestCdVariant(
          id: 'v_single',
          relativePath: 'Disc 2/04. Bonus.flac',
        ),
      ];

      final initialCue = CueParser.parseText(sampleCue);
      final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
        work: work,
        variants: variants,
        sourceById: {source.id.value: source},
        initialVariant: variants[1],
        initialCueSheet: initialCue,
        initialCueTrackIndex: 2,
      );

      // album.flac 配对的 .cue 应被自动展开为 3 条分轨 + 1 条单曲。
      expect(queue.length, 4);
      expect(queue[0].isCueTrack, isTrue);
      expect(queue[0].title, '青春コンプレックス');
      expect(queue[1].cueTrackIndex, 2);
      expect(queue[1].startSeconds, closeTo(203.0, 0.05));
      expect(queue[1].endSeconds, closeTo(435.0, 0.05));
      expect(queue[3].isCueTrack, isFalse);
      expect(queue[3].title, 'Bonus');

      final targetIdx = AudioPlaybackQueueBuilder.resolveTargetQueueIndex(
        queue: queue,
        initialVariant: variants[1],
        initialCueTrackIndex: 2,
      );
      expect(targetIdx, 1);

      final rows = AudioPlaybackQueueBuilder.buildDisplayRows(
        queue: queue,
        currentIndex: targetIdx,
      );
      expect(rows.first.kind, AudioQueueDisplayRowKind.cueHeader);
      expect(rows.map((row) => row.displayOrdinal), [1, null, null, null, 2]);
      expect(rows.singleWhere((row) => row.isActive).queueIndex, targetIdx);
      expect(
        rows.where((r) => r.kind == AudioQueueDisplayRowKind.cueTrack).length,
        3,
      );

      // 当前正播第 4 首单曲时，可以安全折叠前 3 条 .cue 分轨并修正 currentIndex。
      final collapsed = AudioPlaybackQueueBuilder.collapseCueTracksInQueue(
        queue: queue,
        currentIndex: 3,
        cueRelativePath: 'CD/album.cue',
      );
      expect(collapsed.queue.length, 2);
      expect(collapsed.newCurrentIndex, 1);
      expect(collapsed.queue[0].isCueTrack, isFalse);
      expect(collapsed.queue[0].cueSheetPath, 'CD/album.cue');
      final collapsedRows = AudioPlaybackQueueBuilder.buildDisplayRows(
        queue: collapsed.queue,
        currentIndex: collapsed.newCurrentIndex,
      );
      expect(collapsedRows.map((row) => row.displayOrdinal), [1, 2]);
    });

    test('随机洗牌播放序始终将当前曲目锁定在首位以防止切歌闪烁', () {
      final order = AudioPlaybackQueueBuilder.buildPlayOrder(
        length: 6,
        currentIndex: 4,
        shuffle: true,
        random: math.Random(42),
      );
      expect(order.length, 6);
      expect(order.first, 4);
      expect(order.toSet().length, 6);
    });

    test('随机起点和余项顺序保持一致，游标过期仍能定位目标', () {
      for (final length in [0, 1, 2, 17, 150]) {
        for (final current in [-1, 0, length ~/ 2, length - 1, length]) {
          final random = math.Random(97);
          final expected = List<int>.generate(length, (i) => i);
          final pinned = expected.remove(current);
          expected.shuffle(random);
          if (pinned) expected.insert(0, current);
          final actual = AudioPlaybackQueueBuilder.buildPlayOrder(
            length: length,
            currentIndex: current,
            shuffle: true,
            random: math.Random(97),
          );
          expect(actual, expected);
          for (final index in [-1, 0, length ~/ 2, length - 1, length]) {
            final pos = expected.indexOf(index);
            for (final hint in [null, -1, pos, pos + 1, length]) {
              expect(
                AudioPlaybackQueueBuilder.playOrderPosition(
                  actual,
                  index,
                  hint: hint,
                ),
                pos,
              );
            }
          }
        }
      }
    });
  });

  group('AudioPlaybackController 队列、CUE 无感切轨与连续坏文件熔断测试', () {
    late KonataDatabaseBundle db;
    late ScopedPrefsStore store;
    late UnifiedPlaybackEngine engine;
    late AudiophileSafetyCoordinator safetyCoordinator;
    late List<FakeLibMpvClient> spawnedClients;

    setUp(() {
      db = KonataDatabaseBundle.openInMemory();
      store = ScopedPrefsStore(db.userState);
      engine = UnifiedPlaybackEngine();
      safetyCoordinator = AudiophileSafetyCoordinator(
        engine: engine,
        isWindowsOverride: true,
      );
      spawnedClients = <FakeLibMpvClient>[];
    });

    tearDown(() async {
      await db.close();
    });

    AudioPlaybackController buildController({
      required Map<String, Uint8List> files,
      bool failLoadFile = false,
      LyricDisplayPort? lyricPort,
      FakeStreamBridge? streamBridge,
      MediaSourceGatewayFactoryPort? gatewayFactory,
      DiagnosticLogPort? logPort,
    }) {
      return AudioPlaybackController(
        preferences: AudioPlaybackPreferences(store: store),
        assets: AudioPlaybackAssets(),
        engine: engine,
        safetyCoordinator: safetyCoordinator,
        gatewayFactory: gatewayFactory ?? FakeGatewayFactory(files),
        logPort: logPort,
        streamBridge: streamBridge ?? FakeStreamBridge(),
        lyricPort: lyricPort,
        playbackRecordDao: db.userState.playbackRecords,
        isWindowsOverride: true,
        mpvClientFactoryOverride: () {
          final client = FakeLibMpvClient(failLoadFile: failLoadFile);
          spawnedClients.add(client);
          return client;
        },
      );
    }

    test('顺序播放到队尾后再次播放会重载文件，普通暂停恢复不重载', () async {
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac')],
        sources: [makeTestSource()],
      );
      controller.setLoopMode(AudioLoopMode.sequence);
      final client = spawnedClients.single;
      final entryId = client.getPropertyInt64('playlist/0/id')!;
      client.emitEvent(MpvStartFileEvent(entryId));
      client.emitEvent(const MpvFileLoadedEvent());
      client.emitDuration(180);
      client.emitTimePos(42);
      await pumpEventQueue();
      await controller.togglePlayPause();
      await controller.togglePlayPause();
      final loads = client.commands.where((cmd) => cmd.first == 'loadfile');
      expect(loads, hasLength(1));
      expect(controller.currentTrackPositionSeconds, 42);
      client.emitEvent(
        MpvEndFileEvent(
          reason: MpvEndFileReason.eof,
          errorCode: 0,
          playlistEntryId: entryId,
        ),
      );
      await pumpEventQueue();
      expect(controller.playingListenable.value, isFalse);
      await controller.togglePlayPause();
      expect(loads, hasLength(2));
      expect(loads.last.last, 'replace');
      expect(client.getPropertyInt64('playlist/0/id'), isNot(entryId));
      expect(controller.currentTrackPositionSeconds, 0);
      expect(controller.playingListenable.value, isTrue);
    });

    test('切曲等待远端地址期间忽略旧曲回报，关闭不覆盖新曲原有断点', () async {
      final bridge = FakeStreamBridge();
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1]),
          'CD/02.flac': Uint8List.fromList([2]),
        },
        streamBridge: bridge,
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
        ],
        sources: [makeTestSource()],
      );
      controller.setLoopMode(AudioLoopMode.loopOne);
      final client = spawnedClients.single;
      await controller.playQueueIndex(1);
      client.emitDuration(300);
      client.emitTimePos(78);
      await pumpEventQueue();
      await controller.setPlaying(false);
      await controller.playQueueIndex(0);
      client.emitEvent(
        MpvStartFileEvent(client.getPropertyInt64('playlist/0/id')!),
      );
      client.emitDuration(180);
      client.emitTimePos(41);
      await pumpEventQueue();
      final hold = Completer<void>();
      bridge.beforeRegistrationCompletes = (path) async {
        if (path == 'CD/02.flac') await hold.future;
      };
      final switching = controller.playQueueIndex(1);
      try {
        await pumpEventQueue();
        expect(controller.snapshot.status, AudioPlaybackStatus.loading);
        client.emitDuration(180);
        client.emitTimePos(42);
        client.emitEvent(const MpvFileLoadedEvent());
        await pumpEventQueue();
        final waiting = (
          controller.currentTrackPositionSeconds,
          controller.currentTrackDurationSeconds,
          controller.snapshot.isBuffering,
          client.getPropertyFlag('pause'),
        );
        await controller.stopAndClose();
        final saved = db.userState.playbackRecords.listRecent().singleWhere(
          (r) => r.variantId.value == 'v2',
        );
        expect(
          (waiting, saved.positionSeconds, saved.durationSeconds),
          ((0.0, 0.0, true, true), 78, 300),
        );
      } finally {
        hold.complete();
        await switching;
      }
      expect(bridge.activeSessionCount, 0);
    });

    test('切曲命令已提交但新文件未开始时，旧曲进度和时长不会进入新曲', () async {
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1]),
          'CD/02.flac': Uint8List.fromList([2]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
        ],
        sources: [makeTestSource()],
      );
      controller.setLoopMode(AudioLoopMode.loopOne);
      final client = spawnedClients.single;
      client.emitEvent(
        MpvStartFileEvent(client.getPropertyInt64('playlist/0/id')!),
      );
      client.emitDuration(180);
      client.emitTimePos(41);
      await pumpEventQueue();
      await controller.playQueueIndex(1);
      client.emitDuration(180);
      client.emitTimePos(42);
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      expect(controller.currentTrackPositionSeconds, 0);
      expect(controller.currentTrackDurationSeconds, 0);
      expect(controller.snapshot.isBuffering, isTrue);
      client.emitEvent(
        MpvStartFileEvent(client.getPropertyInt64('playlist/0/id')!),
      );
      client.emitDuration(240);
      client.emitTimePos(12);
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      expect(controller.currentTrackPositionSeconds, 12);
      expect(controller.currentTrackDurationSeconds, 240);
      expect(controller.snapshot.isBuffering, isFalse);
    });

    test('慢速切曲时收到暂停，待地址就绪也不自动恢复声音', () async {
      final bridge = FakeStreamBridge();
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1]),
          'CD/02.flac': Uint8List.fromList([2]),
        },
        streamBridge: bridge,
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
        ],
        sources: [makeTestSource()],
      );
      final client = spawnedClients.single;
      final hold = Completer<void>();
      bridge.beforeRegistrationCompletes = (path) async {
        if (path == 'CD/02.flac') await hold.future;
      };
      final switching = controller.playQueueIndex(1);
      try {
        await pumpEventQueue();
        expect(controller.snapshot.status, AudioPlaybackStatus.loading);
        await controller.setPlaying(false);
      } finally {
        hold.complete();
        await switching;
      }
      expect(controller.snapshot.status, AudioPlaybackStatus.paused);
      expect(controller.playingListenable.value, isFalse);
      expect(client.getPropertyFlag('pause'), isTrue);
      await controller.togglePlayPause();
      expect(client.getPropertyFlag('pause'), isFalse);
      expect(controller.playingListenable.value, isTrue);
      expect(controller.snapshot.currentIndex, 1);
    });

    test('首曲等待远端地址时忽略空闲回报，切换循环模式不能抢先预取', () async {
      final bridge = FakeStreamBridge();
      final hold = Completer<void>();
      bridge.beforeRegistrationCompletes = (path) async {
        if (path == 'CD/01.flac') await hold.future;
      };
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1]),
          'CD/02.flac': Uint8List.fromList([2]),
        },
        streamBridge: bridge,
      );
      addTearDown(controller.dispose);
      final opening = controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
        ],
        sources: [makeTestSource()],
      );
      await pumpEventQueue();
      final client = spawnedClients.single;
      try {
        expect(controller.snapshot.status, AudioPlaybackStatus.loading);
        expect(controller.snapshot.isBuffering, isTrue);
        for (final idle in [true, false]) {
          client.emitEvent(
            MpvPropertyChangeEvent(
              name: 'core-idle',
              replyUserdata: 1,
              format: MpvFormat.flag,
              boolValue: idle,
            ),
          );
          await pumpEventQueue();
          controller.setLoopMode(AudioLoopMode.loopOne);
          controller.setLoopMode(AudioLoopMode.loopAll);
          await pumpEventQueue();
          expect(client.commands.where((c) => c.first == 'loadfile'), isEmpty);
          expect(controller.snapshot.isBuffering, isTrue);
          expect(engine.prefetchStreamLease, isNull);
        }
      } finally {
        hold.complete();
        await opening;
      }
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      expect(controller.snapshot.isBuffering, isFalse);
      expect(
        client.commands.where((c) => c.first == 'loadfile').map((c) => c[2]),
        ['replace', 'append'],
      );
      expect(engine.prefetchStreamLease, isNotNull);
    });

    test('暂停时清除缓冲，空闲与载入重复回报不再发布快照', () async {
      final controller = buildController(
        files: {
          'CD/one.flac': Uint8List.fromList([1, 2, 3]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [makeTestCdVariant(id: 'v1', relativePath: 'CD/one.flac')],
        sources: [makeTestSource()],
      );
      final client = spawnedClients.single;
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      const idle = MpvPropertyChangeEvent(
        name: 'core-idle',
        replyUserdata: 1,
        format: MpvFormat.flag,
        boolValue: true,
      );
      client.emitEvent(idle);
      await pumpEventQueue();
      expect(controller.snapshot.isBuffering, isTrue);
      await controller.setPlaying(false);
      expect(controller.snapshot.isBuffering, isFalse);
      final paused = controller.snapshot;
      client.emitEvent(idle);
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      expect(controller.snapshot, same(paused));
      await controller.setPlaying(true);
      client.emitEvent(idle);
      await pumpEventQueue();
      expect(controller.snapshot.isBuffering, isTrue);
      safetyCoordinator.handleExternalDeviceRemoved('usb_unplugged');
      await pumpEventQueue();
      expect(controller.snapshot.status, AudioPlaybackStatus.paused);
      expect(controller.snapshot.isBuffering, isFalse);
      expect(client.getPropertyFlag('mute'), isTrue);
      expect(client.getPropertyFlag('pause'), isTrue);
    });

    test('长队列连续跨段补标签，旧快照、未改项、迭代和末尾索引保持一致', () async {
      const positions = [0, 127, 128, 255, 256, 512, 128];
      final variants = List.generate(
        513,
        (i) => makeTestCdVariant(
          id: 'v$i',
          relativePath: 'CD/Track${i.toString().padLeft(4, '0')}.flac',
        ),
      );
      final controller = buildController(
        files: {
          for (final v in variants) v.relativePath: Uint8List.fromList([1]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: variants,
        sources: [makeTestSource()],
      );
      controller.setLoopMode(AudioLoopMode.loopOne);
      await pumpEventQueue();
      final initial = controller.snapshot.queue;
      final versions = <List<AudioQueueItem>>[initial];
      for (final (step, index) in positions.indexed) {
        if (index != controller.snapshot.currentIndex) {
          await controller.playQueueIndex(index, manualSelection: true);
          await pumpEventQueue();
        }
        final client = spawnedClients.last;
        client.properties['metadata/by-key/album'] = '专辑$step';
        client.emitEvent(const MpvFileLoadedEvent());
        await pumpEventQueue();
        final updated = controller.snapshot.queue;
        expect(updated[index].album, '专辑$step');
        expect(updated[index].itemId, initial[index].itemId);
        expect(updated[129], same(initial[129]));
        expect(updated, isNot(same(versions.last)));
        expect(
          AudioPlaybackController.sharesQueueLayout(initial, updated),
          isTrue,
        );
        versions.add(updated);
      }
      final albums = initial.map((item) => item.album).toList();
      for (final (version, queue) in versions.indexed) {
        if (version > 0) albums[positions[version - 1]] = '专辑${version - 1}';
        expect(queue.length, variants.length);
        expect(queue.map((item) => item.album), albums);
        expect(queue.cast<AudioQueueItem>().last.album, albums.last);
        expect(
          queue.sublist(125, 131).map((item) => item.album),
          albums.sublist(125, 131),
        );
        expect(() => queue[0] = initial[0], throwsUnsupportedError);
        expect(() => queue[-1], throwsRangeError);
        expect(() => queue[queue.length], throwsRangeError);
      }
      await controller.stopAndClose();
      expect(versions.last[128].album, '专辑6');
    });

    test('队列发布后只读，同值音量仍执行硬件写入，音频重配按有效值更新', () async {
      final controller = buildController(
        files: {
          'CD/one.flac': Uint8List.fromList([1, 2, 3]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [makeTestCdVariant(id: 'v1', relativePath: 'CD/one.flac')],
        sources: [makeTestSource()],
      );
      final client = spawnedClients.single;
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      final queue = controller.snapshot.queue;
      expect(() => queue[0] = queue[0], throwsUnsupportedError);
      expect(
        () => controller.snapshot.expandedCuePaths.add('test.cue'),
        throwsUnsupportedError,
      );
      await controller.setVolume(35);
      final writes = client.recordedVolumes.length;
      var snapshots = 0;
      var stages = 0;
      var levels = 0;
      var layouts = 0;
      controller.stageListenable.addListener(() => stages++);
      controller.volumeListenable.addListener(() => levels++);
      controller.desktopMiniLayoutListenable.addListener(() => layouts++);
      controller.snapshotListenable.addListener(() => snapshots++);
      await controller.setVolume(35);
      expect(snapshots, 0);
      expect(client.recordedVolumes, hasLength(writes + 1));
      expect(client.recordedVolumes.last, 35);
      await controller.toggleMute();
      expect(controller.snapshot.isMuted, isTrue);
      await controller.setVolume(35);
      expect(controller.snapshot.isMuted, isFalse);
      expect(snapshots, 2);
      expect(levels, 2);
      expect(controller.volumeListenable.value, (volume: 35.0, isMuted: false));
      client.properties['audio-bitrate'] = 726100;
      client.emitEvent(const MpvAudioReconfigEvent());
      await pumpEventQueue();
      expect(controller.snapshot.bitrateKbps, 726);
      expect(snapshots, 3);
      expect(stages, 0);
      client.properties['audio-bitrate'] = 726200;
      client.emitEvent(const MpvAudioReconfigEvent());
      await pumpEventQueue();
      expect(snapshots, 3);
      client.properties['audio-params/samplerate'] = 96000;
      client.emitEvent(const MpvAudioReconfigEvent());
      await pumpEventQueue();
      expect(controller.snapshot.sampleRateHz, 96000);
      expect(snapshots, 4);
      client.properties.remove('audio-params/samplerate');
      client.emitEvent(const MpvAudioReconfigEvent());
      await pumpEventQueue();
      expect(snapshots, 4);
      expect(controller.snapshot.sampleRateHz, 96000);
      expect(controller.snapshot.queue, same(queue));
      expect(stages, 1);
      expect(levels, 2);
      expect(layouts, 0);
      for (final event in const [
        MpvPropertyChangeEvent(
          name: 'core-idle',
          replyUserdata: 12,
          format: MpvFormat.flag,
          boolValue: true,
        ),
        MpvPropertyChangeEvent(
          name: 'audio-params/format',
          replyUserdata: 14,
          format: MpvFormat.string,
          stringValue: 's32',
        ),
        MpvPropertyChangeEvent(
          name: 'audio-params/channel-count',
          replyUserdata: 15,
          format: MpvFormat.int64,
          intValue: 6,
        ),
      ]) {
        client.emitEvent(event);
      }
      await pumpEventQueue();
      expect(controller.snapshot.isBuffering, isTrue);
      expect(controller.snapshot.bitDepth, 32);
      expect(controller.snapshot.channelCount, 6);
      expect(controller.snapshot.formattedAudioSpec, isNot(contains('32-bit')));
      expect(snapshots, 7);
      expect(stages, 1);
      client.properties['audio-params/channel-count'] = 2;
      client.properties['audio-params/format'] = 's16';
      client.emitEvent(const MpvAudioReconfigEvent());
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      expect(controller.snapshot.isBuffering, isFalse);
      expect(controller.snapshot.bitDepth, 16);
      expect(controller.snapshot.channelCount, 2);
      expect(snapshots, 9);
      expect(stages, 1);
      client.properties['audio-codec-name'] = 'flac';
      client.emitEvent(const MpvAudioReconfigEvent());
      await pumpEventQueue();
      expect(controller.snapshot.audioCodecName, 'flac');
      expect(snapshots, 10);
      expect(stages, 2);
      await controller.setPlaying(false);
      expect(controller.playingListenable.value, isFalse);
      expect(controller.snapshot.status, AudioPlaybackStatus.paused);
      expect(snapshots, 11);
      expect(stages, 2);
      await controller.stopAndClose();
      expect(controller.snapshot.queue, isEmpty);
      expect(queue.single.variantId.value, 'v1');
    });

    test('跨来源同名清单独立折叠，保留中间的播放项和另一组分轨', () async {
      const path = 'CD/album.cue';
      final controller = buildController(
        files: {
          path: Uint8List.fromList(utf8.encode(sampleCue)),
          for (final ext in ['flac', 'mp3', 'wav'])
            'CD/album.$ext': Uint8List.fromList([1, 2, 3]),
        },
      );
      addTearDown(controller.dispose);
      final original = makeTestCdVariant(
        id: 'original',
        sourceId: 'c',
        relativePath: 'CD/album.mp3',
      );
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(
            id: 'left',
            sourceId: 'a',
            relativePath: 'CD/album.flac',
          ),
          makeTestCdVariant(id: 'cue1', sourceId: 'a', relativePath: path),
          original,
          makeTestCdVariant(
            id: 'right',
            sourceId: 'b',
            relativePath: 'CD/album.wav',
          ),
          makeTestCdVariant(id: 'cue2', sourceId: 'b', relativePath: path),
        ],
        sources: [
          for (final id in ['a', 'b', 'c']) makeTestSource(id: id),
        ],
        initialVariant: original,
      );
      controller.setLoopMode(AudioLoopMode.loopOne);
      await pumpEventQueue();
      final initial = controller.snapshot.queue;
      expect(initial.map((item) => item.itemId), ['left', 'original', 'right']);
      await controller.playQueueIndex(0, manualSelection: true);
      await controller.playQueueIndex(4, manualSelection: true);
      await controller.playQueueIndex(3, manualSelection: true);
      await pumpEventQueue();
      final expanded = controller.snapshot.queue;
      expect(expanded.length, 7);
      expect(
        AudioPlaybackController.sharesQueueLayout(initial, expanded),
        isFalse,
      );
      final client = spawnedClients.single;
      client.properties['metadata/by-key/album'] = '标签补全';
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      final enriched = controller.snapshot.queue;
      expect(
        AudioPlaybackController.sharesQueueLayout(expanded, enriched),
        isTrue,
      );
      expect(enriched[3].album, '标签补全');
      await controller.toggleCueExpansion(path);
      final result = controller.snapshot;
      expect(result.currentItem!.variantId, original.id);
      expect(result.currentIndex, 1);
      expect(result.currentItem!.album, '标签补全');
      expect(result.queue.map((item) => item.itemId), [
        'left',
        'original',
        'right#cue:1',
        'right#cue:2',
        'right#cue:3',
      ]);
      expect(result.playOrder[result.playOrderPos], 1);
      expect(result.expandedCuePaths, {'cd/album.cue'});
      expect(
        AudioPlaybackController.sharesQueueLayout(enriched, result.queue),
        isFalse,
      );
      expect(expanded[3].album, isNot('标签补全'));
      await controller.toggleCueExpansion(path, queueIndex: 0);
      expect(controller.snapshot.queue.length, 7);
      await controller.playQueueIndex(0, manualSelection: true);
      final both = controller.snapshot.queue;
      await controller.toggleCueExpansion(path, queueIndex: 0);
      expect(controller.snapshot.queue, same(both));
      await controller.toggleCueExpansion(path, queueIndex: 4);
      expect(controller.snapshot.currentItem!.itemId, 'left#cue:1');
      expect(controller.snapshot.queue.map((item) => item.itemId), [
        'left#cue:1',
        'left#cue:2',
        'left#cue:3',
        'original',
        'right',
      ]);
      expect(controller.snapshot.expandedCuePaths, {'cd/album.cue'});
      final adjacent = [...both.take(3), ...both.skip(4)];
      final rows = AudioPlaybackQueueBuilder.buildDisplayRows(
        queue: adjacent,
        currentIndex: 4,
      );
      expect(
        rows
            .where((row) => row.kind == AudioQueueDisplayRowKind.cueHeader)
            .map((row) => row.queueIndex),
        [0, 3],
      );
      expect(
        rows.singleWhere((row) => row.isActive).item.itemId,
        'right#cue:2',
      );
      await controller.playQueueIndex(3, manualSelection: true);
      await controller.toggleCueExpansion(path, queueIndex: 0);
      expect(controller.snapshot.queue.map((item) => item.itemId), [
        'left',
        'original',
        'right',
      ]);
      expect(controller.snapshot.expandedCuePaths, isEmpty);
    });

    group('清单慢加载', () {
      late _HeldCueGate gateway;
      late AudioPlaybackController controller;
      final variants = [
        for (final name in [
          '01.flac',
          '02.flac',
          '02.cue',
          '03.flac',
          '03.cue',
          '04.flac',
        ])
          makeTestCdVariant(id: name, relativePath: 'CD/$name'),
      ];
      setUp(() async {
        gateway = _HeldCueGate({
          for (final variant in variants)
            variant.relativePath: variant.fileName.endsWith('.cue')
                ? Uint8List.fromList(
                    utf8.encode(
                      sampleCue.replaceAll(
                        'album.flac',
                        variant.fileName.replaceAll('.cue', '.flac'),
                      ),
                    ),
                  )
                : Uint8List(1024),
        });
        controller = buildController(files: {}, gatewayFactory: gateway);
        addTearDown(() {
          if (!gateway.release.isCompleted) gateway.release.complete();
          controller.dispose();
        });
        await controller.playCdCollection(
          work: makeTestWork(),
          variants: variants,
          sources: [makeTestSource()],
          initialVariant: variants.first,
        );
        controller.setLoopMode(AudioLoopMode.loopOne);
        await pumpEventQueue();
      });

      test('较早点击的音轨不能抢回后选曲目的播放', () async {
        final pending = controller.playQueueIndex(2);
        await gateway.entered.future;
        await controller.playQueueIndex(3);
        final client = spawnedClients.single;
        final loads = client.commands.where((cmd) => cmd.first == 'loadfile');
        final before = loads.length;
        gateway.release.complete();
        await pending;
        expect(controller.snapshot.currentItem?.itemId, '04.flac');
        expect(loads, hasLength(before));
      });

      test('其他清单先展开导致下标改变，仍然播放选中的分轨', () async {
        final pending = controller.playQueueIndex(2);
        await gateway.entered.future;
        await controller.toggleCueExpansion('CD/02.cue', queueIndex: 1);
        gateway.release.complete();
        await pending;
        expect(controller.snapshot.currentIndex, 4);
        expect(controller.snapshot.currentItem?.itemId, '03.flac#cue:1');
        expect(
          controller.snapshot.playOrder[controller.snapshot.playOrderPos],
          4,
        );
      });

      for (final select in [true, false]) {
        test('切换共享专辑后不把旧作品的分轨插入新队列，点击播放 $select', () async {
          final pending = select
              ? controller.playQueueIndex(2)
              : controller.toggleCueExpansion('CD/03.cue', queueIndex: 2);
          await gateway.entered.future;
          final nextWork = makeTestWork(id: 'next');
          await controller.playCdCollection(
            work: nextWork,
            variants: variants,
            sources: [makeTestSource()],
            initialVariant: variants.last,
          );
          gateway.release.complete();
          await pending;
          expect(controller.snapshot.currentItem?.itemId, '04.flac');
          expect(controller.snapshot.queue, hasLength(4));
          expect(
            controller.snapshot.queue.every(
              (item) => item.workId == nextWork.id,
            ),
            isTrue,
          );
        });
      }

      test('关闭后清单迟到也不再启动原生播放', () async {
        final pending = controller.playQueueIndex(2);
        await gateway.entered.future;
        await controller.stopAndClose();
        gateway.release.complete();
        await pending;
        expect(controller.snapshot.isActive, isFalse);
        expect(controller.snapshot.queue, isEmpty);
        expect(spawnedClients, hasLength(1));
      });
    });

    test('清单长度只取精确同路径的索引文件，恢复第二轨断点', () async {
      final controller = buildController(
        files: {
          'CD/album.cue': Uint8List.fromList(utf8.encode(sampleCue)),
          'CD/Album.cue': Uint8List(5),
          'CD/album.flac': Uint8List(32),
        },
      );
      addTearDown(controller.dispose);
      final selected = makeTestCdVariant(
        id: 'lower',
        relativePath: 'CD/album.flac',
        fileSize: 32,
      );
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          selected,
          makeTestCdVariant(id: 'upper', relativePath: 'CD/Album.flac'),
          makeTestCdVariant(
            id: 'tiny',
            relativePath: 'CD/Album.cue',
            fileSize: 5,
          ),
          makeTestCdVariant(id: 'full', relativePath: 'CD/album.cue'),
        ],
        sources: [makeTestSource()],
        initialVariant: selected,
        initialCueTrackIndex: 2,
        startPositionSeconds: 12,
      );
      expect(controller.snapshot.currentItem!.variantId, selected.id);
      expect(controller.snapshot.currentItem!.cueTrackIndex, 2);
      expect(spawnedClients.single.properties['start'], '+215');
    });

    test('清单长度不能沿用整轨文件大小或读取已删除的变体', () async {
      final controller = buildController(
        files: {
          'CD/album.cue': Uint8List.fromList(utf8.encode(sampleCue)),
          'CD/album.flac': Uint8List(32),
        },
      );
      addTearDown(controller.dispose);
      final selected = makeTestCdVariant(
        id: 'audio',
        relativePath: 'CD/album.flac',
        fileSize: 32,
      );
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          selected,
          makeTestCdVariant(id: 'cue', relativePath: 'CD/album.cue'),
          MediaVariantRecord(
            id: VariantId('removed'),
            workId: selected.workId,
            sourceId: selected.sourceId,
            relativePath: 'CD/removed.wav',
            fileName: 'removed.wav',
            fileSize: 100,
            assetKind: AssetKind.cdAlbum,
            deletedAtMs: 1,
          ),
        ],
        sources: [makeTestSource()],
        initialVariant: selected,
      );
      expect(controller.snapshot.queue.map((e) => e.cueTrackIndex), [1, 2, 3]);
    });

    test('CUE 物理版本历史续播定位第二轨及相对断点', () async {
      final controller = buildController(
        files: {
          'CD/album.cue': Uint8List.fromList(utf8.encode(sampleCue)),
          'CD/album.flac': Uint8List.fromList(List<int>.filled(1024, 1)),
        },
      );
      addTearDown(controller.dispose);
      final vCue = makeTestCdVariant(id: 'v_cue', relativePath: 'CD/album.cue');
      final vAudio = makeTestCdVariant(
        id: 'v_audio',
        relativePath: 'CD/album.flac',
      );
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [vAudio, vCue],
        sources: [makeTestSource()],
        initialVariant: vAudio,
        initialCueTrackIndex: 2,
        startPositionSeconds: 12,
      );
      expect(
        controller.snapshot.currentItem!.cueTrackIndex,
        2,
        reason: '物理文件历史必须先展开CUE并定位目标轨',
      );
      expect(controller.snapshot.currentItem!.variantId, vAudio.id);
      expect(controller.snapshot.currentItem!.startSeconds, 203);
      final client = spawnedClients.single;
      expect(client.properties['start'], '+215');
      client.emitDuration(600);
      client.emitTimePos(215);
      await pumpEventQueue();
      expect(controller.currentTrackPositionSeconds, closeTo(12, 0.01));
      expect(controller.snapshot.currentItem!.cueTrackIndex, 2);
    });
    test('预取归属 自然跨过分轨后立即手动切歌仍保存上一轨相对断点', () async {
      final controller = buildController(
        files: {
          'CD/album.cue': Uint8List.fromList(utf8.encode(sampleCue)),
          'CD/album.flac': Uint8List(500),
        },
      );
      addTearDown(controller.dispose);
      final cue = makeTestCdVariant(id: 'cue', relativePath: 'CD/album.cue');
      final audio = makeTestCdVariant(
        id: 'audio',
        relativePath: 'CD/album.flac',
      );
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [audio, cue],
        sources: [makeTestSource()],
        initialVariant: cue,
      );
      final mpv = spawnedClients.single;
      mpv.emitDuration(600);
      mpv.emitTimePos(203);
      await pumpEventQueue();
      mpv.emitTimePos(222);
      await pumpEventQueue();
      await controller.playQueueIndex(2);
      expect(controller.snapshot.currentItem?.cueTrackIndex, 3);
      expect(
        db.userState.playbackRecords
            .findLatestByEpisode(EpisodeId('cd::audio#cue:2'))
            ?.positionSeconds,
        19,
      );
    });

    group('多文件清单', () {
      const contents = '''
TITLE "Two files"
FILE "Album.flac" WAVE
  TRACK 01 AUDIO
    TITLE "First"
    INDEX 01 00:00:00
FILE "album.flac" WAVE
  TRACK 02 AUDIO
    TITLE "Second"
    INDEX 01 00:30:00
  TRACK 03 AUDIO
    TITLE "Third"
    INDEX 01 01:00:00
''';
      final source = makeTestSource();
      final work = makeTestWork();
      final first = makeTestCdVariant(
        id: 'upper',
        relativePath: 'CD/Album.flac',
      );
      final second = makeTestCdVariant(
        id: 'lower',
        relativePath: 'CD/album.flac',
      );
      final index = makeTestCdVariant(id: 'cue', relativePath: 'CD/Disc.cue');
      final files = {
        index.relativePath: Uint8List.fromList(utf8.encode(contents)),
        first.relativePath: Uint8List(1234),
        second.relativePath: Uint8List(2030),
      };

      test('按 FILE 保留大小写、单独的文件时钟与长度，展开后能折回原清单', () async {
        final controller = buildController(files: files);
        addTearDown(controller.dispose);
        await controller.playCdCollection(
          work: work,
          variants: [index, first, second],
          sources: [source],
          initialVariant: first,
        );
        await controller.toggleCueExpansion(index.relativePath);
        final tracks = controller.snapshot.queue
            .where((e) => e.isCueTrack)
            .toList();
        expect(tracks.map((item) => item.relativePath), [
          first.relativePath,
          second.relativePath,
          second.relativePath,
        ]);
        expect(tracks.map((item) => item.variant.id), [
          first.id,
          second.id,
          second.id,
        ]);
        expect(tracks.map((item) => item.endSeconds), [null, 60, null]);
        expect(tracks.map((item) => item.knownFileSize), [
          first.fileSize,
          second.fileSize,
          second.fileSize,
        ]);
        final groups = AudioPlaybackQueueBuilder.buildDisplayRows(
          queue: controller.snapshot.queue,
          currentIndex: controller.snapshot.currentIndex,
        );
        expect(
          groups.where((row) => row.kind == AudioQueueDisplayRowKind.cueHeader),
          hasLength(1),
        );
        await controller.toggleCueExpansion(index.relativePath);
        final header = controller.snapshot.queue.singleWhere(
          (item) => item.variantId == index.id,
        );
        expect(header.relativePath, index.relativePath);
        expect(header.isUnexpandedCueManifest, isTrue);
      });

      test('从清单直接恢复第二文件的第二轨，历史仍从同一清单进入', () async {
        final bridge = FakeStreamBridge();
        final controller = buildController(files: files, streamBridge: bridge);
        addTearDown(controller.dispose);
        await controller.playCdCollection(
          work: work,
          variants: [index, first, second],
          sources: [source],
          initialVariant: index,
          initialCueTrackIndex: 2,
          startPositionSeconds: 7,
        );
        final item = controller.snapshot.currentItem!;
        expect(item.cueTrackIndex, 2);
        expect(item.relativePath, second.relativePath);
        expect(bridge.registeredTokens.values, contains(second.relativePath));
        final client = spawnedClients.single;
        expect(client.properties['start'], '+37');
        client.emitDuration(180);
        client.emitTimePos(41);
        await pumpEventQueue();
        await controller.stopAndClose();
        final record = db.userState.playbackRecords.listRecent().single;
        expect(record.variantId, index.id);
        expect(record.episodeId, EpisodeId('cd::cue#cue:2'));
        expect(record.positionSeconds, 11);
      });

      test('不同 FILE 明确只差大小写时，未入库的第二个文件不能回落到第一个', () async {
        final controller = buildController(files: files);
        addTearDown(controller.dispose);
        await controller.playCdCollection(
          work: work,
          variants: [index, first],
          sources: [source],
          initialVariant: index,
          initialCueTrackIndex: 2,
        );
        final track = controller.snapshot.currentItem!;
        expect(track.relativePath, second.relativePath);
        expect(track.knownFileSize, isNull);
        expect(track.unindexedCueFile, isTrue);
      });

      test('首文件不能沿用第二文件的 INDEX 作为结束时间', () {
        final cue = makeTestCdVariant(id: 'cue', relativePath: 'CD/Album.cue');
        final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
          work: work,
          variants: [first, second, cue],
          sourceById: {source.id.value: source},
          initialVariant: cue,
          initialCueSheet: CueParser.parseText(contents),
        );
        final tracks = queue.where((entry) => entry.isCueTrack);
        expect(tracks.first.endSeconds, isNull);
        expect(tracks.map((e) => e.relativePath), [
          first.relativePath,
          second.relativePath,
          second.relativePath,
        ]);
      });

      test('孤立清单保留子目录相对路径，不借用清单的字节数作为音频大小', () async {
        final text = contents
            .replaceAll('Album.flac', 'Disc1/File.flac')
            .replaceAll('album.flac', 'Disc2/File.flac');
        final controller = buildController(
          files: {index.relativePath: Uint8List.fromList(utf8.encode(text))},
        );
        addTearDown(controller.dispose);
        await controller.playCdCollection(
          work: work,
          variants: [index],
          sources: [source],
          initialVariant: index,
        );
        final tracks = controller.snapshot.queue;
        expect(tracks.map((item) => item.relativePath), [
          'CD/Disc1/File.flac',
          'CD/Disc2/File.flac',
          'CD/Disc2/File.flac',
        ]);
        expect(tracks.every((item) => item.knownFileSize == null), isTrue);
      });

      test('打开清单后物理文件切换必须重新装载并按本文件偏移起播', () async {
        final controller = buildController(files: files);
        addTearDown(controller.dispose);
        await controller.playCdCollection(
          work: work,
          variants: [index, first, second],
          sources: [source],
          initialVariant: index,
        );
        final client = spawnedClients.single;
        final queue = controller.snapshot.queue;
        expect(controller.snapshot.currentItem?.cueTrackIndex, 1);
        await controller.playQueueIndex(
          queue.indexWhere((item) => item.cueTrackIndex == 2),
        );
        expect(
          client.commands.where(
            (cmd) => cmd.first == 'loadfile' && cmd.last == 'replace',
          ),
          hasLength(2),
        );
        expect(client.properties['start'], '+30');
      });
    });

    test('同物理流 .cue 自然跨轨前进不重新调用 loadfile 且实时更新曲目索引与时长', () async {
      final files = <String, Uint8List>{
        'CD/album.cue': Uint8List.fromList(utf8.encode(sampleCue)),
        'CD/album.flac': Uint8List.fromList(List<int>.filled(1024, 1)),
      };
      final controller = buildController(files: files);
      addTearDown(controller.dispose);

      final work = makeTestWork();
      final source = makeTestSource();
      final vCue = makeTestCdVariant(id: 'v_cue', relativePath: 'CD/album.cue');
      final vAudio = makeTestCdVariant(
        id: 'v_audio',
        relativePath: 'CD/album.flac',
      );

      await controller.playCdCollection(
        work: work,
        variants: [vAudio, vCue],
        sources: [source],
        initialVariant: vCue,
      );

      expect(controller.snapshot.queue.length, 3);
      expect(controller.snapshot.currentIndex, 0);
      expect(controller.snapshot.currentItem!.title, '青春コンプレックス');
      expect(spawnedClients.length, 1);

      final mpv = spawnedClients.single;
      final loadCommandsBefore = mpv.commands
          .where((c) => c.first == 'loadfile')
          .length;
      expect(loadCommandsBefore, 1);

      // 模拟跨过第一轨结束边界（203.0 秒），应自动无缝推进至第 2 轨而不再发起 loadfile。
      mpv.emitDuration(600.0);
      mpv.emitTimePos(203.0);
      await pumpEventQueue();

      expect(controller.snapshot.currentIndex, 1);
      expect(controller.snapshot.currentItem!.title, 'ひとりぼっち東京');
      expect(
        mpv.commands.where((c) => c.first == 'loadfile').length,
        loadCommandsBefore,
      );
      expect(controller.durationListenable.value.inSeconds, closeTo(232, 1));
    });

    test('支持循环模式切换、随机播放及超过 3 秒按上一曲优先归零重听', () async {
      final files = <String, Uint8List>{
        'CD/01. One.flac': Uint8List.fromList([1, 2, 3]),
        'CD/02. Two.flac': Uint8List.fromList([4, 5, 6]),
      };
      final controller = buildController(files: files);
      addTearDown(controller.dispose);

      final work = makeTestWork();
      final source = makeTestSource();
      await controller.playCdCollection(
        work: work,
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01. One.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Two.flac'),
        ],
        sources: [source],
      );

      expect(controller.snapshot.loopMode, AudioLoopMode.loopAll);
      controller.cycleLoopMode();
      expect(controller.snapshot.loopMode, AudioLoopMode.loopOne);
      controller.cycleLoopMode();
      expect(controller.snapshot.loopMode, AudioLoopMode.shuffle);
      controller.cycleLoopMode();
      expect(controller.snapshot.loopMode, AudioLoopMode.sequence);

      final mpv = spawnedClients.single;
      mpv.emitDuration(180.0);
      mpv.emitTimePos(12.0);
      await pumpEventQueue();
      expect(controller.currentTrackPositionSeconds, closeTo(12.0, 0.01));

      await controller.previous();
      expect(controller.currentTrackPositionSeconds, closeTo(0.0, 0.01));
      expect(controller.snapshot.currentIndex, 0);

      controller.setLoopMode(AudioLoopMode.shuffle);
      expect(controller.snapshot.loopMode, AudioLoopMode.shuffle);
    });

    test('音频连接及网关释放同时失败时保留原始异常与堆栈', () async {
      final primary = StateError('连接失败');
      final cleanup = StateError('释放失败');
      final primaryStack = StackTrace.fromString('连接原始堆栈');
      final factory = _FailingGatewayFactory(primary, primaryStack, cleanup);
      final log = _GatewayFailureLog();
      final bridge = FakeStreamBridge();
      final controller = buildController(
        files: {},
        gatewayFactory: factory,
        logPort: log,
        streamBridge: bridge,
      );
      addTearDown(controller.dispose);
      controller.setLoopMode(AudioLoopMode.loopOne);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac')],
        sources: [makeTestSource()],
      );
      expect(controller.snapshot.status, AudioPlaybackStatus.error);
      expect(bridge.activeSessionCount, 0);
      final failure = log.errors.singleWhere(
        (e) => e.code == 'AUDIO_PLAYBACK_FAILURE',
      );
      expect(failure.error, same(primary));
      expect(failure.stack.toString(), primaryStack.toString());
      final release = log.errors.singleWhere(
        (e) => e.code == 'AUDIO_GATEWAY_RELEASE_FAILURE',
      );
      expect(release.error, same(cleanup));
      final attempted = factory.gateways.where((g) => g.warmupCalled).toList();
      expect(attempted, hasLength(1));
      expect(attempted.single.closeCalls, 1);
    });

    test('慢速旧预取与主流注册不能覆盖快速切换后的租约', () async {
      final bridge = FakeStreamBridge();
      final controller = buildController(
        files: {
          for (var i = 1; i <= 4; i++) 'CD/0$i.flac': Uint8List.fromList([i]),
        },
        streamBridge: bridge,
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          for (var i = 1; i <= 4; i++)
            makeTestCdVariant(id: 'v$i', relativePath: 'CD/0$i.flac'),
        ],
        sources: [makeTestSource()],
      );
      final client = spawnedClients.single;
      final slow = Completer<void>();
      var calls = 0;
      bridge.beforeRegistrationCompletes = (path) async {
        if (path == 'CD/02.flac' && calls++ == 0) await slow.future;
      };
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      expect(calls, 1);
      controller.setLoopMode(AudioLoopMode.loopOne);
      controller.setLoopMode(AudioLoopMode.loopAll);
      await pumpEventQueue();
      final currentPrefetch = engine.prefetchStreamLease!.leaseToken;
      expect(bridge.registeredTokens[currentPrefetch], 'CD/02.flac');
      slow.complete();
      await pumpEventQueue();
      expect(engine.prefetchStreamLease!.leaseToken, currentPrefetch);
      expect(
        bridge.registeredTokens.values.where((p) => p == 'CD/02.flac'),
        hasLength(1),
      );
      final delayedMain = Completer<void>();
      controller.setLoopMode(AudioLoopMode.loopOne);
      bridge.beforeRegistrationCompletes = (path) async {
        if (path == 'CD/02.flac') await delayedMain.future;
      };
      final old = controller.playQueueIndex(1);
      await pumpEventQueue();
      await controller.playQueueIndex(2);
      final currentMain = engine.mainStreamLease!.leaseToken;
      expect(bridge.registeredTokens[currentMain], 'CD/03.flac');
      delayedMain.complete();
      await old;
      await pumpEventQueue();
      expect(controller.snapshot.currentIndex, 2);
      expect(engine.mainStreamLease!.leaseToken, currentMain);
      expect(bridge.registeredTokens.values, ['CD/03.flac']);
      await controller.stopAndClose();
      expect(bridge.activeSessionCount, 0);
      expect(engine.mainStreamLease, isNull);
      expect(engine.prefetchStreamLease, isNull);
    });

    test('视频驱逐音频时不重入原生释放队列且回收音频网桥', () async {
      final bridge = FakeStreamBridge();
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1]),
          'CD/02.flac': Uint8List.fromList([2]),
        },
        streamBridge: bridge,
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
        ],
        sources: [makeTestSource()],
      );
      final oldClient = spawnedClients.single;
      oldClient.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      expect(bridge.activeSessionCount, 2);
      final videoClient = FakeLibMpvClient();
      final next = await engine
          .acquireExclusiveNativeClient(
            stage: PlaybackStageKind.video,
            factoryOverride: () => videoClient,
          )
          .timeout(const Duration(seconds: 3));
      expect(next.client, same(videoClient));
      expect(oldClient.isDisposed, isTrue);
      expect(engine.liveNativeClientCount, 1);
      expect(controller.playingListenable.value, isFalse);
      expect(bridge.activeSessionCount, 0);
      await engine.releaseNativeClient(videoClient);
    });
    test('原生预取项 ID 不连续时仅晋升一次，不重复装载下一曲', () async {
      final bridge = FakeStreamBridge();
      final controller = buildController(
        files: {
          for (var i = 1; i <= 3; i++) 'CD/0$i.flac': Uint8List.fromList([i]),
        },
        streamBridge: bridge,
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          for (var i = 1; i <= 3; i++)
            makeTestCdVariant(id: 'v$i', relativePath: 'CD/0$i.flac'),
        ],
        sources: [makeTestSource()],
      );
      final client = spawnedClients.single;
      final initial = client.getPropertyInt64('playlist/0/id')!;
      client.emitEvent(MpvStartFileEvent(initial));
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();
      final appended = client.getPropertyInt64('playlist/1/id')!;
      expect(appended, isNot(initial + 1));
      final token = engine.prefetchStreamLease!.leaseToken;
      client.emitEvent(
        MpvEndFileEvent(
          reason: MpvEndFileReason.eof,
          errorCode: 0,
          playlistEntryId: initial,
        ),
      );
      await pumpEventQueue();
      expect(controller.snapshot.currentIndex, 0);
      client.emitEvent(MpvStartFileEvent(appended));
      await pumpEventQueue();
      expect(controller.snapshot.currentIndex, 1);
      expect(controller.snapshot.audioTrackEndActionPending, isFalse);
      expect(engine.mainStreamLease!.leaseToken, token);
      expect(
        client.commands.where(
          (cmd) => cmd.first == 'loadfile' && cmd.last == 'replace',
        ),
        hasLength(1),
      );
      expect(bridge.activeSessionCount, 1);
    });
    test('四首随机队列遍历不重复，回环后按同一顺序推进', () async {
      final controller = buildController(
        files: {
          for (var i = 1; i <= 4; i++) 'CD/0$i.flac': Uint8List.fromList([i]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          for (var i = 1; i <= 4; i++)
            makeTestCdVariant(id: 'v$i', relativePath: 'CD/0$i.flac'),
        ],
        sources: [makeTestSource()],
      );
      controller.setLoopMode(AudioLoopMode.shuffle);
      final order = controller.snapshot.playOrder;
      expect(order.toSet(), {0, 1, 2, 3});
      expect(order.first, controller.snapshot.currentIndex);
      for (final index in [...order.skip(1), order.first]) {
        await controller.next(manual: false);
        expect(controller.snapshot.currentIndex, index);
        expect(controller.snapshot.playOrder, order);
      }
    });
    test('真实物理结束事件触发单曲重载，不把仅更新进度视为循环成功', () async {
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1, 2, 3]),
          'CD/02.flac': Uint8List.fromList([4, 5, 6]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
        ],
        sources: [makeTestSource()],
      );
      controller.setLoopMode(AudioLoopMode.loopOne);
      final client = spawnedClients.single;
      final before = client.commands
          .where((cmd) => cmd.first == 'loadfile' && cmd.last == 'replace')
          .length;
      final entryId = client.getPropertyInt64('playlist/0/id')!;
      client.emitEvent(MpvStartFileEvent(entryId));
      client.emitDuration(180);
      client.emitTimePos(179.9);
      await pumpEventQueue();
      client.emitEvent(
        MpvEndFileEvent(
          reason: MpvEndFileReason.eof,
          errorCode: 0,
          playlistEntryId: entryId,
        ),
      );
      await pumpEventQueue();
      expect(controller.snapshot.currentIndex, 0);
      expect(spawnedClients.single, same(client));
      expect(
        client.commands
            .where((cmd) => cmd.first == 'loadfile' && cmd.last == 'replace')
            .length,
        before + 1,
      );
      expect(controller.playingListenable.value, isTrue);
      client.emitTimePos(1);
      await pumpEventQueue();
      expect(controller.currentTrackPositionSeconds, closeTo(1, 0.01));
    });
    test('连续 3 首读取失败触发断路熔断保护并进入明确错误态', () async {
      final files = <String, Uint8List>{
        'CD/01.flac': Uint8List.fromList([1]),
        'CD/02.flac': Uint8List.fromList([2]),
        'CD/03.flac': Uint8List.fromList([3]),
        'CD/04.flac': Uint8List.fromList([4]),
      };
      final controller = buildController(files: files, failLoadFile: true);
      addTearDown(controller.dispose);

      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
          makeTestCdVariant(id: 'v3', relativePath: 'CD/03.flac'),
          makeTestCdVariant(id: 'v4', relativePath: 'CD/04.flac'),
        ],
        sources: [makeTestSource()],
      );

      expect(controller.snapshot.status, AudioPlaybackStatus.error);
      expect(engine.isCircuitBreakerTripped, isTrue);
      expect(controller.snapshot.errorMessage, contains('熔断'));
    });

    test('切到其他 CUE 整轨时装载新文件，迟到的旧停止事件不影响同文件分轨跳转', () async {
      final files = <String, Uint8List>{
        'CD1/01.flac': Uint8List.fromList(List<int>.filled(512, 1)),
        'CD2/album.cue': Uint8List.fromList(utf8.encode(sampleCue)),
        'CD2/album.flac': Uint8List.fromList(List<int>.filled(1024, 2)),
      };
      final controller = buildController(files: files);
      addTearDown(controller.dispose);

      final work = makeTestWork();
      final source = makeTestSource();
      final vCd1 = makeTestCdVariant(id: 'v_cd1', relativePath: 'CD1/01.flac');
      final vCue = makeTestCdVariant(
        id: 'v_cd2_cue',
        relativePath: 'CD2/album.cue',
      );
      final vCd2 = makeTestCdVariant(
        id: 'v_cd2_audio',
        relativePath: 'CD2/album.flac',
      );

      // 先播放 CD1 的整轨单曲。
      await controller.playCdCollection(
        work: work,
        variants: [vCd1, vCue, vCd2],
        sources: [source],
        initialVariant: vCd1,
      );
      final client = spawnedClients.single;
      final loadsAfterCd1 = client.commands
          .where((cmd) => cmd.first == 'loadfile' && cmd.last == 'replace')
          .length;
      final seeksAfterCd1 = client.commands
          .where((cmd) => cmd.first == 'seek')
          .length;
      expect(loadsAfterCd1, 1);
      expect(controller.snapshot.currentItem!.relativePath, 'CD1/01.flac');
      final oldEntryId = client.getPropertyInt64('playlist/0/id')!;
      client.emitEvent(MpvStartFileEvent(oldEntryId));
      await pumpEventQueue();

      // 直接从详情页点击播放伴随 .cue 的 CD2：必须清理旧列表并重新 loadfile 装载 CD2。
      await controller.playCdCollection(
        work: work,
        variants: [vCd1, vCue, vCd2],
        sources: [source],
        initialVariant: vCd2,
        initialCueTrackIndex: 1,
      );
      final loadsAfterCd2 = client.commands
          .where((cmd) => cmd.first == 'loadfile' && cmd.last == 'replace')
          .length;
      final seeksAfterCd2 = client.commands
          .where((cmd) => cmd.first == 'seek')
          .length;
      expect(loadsAfterCd2, loadsAfterCd1 + 1);
      expect(seeksAfterCd2, seeksAfterCd1);
      expect(
        client.commands.where((cmd) => cmd.first == 'playlist-clear').length,
        greaterThanOrEqualTo(2),
      );
      expect(controller.snapshot.currentItem!.isCueTrack, isTrue);
      expect(
        AudioPlaybackQueueBuilder.resolvePhysicalMediaPath(
          controller.snapshot.currentItem!,
        ),
        'CD2/album.flac',
      );

      final newEntryId = client.getPropertyInt64('playlist/0/id')!;
      expect(newEntryId, isNot(oldEntryId));
      // 替换命令返回后，旧文件的停止事件先于新文件的开始事件到达。
      client.emitEvent(
        MpvEndFileEvent(
          reason: MpvEndFileReason.stop,
          errorCode: 0,
          playlistEntryId: oldEntryId,
        ),
      );
      client.emitEvent(MpvStartFileEvent(newEntryId));
      client.emitEvent(const MpvFileLoadedEvent());
      await pumpEventQueue();

      // 同一物理 CUE 整轨内部切换只定位分轨，不重新装载文件。
      final cueTrack2Idx = controller.snapshot.queue.indexWhere(
        (q) => q.cueTrackIndex == 2,
      );
      expect(cueTrack2Idx, greaterThan(0));
      await controller.playQueueIndex(cueTrack2Idx);
      expect(
        client.commands
            .where((cmd) => cmd.first == 'loadfile' && cmd.last == 'replace')
            .length,
        loadsAfterCd2,
      );
      expect(
        client.commands.where((cmd) => cmd.first == 'seek').length,
        seeksAfterCd2 + 1,
      );
    });

    test('快速切歌后忽略尚在事件队列中的旧开始和停止事件', () async {
      final controller = buildController(
        files: {
          'CD/01.flac': Uint8List.fromList([1]),
          'CD/02.flac': Uint8List.fromList([2]),
        },
      );
      addTearDown(controller.dispose);
      await controller.playCdCollection(
        work: makeTestWork(),
        variants: [
          makeTestCdVariant(id: 'v1', relativePath: 'CD/01.flac'),
          makeTestCdVariant(id: 'v2', relativePath: 'CD/02.flac'),
        ],
        sources: [makeTestSource()],
      );
      final client = spawnedClients.single;
      final oldEntryId = client.getPropertyInt64('playlist/0/id')!;
      await controller.playQueueIndex(1);
      final newEntryId = client.getPropertyInt64('playlist/0/id')!;

      client.emitEvent(MpvStartFileEvent(oldEntryId));
      client.emitEvent(
        MpvEndFileEvent(
          reason: MpvEndFileReason.stop,
          errorCode: 0,
          playlistEntryId: oldEntryId,
        ),
      );
      await pumpEventQueue();
      expect(engine.currentPlaylistEntryId, isNull);

      client.emitEvent(MpvStartFileEvent(newEntryId));
      await pumpEventQueue();
      expect(engine.currentPlaylistEntryId, newEntryId);
      expect(controller.snapshot.currentIndex, 1);
    });

    test('clusterAuroraPaletteArgb 提取四象限高饱和低明度丝绒流光色点', () {
      const width = 4;
      const height = 4;
      final bytes = Uint8List(width * height * 4);
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          final offset = (y * width + x) * 4;
          if (y < 2 && x < 2) {
            // 左上：鲜红。
            bytes[offset] = 240;
            bytes[offset + 1] = 40;
            bytes[offset + 2] = 45;
          } else if (y < 2 && x >= 2) {
            // 右上：宝蓝。
            bytes[offset] = 45;
            bytes[offset + 1] = 110;
            bytes[offset + 2] = 245;
          } else if (y >= 2 && x < 2) {
            // 左下：翡翠绿。
            bytes[offset] = 40;
            bytes[offset + 1] = 215;
            bytes[offset + 2] = 110;
          } else {
            // 右下：紫罗兰。
            bytes[offset] = 195;
            bytes[offset + 1] = 55;
            bytes[offset + 2] = 225;
          }
          bytes[offset + 3] = 255;
        }
      }

      final palette = clusterAuroraPaletteArgb(bytes, width, height);
      final qSet = <int>{
        palette.quadrantTopLeftArgb,
        palette.quadrantTopRightArgb,
        palette.quadrantBottomLeftArgb,
        palette.quadrantBottomRightArgb,
      };
      expect(qSet.length, 4);
      // 基底微染色维持低明度电影感暗光域。
      final tintR = (palette.surfaceTintArgb >> 16) & 0xFF;
      final tintG = (palette.surfaceTintArgb >> 8) & 0xFF;
      final tintB = palette.surfaceTintArgb & 0xFF;
      final tintLuma = (0.299 * tintR + 0.587 * tintG + 0.114 * tintB) / 255.0;
      expect(tintLuma, lessThan(0.22));
    });
  });
}

// 暂停单份 CUE 读取，其他曲目照常返回，模拟 WebDAV 请求乱序完成。
final class _HeldCueGate extends FakeGatewayFactory {
  _HeldCueGate(super.files);
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async => _HeldCueGateway(this);
}

final class _HeldCueGateway extends FakeByteRangeGateway {
  _HeldCueGateway(this.gate) : super(gate.files);
  final _HeldCueGate gate;

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async {
    if (relativePath == 'CD/03.cue') {
      if (!gate.entered.isCompleted) gate.entered.complete();
      await gate.release.future;
    }
    return super.openByteRange(
      relativePath,
      start: start,
      endInclusive: endInclusive,
    );
  }
}

final class _FailingGatewayFactory implements MediaSourceGatewayFactoryPort {
  _FailingGatewayFactory(this.primary, this.stack, this.cleanup);
  final Object primary;
  final StackTrace stack;
  final Object cleanup;
  final gateways = <_FailingGateway>[];

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    final gateway = _FailingGateway(primary, stack, cleanup);
    gateways.add(gateway);
    return gateway;
  }
}

final class _FailingGateway extends FakeByteRangeGateway
    implements PlaybackConnectionWarmupGateway {
  _FailingGateway(this.primary, this.stack, this.cleanup) : super({});
  final Object primary;
  final StackTrace stack;
  final Object cleanup;
  bool warmupCalled = false;
  int closeCalls = 0;

  @override
  Future<void> warmupPlayback(String relativePath) async {
    warmupCalled = true;
    Error.throwWithStackTrace(primary, stack);
  }

  @override
  Future<void> close() async {
    closeCalls++;
    await super.close();
    if (warmupCalled) throw cleanup;
  }
}

final class _GatewayFailureLog implements DiagnosticLogPort {
  final errors = <({String code, Object error, StackTrace? stack})>[];

  @override
  void logError({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    required Object error,
    StackTrace? stackTrace,
    DiagnosticSeverity severity = DiagnosticSeverity.error,
    String? source,
    Map<String, Object?> context = const {},
  }) {
    errors.add((code: code, error: error, stack: stackTrace));
  }

  @override
  void logEvent({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    DiagnosticSeverity severity = DiagnosticSeverity.info,
    String? source,
    Map<String, Object?> context = const {},
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
