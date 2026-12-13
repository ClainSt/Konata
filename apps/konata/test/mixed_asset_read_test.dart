import 'dart:io';

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  test('混合媒体库中扫图标签、默认视频版本、历史续播与整轨清单互不干扰', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final library = db.library;
    const source = MediaSourceRecord(
      id: SourceId.trusted('local'),
      kind: MediaSourceKind.local,
      label: '本地源',
      location: 'D:/测试',
    );
    const series = SeriesGroupId.trusted('series');
    const id = WorkId.trusted('s1');
    library.mediaSources.upsert(source);
    library.seriesGroups.upsert(
      const SeriesGroupRecord(id: series, title: '系列'),
    );
    library.engine.runTransaction((tx) {
      for (var i = 1; i <= 10; i++) {
        final owner = WorkId('s$i');
        library.works.upsertInTx(
          tx,
          WorkRecord(
            id: owner,
            title: '第$i季',
            seriesId: series,
            seriesOrder: i,
            tmdbId: 51,
            tmdbMediaType: TmdbMediaType.tv,
            matchedSeason: i,
          ),
        );
        for (var j = 1; j <= 120; j++) {
          final episode = EpisodeId('s$i-e$j');
          library.episodes.upsertInTx(
            tx,
            EpisodeRecord(
              id: episode,
              workId: owner,
              seasonNumber: i,
              episodeNumber: j,
            ),
          );
          for (final version in ['b', 'a']) {
            final name = 's$i-e$j-$version';
            library.mediaVariants.upsertInTx(
              tx,
              MediaVariantRecord(
                id: VariantId(name),
                sourceId: source.id,
                workId: owner,
                episodeId: episode,
                relativePath: '$name.mkv',
                fileName: '$name.mkv',
                fileSize: 1024,
                externalSubtitles: ['$name.ass', '$name.srt'],
              ),
            );
          }
        }
      }
    });
    final tab = createFeatureScanViewerManifest(
      databases: db,
    ).detailTabs.single;
    Future<void> checkTab(String label, bool visible) async {
      final samples = <int>[];
      for (var r = 0; r <= 5; r++) {
        final watch = Stopwatch()..start();
        final actual = await tab.isVisibleForWork!(id);
        if (r > 0) samples.add(watch.elapsedMicroseconds);
        expect(actual, visible);
      }
      stdout.writeln('$label 扫图标签耗时（微秒）$samples');
    }

    Future<void> checkVideo(String label, String target) async {
      final samples = <int>[];
      for (var r = 0; r <= 5; r++) {
        final watch = Stopwatch()..start();
        final bundle = (await VideoBundleLoader.load(
          databases: db,
          workId: id,
        ))!;
        final selected = VideoSeriesHelper.resolveInitialTarget(
          bundle,
          const VideoLaunchRequest(workId: id),
        );
        if (r > 0) samples.add(watch.elapsedMicroseconds);
        expect(bundle.episodes, hasLength(120));
        expect(bundle.variants, hasLength(240));
        expect(bundle.variants.clear, throwsUnsupportedError);
        expect(selected.variant.id.value, target);
        expect(selected.variant.externalSubtitles, [
          '$target.ass',
          '$target.srt',
        ]);
        expect(bundle.seriesMembers, hasLength(10));
      }
      stdout.writeln('$label 视频数据加载与选片耗时（微秒）$samples');
    }

    await checkVideo('纯视频', 's1-e1-a');
    await checkTab('没有扫图', false);
    const shared = SupplementaryAssetScope.seriesShared;
    const own = SupplementaryAssetScope.workExclusive;
    MediaVariantRecord scan(int season, int n, SupplementaryAssetScope scope) =>
        MediaVariantRecord(
          id: VariantId('p-$season-$n'),
          workId: WorkId('s$season'),
          sourceId: source.id,
          relativePath: '第$season季/Scans/$n.jpg',
          fileName: '$n.jpg',
          fileSize: 50,
          assetKind: AssetKind.scanGallery,
          assetScope: scope,
        );
    library.mediaVariants.upsert(scan(10, 0, own));
    await checkTab('其他季独享', false);
    library.mediaVariants.upsert(scan(10, 0, shared));
    await checkTab('其他季共享', true);

    void checkGallery(String label, int expected) {
      final counts = <int>[], galleries = <int>[];
      for (var r = 0; r <= 5; r++) {
        final watch = Stopwatch()..start();
        final count = ScanViewerAvailability.countScansForWork(db, id);
        if (r > 0) counts.add(watch.elapsedMicroseconds);
        watch.reset();
        final data = ScanGalleryRepository.loadWorkDataset(db, id);
        if (r > 0) galleries.add(watch.elapsedMicroseconds);
        expect(count, expected);
        expect(data.scanVariants, hasLength(expected));
        expect(data.scanVariants.last.id, 'p-10-0');
        expect(data.showSeriesSharedBadge, isTrue);
      }
      stdout.writeln('$label 扫图计数耗时（微秒）$counts');
      stdout.writeln('$label 画廊数据与分卷耗时（微秒）$galleries');
    }

    checkGallery('单张共享', 1);
    library.engine.runTransaction((tx) {
      for (var i = 0; i < 1200; i++) {
        library.mediaVariants.upsertInTx(tx, scan(1, i, own));
      }
      for (final name in ['album.flac', 'album.cue', 'other.wav']) {
        library.mediaVariants.upsertInTx(
          tx,
          MediaVariantRecord(
            id: VariantId(name),
            workId: id,
            sourceId: source.id,
            relativePath: 'CD/$name',
            fileName: name,
            fileSize: 8192,
            assetKind: AssetKind.cdAlbum,
          ),
        );
      }
    });
    await checkTab('当季可用', true);
    checkGallery('千张混合', 1201);
    db.userState.playbackRecords.upsert(
      const PlaybackRecordEntity(
        id: 'resume',
        workId: id,
        episodeId: EpisodeId.trusted('s1-e2'),
        variantId: VariantId.trusted('s1-e2-b'),
        playedAtMs: 12,
        positionSeconds: 77,
      ),
    );
    await checkVideo('千张混合', 's1-e2-b');

    final samples = <int>[];
    for (var r = 0; r <= 5; r++) {
      final watch = Stopwatch()..start();
      final work = library.works.findById(id)!;
      final variants = library.mediaVariants.listByWork(
        id,
        assetKind: AssetKind.cdAlbum,
      );
      final sources = await library.createReadPort().listMediaSources();
      final initial = variants.firstWhere(
        (v) => v.assetKind == AssetKind.cdAlbum,
      );
      final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
        work: work,
        variants: variants,
        sourceById: {for (final s in sources) s.id.value: s},
        initialVariant: initial,
      );
      if (r > 0) samples.add(watch.elapsedMicroseconds);
      expect(initial.fileName, 'album.cue');
      expect(queue.map((e) => e.variantId.value), ['album.flac', 'other.wav']);
      expect(queue.first.cueSheetPath, 'CD/album.cue');
    }
    stdout.writeln('千张混合 CD 读取与建队耗时（微秒）$samples');
  });
}
