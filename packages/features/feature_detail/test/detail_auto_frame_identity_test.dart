import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'support/detail_test_fixtures.dart';

const _work = Work(
  id: 'item',
  title: '正片',
  posterPath: '/poster.jpg',
  tmdbId: 42,
  tmdbMediaType: TmdbMediaType.tv,
  matchedSeason: 1,
);
const _episode = Episode(
  id: 'ep',
  workId: 'item',
  title: '第 1 集',
  category: EpisodeCategory.main,
  seasonNumber: 1,
  episodeNumber: 1,
);
const _variant = MediaVariant(
  id: 'v1',
  workId: 'item',
  episodeId: 'ep',
  sourceId: 'media',
  relativePath: '1.mkv',
  fileName: '1.mkv',
  fileSize: 256,
);

void main() {
  late DetailTestHarness h;
  late MediaSource src;
  late MediaSource other;
  late int extracts;
  late List<String> events;
  setUp(() async {
    h = await DetailTestHarness.create();
    MediaSource source(String name) {
      final dir = Directory(p.join(h.tempRoot.path, name))
        ..createSync(recursive: true);
      for (final file in ['1.mkv', '2.mkv']) {
        File(p.join(dir.path, file)).writeAsBytesSync(Uint8List(256));
      }
      return MediaSource(
        id: 'media',
        kind: MediaSourceKind.local,
        label: '本地',
        location: dir.path,
      );
    }

    src = source('one');
    other = source('other');
    extracts = 0;
    events = [];
    await h.repository.upsertMediaSource(src);
    await h.repository.upsertWork(_work);
    await h.repository.upsertEpisode(_episode);
    await h.repository.upsertMediaVariant(_variant);
  });

  Future<bool> fill({
    Work work = _work,
    Episode episode = _episode,
    MediaVariant variant = _variant,
    MediaSource? source,
    Future<void> Function(File)? afterFile,
    Future<void> Function()? onEncode,
    bool Function()? cancelled,
  }) {
    final service = MainEpisodeFrameBackfillService(
      repository: h.repository,
      photosStorage: PhotosStorage(
        storageRoot: h.storageRoot,
        onEvictImageFile: afterFile,
      ),
      extractor: MainEpisodeFrameExtractor(
        streamBridge: h.streamBridge,
        gatewayFactory: h.gatewayFactory,
        logStore: h.diagnosticLog,
        pngEncoder: (_) async {
          if (onEncode != null) await onEncode();
          return kMinimalValidPngBytes;
        },
        clientFactory: () {
          extracts++;
          return FakeSoftwareFrameMpvClient(
            seekDelay: const Duration(milliseconds: 1),
            onEnterSession: () {},
            onExitSession: () {},
          );
        },
      ),
      onWorkUpdated: events.add,
    );
    return service.backfillMissingMainVisuals(
      work: work,
      episodes: [episode],
      variants: [variant],
      sourcesById: {'media': source ?? src},
      isCancelled: cancelled,
    );
  }

  Future<Episode> current() async =>
      (await h.repository.getEpisodesByWork('item')).single;
  for (final change in [
    '源根目录',
    '路径',
    '云盘编号',
    '文件大小',
    '分集区间',
    '作品换绑',
    '只改标题',
    '未变更',
  ]) {
    test('同一分集恢复空剧照缓存时核对$change', () async {
      expect(await fill(), isTrue);
      final original = (await current()).stillPath;
      expect(original, isNotNull);
      final secondWork = change == '作品换绑' ? _work.copyWith(tmdbId: 43) : _work;
      final second = switch (change) {
        '分集区间' => _episode.copyWith(episodeNumberEnd: 3),
        '只改标题' => _episode.copyWith(title: '刚修改的标题'),
        _ => _episode,
      };
      final nextSource = change == '源根目录' ? other : src;
      final nextFile = switch (change) {
        '路径' => _variant.copyWith(relativePath: '2.mkv', fileName: '2.mkv'),
        '云盘编号' => _variant.copyWith(remoteFileId: 'next'),
        '文件大小' => _variant.copyWith(fileSize: 257),
        _ => _variant,
      };
      await h.repository.upsertMediaSource(nextSource);
      await h.repository.upsertWork(secondWork);
      await h.repository.upsertEpisode(second);
      await h.repository.upsertMediaVariant(nextFile);
      expect(
        await fill(
          work: secondWork,
          episode: second,
          source: nextSource,
          variant: nextFile,
        ),
        isTrue,
      );
      final same = change == '未变更' || change == '只改标题';
      expect(extracts, same ? 1 : 2);
      expect(
        (await current()).stillPath,
        same ? equals(original) : isNot(original),
      );
      expect((await current()).title, second.title);
    });
  }
  for (final change in [
    '官方剧照',
    '解除映射',
    '调整分集区间',
    '重绑作品',
    '更换来源',
    '补齐标题',
    '取消',
    '清空作品',
  ]) {
    test('剧照写完到提交前$change，不能把旧快照写回', () async {
      var triggered = false;
      final updated = await fill(
        cancelled: () => triggered && change == '取消',
        afterFile: (file) async {
          if (triggered) return;
          triggered = true;
          switch (change) {
            case '官方剧照':
              await h.repository.upsertEpisode(
                _episode.copyWith(stillPath: '/official.png'),
              );
            case '解除映射':
              await h.repository.upsertMediaVariant(
                _variant.copyWith(clearEpisodeId: true),
              );
            case '调整分集区间':
              await h.repository.upsertEpisode(
                _episode.copyWith(episodeNumberEnd: 4),
              );
            case '重绑作品':
              await h.repository.upsertWork(_work.copyWith(tmdbId: 200));
            case '更换来源':
              await h.repository.upsertMediaSource(other);
            case '补齐标题':
              await h.repository.upsertEpisode(_episode.copyWith(title: '新标题'));
            case '清空作品':
              await h.repository.deleteWork(_work.id);
          }
        },
      );
      expect(triggered, isTrue);
      if (change == '清空作品') {
        expect(await h.repository.getEpisodesByWork(_work.id), isEmpty);
        expect(updated, isFalse);
        return;
      }
      final now = await current();
      if (change == '补齐标题') {
        expect(now.title, '新标题');
        expect(now.stillPath, isNotNull);
        expect(updated, isTrue);
        expect(events, ['item']);
      } else {
        expect(now.stillPath, change == '官方剧照' ? '/official.png' : null);
        if (change == '调整分集区间') expect(now.episodeNumberEnd, 4);
        expect(updated, isFalse);
        expect(events, isEmpty);
      }
    });
  }

  for (final scenario in [
    '正常缓存',
    '更换文件',
    '清理剧照',
    '清理背景',
    '缓存损坏',
    '官方图替换',
    '源目录变化',
  ]) {
    test('重新进入详情页时使用库中仍保存的图片路径 $scenario', () async {
      const movie = Work(id: 'item', title: '影片', tmdbId: 120);
      await h.repository.upsertWork(movie);
      expect(await fill(work: movie), isTrue);
      var currentWork = (await h.repository.findWorkById('item'))!;
      var currentEpisode = await current();
      final oldBg = currentWork.backdropPath!;
      final oldStill = currentEpisode.stillPath!;
      expect(File(oldBg).existsSync(), isTrue);
      expect(File(oldStill).existsSync(), isTrue);
      var variant = _variant;
      var source = src;
      switch (scenario) {
        case '源目录变化':
          source = other;
          await h.repository.upsertMediaSource(other);
        case '更换文件':
          variant = _variant.copyWith(relativePath: '2.mkv', fileName: '2.mkv');
          await h.repository.upsertMediaVariant(variant);
        case '清理剧照':
          expect(
            await h.photosStorage.clearCategories({
              PhotoStorageCategory.thumbnails,
            }, workId: 'item'),
            1,
          );
        case '清理背景':
          expect(
            await h.photosStorage.clearCategories({
              PhotoStorageCategory.backdrops,
            }, workId: 'item'),
            1,
          );
        case '缓存损坏':
          File(oldStill).writeAsBytesSync([2, 3]);
        case '官方图替换':
          currentEpisode = currentEpisode.copyWith(stillPath: '/official.png');
          await h.repository.upsertEpisode(currentEpisode);
      }
      events.clear();
      final check =
          MainEpisodeFrameBackfillService.shouldBackfillMainEpisodeFrames(
            work: currentWork,
            episodes: [currentEpisode],
            variants: [variant],
            sourcesById: {source.id: source},
          );
      final didUpdate =
          check &&
          await fill(
            work: currentWork,
            episode: currentEpisode,
            variant: variant,
            source: source,
          );
      final changed = scenario != '正常缓存' && scenario != '官方图替换';
      expect(didUpdate, changed);
      expect(extracts, changed ? 2 : 1);
      expect(events, changed ? ['item'] : isEmpty);
      currentWork = (await h.repository.findWorkById('item'))!;
      currentEpisode = await current();
      if (scenario == '官方图替换') {
        expect(currentEpisode.stillPath, '/official.png');
        return;
      }
      final newSource = scenario == '更换文件' || scenario == '源目录变化';
      expect(currentWork.backdropPath, newSource ? isNot(oldBg) : oldBg);
      expect(currentEpisode.stillPath, newSource ? isNot(oldStill) : oldStill);
      expect(
        File(currentWork.backdropPath!).readAsBytesSync(),
        kMinimalValidPngBytes,
      );
      expect(
        File(currentEpisode.stillPath!).readAsBytesSync(),
        kMinimalValidPngBytes,
      );
      expect(
        await fill(
          work: currentWork,
          episode: currentEpisode,
          variant: variant,
          source: source,
        ),
        isFalse,
      );
      expect(extracts, changed ? 2 : 1);
    });
  }

  test('命中本地缓存也不能覆盖刚下载的官方剧照', () async {
    expect(await fill(), isTrue);
    final before = extracts;
    await h.repository.upsertEpisode(
      _episode.copyWith(title: '官方', stillPath: '/now.png'),
    );
    events.clear();
    expect(await fill(), isFalse);
    expect((await current()).stillPath, '/now.png');
    expect((await current()).title, '官方');
    expect(extracts, before);
    expect(events, isEmpty);
  });

  test('缺海报时，抽帧中换绑作品不能让旧视频成为新背景', () async {
    const movie = Work(id: 'item', title: '影片', tmdbId: 120);
    await h.repository.upsertWork(movie);
    final updated = await fill(
      work: movie,
      onEncode: () async {
        await h.repository.upsertWork(movie.copyWith(tmdbId: 480));
      },
    );
    final now = await h.repository.findWorkById('item');
    expect(now!.tmdbId, 480);
    expect(now.backdropPath, isNull);
    expect((await current()).stillPath, isNull);
    expect(updated, isFalse);
    expect(events, isEmpty);
  });
}
