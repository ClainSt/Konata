import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/src/data/detail_external_video.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/detail_test_fixtures.dart';
import 'support/fake_video_relay.dart';

const _work = WorkId.trusted('current');
const _ep = EpisodeId.trusted('ep');
const _video = VariantId.trusted('video');

void main() {
  late DetailTestHarness h;
  late FakeVideoRelay relay;
  late PlaybackRecordDao records;
  const work = Work(id: 'current', title: '原作品', bangumiId: 73);
  const episode = Episode(
    id: 'ep',
    workId: 'current',
    seasonNumber: 1,
    episodeNumber: 1,
  );
  const video = MediaVariant(
    id: 'video',
    workId: 'current',
    sourceId: 'src',
    episodeId: 'ep',
    relativePath: '电影/01.mkv',
    fileName: '01.mkv',
    fileSize: 1024,
  );

  setUp(() async {
    h = await DetailTestHarness.create();
    records = h.databases.userState.playbackRecords;
    relay = FakeVideoRelay()..configured = true;
    final repo = h.repository;
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src',
        kind: MediaSourceKind.local,
        label: '隔离源',
        location: 'D:/fixture',
      ),
    );
    await repo.upsertWork(work);
    await repo.upsertEpisode(episode);
    await repo.upsertMediaVariant(video);
  });

  Future<void> change(String mode) async {
    final repo = h.repository;
    switch (mode) {
      case '删除作品':
        await repo.deleteWork('current');
      case '调整映射':
        await repo.upsertEpisode(episode.copyWith(episodeNumber: 6));
      case '换视频':
        await repo.upsertMediaVariant(
          video.copyWith(relativePath: '另一部/01.mkv'),
        );
      case '切换源':
        await repo.upsertMediaSource(
          const MediaSource(
            id: 'src',
            kind: MediaSourceKind.local,
            label: '测试',
            location: 'D:/new',
          ),
        );
      case '转移归属':
        await repo.upsertWork(const Work(id: 'other', title: '另一部'));
        await repo.upsertMediaVariant(
          video.copyWith(workId: 'other', clearEpisodeId: true),
        );
      case '改名':
        await repo.upsertWork(work.copyWith(title: '新名称'));
    }
  }

  DetailExternalVideoService service({Future<void> Function()? prepare}) =>
      DetailExternalVideoService(
        databases: h.databases,
        gateway: relay,
        events: h.domainEventBus,
        prepare: prepare,
      );
  for (final mode in ['删除作品', '调整映射', '换视频', '切换源', '转移归属', '改名']) {
    test('外部接力准备期间$mode', () async {
      final result = await service(
        prepare: () => change(mode),
      ).launch(workId: _work, episodeId: _ep, variantId: _video);
      expect(result.launched, mode == '改名');
      expect(relay.calls, mode == '改名' ? 1 : 0);
    });
    test('外部接力播放期间$mode', () async {
      final result = await service().launch(
        workId: _work,
        episodeId: _ep,
        variantId: _video,
      );
      expect(result.launched, isTrue);
      await relay.progress!(42, 500, isFinal: false);
      expect(
        records.findLatestByEpisode(_ep, workId: _work)?.positionSeconds,
        42,
      );
      await change(mode);
      await relay.progress!(498, 500, isFinal: true);
      final latest = records.findLatestByEpisode(_ep, workId: _work);
      if (mode == '删除作品') {
        expect(latest, isNull);
        return;
      }
      expect(latest?.positionSeconds, mode == '改名' ? 498 : 42);
      expect(latest?.isCompleted, mode == '改名');
    });
  }
  for (final sameEpisode in [true, false]) {
    test('外部接力不能续播或覆盖别的作品已有断点 · $sameEpisode', () async {
      const owner = WorkId.trusted('other');
      const old = EpisodeId.trusted('foreign');
      records.upsert(
        PlaybackRecordEntity(
          id: 'current::ep',
          workId: owner,
          episodeId: sameEpisode ? _ep : old,
          variantId: const VariantId.trusted('other-file'),
          playedAtMs: 5,
          positionSeconds: 123,
          durationSeconds: 300,
        ),
      );
      await service().launch(workId: _work, episodeId: _ep, variantId: _video);
      expect(relay.start, 0);
      await relay.progress!(44, 500, isFinal: true);
      expect(
        records.findLatestByEpisode(_ep, workId: _work)?.positionSeconds,
        44,
      );
      expect(
        records
            .findLatestByEpisode(sameEpisode ? _ep : old, workId: owner)
            ?.positionSeconds,
        123,
      );
    });
  }

  for (final success in [true, false]) {
    test('播放器先回报进度再确认启动 · $success', () async {
      relay.succeeds = success;
      relay.beforeResult = () async {
        await relay.progress!(31, 500, isFinal: false);
        await relay.progress!(81, 500, isFinal: true);
        await relay.progress!(11, 500, isFinal: false);
        expect(records.findLatestByEpisode(_ep), isNull);
      };
      await service().launch(workId: _work, episodeId: _ep, variantId: _video);
      expect(
        records.findLatestByEpisode(_ep)?.positionSeconds,
        success ? 81 : null,
      );
    });
  }
  test('第二次启动失败不打断原播放器的回报，后续启动成功后才忽略旧进度', () async {
    final target = service();
    await target.launch(workId: _work, episodeId: _ep, variantId: _video);
    final initial = relay.progress!;
    relay.succeeds = false;
    await target.launch(workId: _work, episodeId: _ep, variantId: _video);
    await initial(251, 500, isFinal: false);
    expect(records.findLatestByEpisode(_ep)?.positionSeconds, 251);
    relay.succeeds = true;
    await target.launch(workId: _work, episodeId: _ep, variantId: _video);
    await initial(30, 500, isFinal: true);
    expect(records.findLatestByEpisode(_ep)?.positionSeconds, 251);
  });
  test('外部接力失败后的迟到回调无效', () async {
    relay.succeeds = false;
    final result = await service().launch(
      workId: _work,
      episodeId: _ep,
      variantId: _video,
    );
    expect(result.launched, isFalse);
    await relay.progress!(498, 500, isFinal: true);
    expect(records.findLatestByEpisode(_ep), isNull);
  });
  test('外部接力最终断点不被后续迟到回调冲掉', () async {
    await service().launch(workId: _work, episodeId: _ep, variantId: _video);
    await relay.progress!(300, 500, isFinal: true);
    await relay.progress!(31, 500, isFinal: false);
    expect(records.findLatestByEpisode(_ep)?.positionSeconds, 300);
  });
}
