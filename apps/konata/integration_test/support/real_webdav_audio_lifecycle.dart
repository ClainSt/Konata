import 'dart:convert';

import 'package:engine_sources/engine_sources.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

/// 对真实远程独立音轨与 CUE 整轨执行切曲和原生时钟验收，不写入媒体源。
Future<Map<String, Object>> verifyRealWebdavAudioLifecycle({
  required WidgetTester tester,
  required KonataBootstrapContext bootstrap,
  required MediaSourceRecord source,
  required List<ScannedFileEntry> files,
  required Widget hostApp,
  required KonataPlatform platform,
}) async {
  final audioFiles =
      files
          .where(
            (file) => file.assetKind == AssetKind.cdAlbum && file.fileSize > 0,
          )
          .toList()
        ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
  String parentOf(String path) => path.substring(0, path.lastIndexOf('/'));
  final flacs = audioFiles
      .where((file) => file.fileName.toLowerCase().endsWith('.flac'))
      .toList();
  final cues = audioFiles
      .where((file) => file.fileName.toLowerCase().endsWith('.cue'))
      .toList();
  final cueStems = cues
      .map(
        (file) =>
            file.relativePath.toLowerCase().replaceFirst(RegExp(r'\.cue$'), ''),
      )
      .toSet();
  final splitGroups = <String, List<ScannedFileEntry>>{};
  for (final file in flacs) {
    final stem = file.relativePath.toLowerCase().replaceFirst(
      RegExp(r'\.flac$'),
      '',
    );
    if (!cueStems.contains(stem)) {
      splitGroups.putIfAbsent(parentOf(file.relativePath), () => []).add(file);
    }
  }
  final splitAlbums = splitGroups.values
      .where((group) => group.length >= 2)
      .toList();
  expect(splitAlbums, isNotEmpty, reason: '真实 CD 目录缺少独立音轨专辑');
  final hiRes = splitAlbums.where(
    (group) => parentOf(group.first.relativePath).contains('24bit_96kHz'),
  );
  final split = (hiRes.isNotEmpty ? hiRes.first : splitAlbums.first)
      .take(2)
      .toList();
  final pairs = <(ScannedFileEntry, ScannedFileEntry)>[];
  for (final cue in cues) {
    final stem = cue.relativePath.toLowerCase().replaceFirst(
      RegExp(r'\.cue$'),
      '',
    );
    final matches = flacs.where(
      (file) => file.relativePath.toLowerCase() == '$stem.flac',
    );
    if (matches.length == 1) pairs.add((matches.single, cue));
  }
  expect(pairs, isNotEmpty, reason: '真实 CD 目录缺少配对 FLAC/CUE');
  final pair = pairs.first;
  final cases = <String, List<ScannedFileEntry>>{
    'split': split,
    'cue': [pair.$1, pair.$2],
  };
  final selected = cases.values.expand((group) => group).toList();
  Future<Map<String, (int, DateTime?, String?)>> sourceMetadata() async {
    final gateway = await bootstrap.gatewayFactory.create(source.toReadView());
    try {
      final paths = selected.map((file) => file.relativePath).toSet();
      final result = <String, (int, DateTime?, String?)>{};
      for (final parent in paths.map(parentOf).toSet()) {
        for (final entry in await gateway.listDirectory(parent)) {
          if (!entry.isDirectory && paths.contains(entry.relativePath)) {
            result[entry.relativePath] = (
              entry.size,
              entry.modifiedAt,
              entry.etag,
            );
          }
        }
      }
      expect(result.length, paths.length);
      return result;
    } finally {
      await gateway.close();
    }
  }

  final before = await sourceMetadata();
  final db = bootstrap.databases.library;
  WorkId workId(String name) => WorkId.trusted('real-cd-$name');
  VariantId variantId(String name, int index) =>
      VariantId.trusted('real-cd-$name-$index');
  for (final entry in cases.entries) {
    final name = entry.key;
    db.works.upsert(
      WorkRecord(
        id: workId(name),
        title: '真实只读 CD $name',
        tmdbMediaType: TmdbMediaType.tv,
        scrapeStatus: ScrapeStatus.matched,
        updatedAtMs: 1,
      ),
    );
    for (var i = 0; i < entry.value.length; i++) {
      final file = entry.value[i];
      db.mediaVariants.upsert(
        MediaVariantRecord(
          id: variantId(name, i),
          workId: workId(name),
          sourceId: source.id,
          relativePath: file.relativePath,
          fileName: file.fileName,
          fileSize: file.fileSize,
          assetKind: AssetKind.cdAlbum,
          updatedAtMs: 1,
        ),
      );
    }
  }

  Future<void> until(
    bool Function() condition,
    String reason, {
    int seconds = 45,
  }) async {
    final watch = Stopwatch()..start();
    while (!condition() && watch.elapsed < Duration(seconds: seconds)) {
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(condition(), isTrue, reason: reason);
  }

  await tester.pumpWidget(hostApp);
  await until(
    () => find.byType(KonataAdaptiveShell).evaluate().isNotEmpty,
    '音频宿主未就绪',
  );
  final container = ProviderScope.containerOf(
    tester.element(find.byType(KonataAdaptiveShell)),
  );
  final navigator = container.read(appNavigatorProvider);
  final audio = container.read(audioPlaybackControllerProvider);
  await audio.setVolume(5);
  final records = bootstrap.databases.userState.playbackRecords;
  final evidence = <Map<String, Object>>[];
  double nativePosition() =>
      bootstrap.playbackEngine.activeNativeClient?.getPropertyDouble(
        'time-pos',
      ) ??
      -1;
  bool nativePlayingAt(
    AudioQueueItem item, {
    double min = .1,
    double max = 15,
  }) {
    final relative = nativePosition() - item.startSeconds;
    return audio.snapshot.currentItem?.itemId == item.itemId &&
        audio.playingListenable.value &&
        audio.currentTrackPositionSeconds > min &&
        relative > min &&
        relative < max &&
        bootstrap.playbackEngine.activeNativeClient?.getPropertyFlag('pause') ==
            false;
  }

  for (final name in cases.keys) {
    final cue = name == 'cue';
    final route = navigator.openAudioPlayer(
      workId: workId(name),
      variantId: variantId(name, 0),
      initialPositionSeconds: 0,
    );
    try {
      await until(() {
        final item = audio.snapshot.currentItem;
        return item != null &&
            item.variantId == variantId(name, 0) &&
            item.isCueTrack == cue &&
            nativePlayingAt(item) &&
            audio.currentTrackDurationSeconds > 20 &&
            audio.snapshot.sampleRateHz > 0;
      }, '真实 CD 首轨解码或 CUE 分轨未确认');
      final first = audio.snapshot.currentItem!;
      expect(first.variant.relativePath.toLowerCase(), endsWith('.flac'));
      expect(
        audio.snapshot.queue.where((item) => item.isCueTrack == cue).length,
        greaterThanOrEqualTo(2),
      );
      expect(bootstrap.streamBridge.activeSessionCount, greaterThan(0));
      final firstClient = bootstrap.playbackEngine.activeNativeClient!;
      final inputRate = audio.snapshot.sampleRateHz;
      audio.setLoopMode(AudioLoopMode.loopAll);
      await audio.seekRelativeTrackSeconds(8);
      await until(() => nativePlayingAt(first, min: 8, max: 15), '首轨原生跳转未确认');
      await audio.setPlaying(false);
      await until(
        () => firstClient.getPropertyFlag('pause') == true,
        '首轨原生暂停未确认',
      );
      final firstPosition = nativePosition() - first.startSeconds;
      final firstHistory = records.findLatestByEpisode(
        EpisodeId.trusted('cd::${first.itemId}'),
      );
      expect(firstHistory, isNotNull);
      expect(firstHistory!.positionSeconds, closeTo(firstPosition, 2));
      await audio.setPlaying(true);
      await audio.next();
      await until(() {
        final item = audio.snapshot.currentItem;
        return item != null &&
            item.itemId != first.itemId &&
            item.isCueTrack == cue &&
            nativePlayingAt(item) &&
            audio.currentTrackDurationSeconds > 20;
      }, '下一首实际解码时钟未确认');
      final second = audio.snapshot.currentItem!;
      final secondClient = bootstrap.playbackEngine.activeNativeClient!;
      expect(second.variant.relativePath.toLowerCase(), endsWith('.flac'));
      if (cue) {
        expect(second.cueTrackIndex, isNot(first.cueTrackIndex));
        expect(second.startSeconds, greaterThan(first.startSeconds));
        expect(
          AudioPlaybackQueueBuilder.isSamePhysicalStream(first, second),
          isTrue,
        );
        expect(secondClient, same(firstClient));
      } else {
        expect(second.variantId, variantId(name, 1));
        expect(
          AudioPlaybackQueueBuilder.isSamePhysicalStream(first, second),
          isFalse,
        );
      }
      await audio.setPlaying(false);
      await until(
        () => secondClient.getPropertyFlag('pause') == true,
        '次轨原生暂停未确认',
      );
      final pausedAt = nativePosition();
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(nativePosition(), closeTo(pausedAt, .25));
      await audio.seekRelativeTrackSeconds(8);
      await until(
        () => (nativePosition() - second.startSeconds - 8).abs() < 1,
        '次轨相对坐标跳转未确认',
      );
      await audio.setPlaying(true);
      await until(() => nativePlayingAt(second, min: 10, max: 20), '次轨真实恢复未推进');
      await audio.setPlaying(false);
      await until(
        () => secondClient.getPropertyFlag('pause') == true,
        '关闭前原生暂停未确认',
      );
      final secondPosition = nativePosition() - second.startSeconds;
      expect(audio.snapshot.errorMessage, isNull);
      await audio.stopAndClose();
      expect(await navigator.pop(), isTrue);
      await route;
      await until(
        () =>
            !audio.activeListenable.value &&
            bootstrap.playbackEngine.liveNativeClientCount == 0 &&
            bootstrap.streamBridge.activeSessionCount == 0 &&
            find.byType(ImmersiveAudioPage).evaluate().isEmpty,
        '音频关闭后原生或远程流会话未释放',
      );
      final secondHistory = records.findLatestByEpisode(
        EpisodeId.trusted('cd::${second.itemId}'),
      );
      expect(secondHistory, isNotNull);
      expect(secondHistory!.positionSeconds, closeTo(secondPosition, 2));
      expect(secondHistory.episodeId, isNot(firstHistory.episodeId));
      expect(records.findLatestByEpisode(firstHistory.episodeId), isNotNull);
      expect(secondHistory.sourceKind, MediaSourceKind.webdav);
      evidence.add({
        'kind': name,
        'first_input_hz': inputRate,
        'first_saved_seconds': firstHistory.positionSeconds,
        'second_saved_seconds': secondHistory.positionSeconds,
        'same_physical_stream': cue,
        'independent_history': true,
        'native_clients_after_close': 0,
        'stream_sessions_after_close': 0,
      });
      debugPrint('REAL_WEBDAV_AUDIO_STEP=${jsonEncode(evidence.last)}');
    } finally {
      if (audio.activeListenable.value) {
        await audio.stopAndClose();
        await navigator.pop();
        await route;
      }
    }
  }
  expect(evidence.length, 2);
  expect(await sourceMetadata(), before);
  expect(tester.takeException(), isNull);
  final result = <String, Object>{
    'platform': platform.name,
    'source_metadata_unchanged': true,
    'cases': evidence,
  };
  debugPrint('REAL_WEBDAV_AUDIO_LIFECYCLE_EVIDENCE=${jsonEncode(result)}');
  return result;
}
