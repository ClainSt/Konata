import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

const _slice = PlaybackHistorySyncSlice.unbound();

Map<String, Object?> _row(
  String id,
  String primary, {
  List<String> aliases = const [],
  int episode = 1,
  int time = 100,
  int position = 10,
  bool completed = false,
  bool audio = false,
  int? deleted,
}) => {
  'id': id,
  'workId': 'work-$id',
  'episodeId': 'episode-$id',
  'variantId': 'file-$id',
  'playbackKey': '旧端播放键',
  'canonicalWorkKey': primary,
  'secondaryWorkKeys': aliases,
  'seasonNumber': 1,
  'episodeNumber': episode,
  'episodeTitle': '正片',
  'isAudio': audio,
  'sourceKind': 'local',
  'playedAtMs': time,
  'updatedAtMs': time,
  'positionSeconds': position,
  'isCompleted': completed,
  'deletedAtMs': deleted,
};

SyncSlicePayload _snapshot(List<Map<String, Object?>> records) =>
    SyncSlicePayload(
      sliceId: _slice.sliceId,
      schemaVersion: _slice.schemaVersion,
      exportedAtMs: 500,
      sourceDeviceId: 'fixture',
      data: {'records': records},
    );

void main() {
  test('两端强标识传递合并，标题别名不串联不同作品，保留本机身份', () {
    final plan = _slice.planMerge(
      local: _snapshot([
        _row('local', 'bgm:1', aliases: ['title:同名', 'bgm:2'], position: 80),
      ]),
      remote: _snapshot([
        _row(
          'remote',
          'title:别名',
          aliases: ['title:同名', 'tmdb:5', 'tmdb:5'],
          time: 200,
          completed: true,
        ),
        _row('bridge', 'bgm:2', aliases: ['tmdb:5'], episode: 2),
        _row('other', 'tmdb:6', aliases: ['title:同名']),
        _row('weak', 'title:同名'),
      ]),
    );
    final rows = plan.planData.recordsToUpsert;
    expect(plan.updateCount, 1);
    expect(plan.insertCount, 3);
    expect(rows.map((row) => row.playbackKey), [
      'playback::tmdb:5::s1::e1',
      'playback::tmdb:5::s1::e2',
      'playback::tmdb:6::s1::e1',
      'playback::title:同名::s1::e1',
    ]);
    expect(rows.first.id, 'local');
    expect(rows.first.workId, 'work-local');
    expect(rows.first.episodeId, 'episode-local');
    expect(rows.first.variantId, 'file-local');
    expect(rows.first.isCompleted, isTrue);
    expect(rows.first.positionSeconds, 80);
    expect(rows.first.canonicalWorkKey, 'tmdb:5');
  });

  test('同端重复记录先合并时间和标识，再裁决另一端的墓碑，音频分轨互不覆盖', () {
    final plan = _slice.planMerge(
      local: _snapshot([
        _row('a', 'tmdb:1', audio: true),
        {..._row('a2', 'tmdb:1', audio: true), 'updatedAtMs': 300},
        _row('b', 'tmdb:1', audio: true, episode: 2),
      ]),
      remote: _snapshot([
        _row('old', 'tmdb:1', audio: true, deleted: 200),
        _row('new', 'tmdb:1', audio: true, episode: 2, deleted: 100),
        _row('video', 'tmdb:1', position: 55),
      ]),
    );
    expect(plan.skippedCount, 1);
    expect(plan.deleteCount, 1);
    expect(plan.insertCount, 1);
    final rows = plan.planData.recordsToUpsert;
    expect(rows.map((r) => r.id), ['b', 'video']);
    expect(rows.first.deletedAtMs, 100);
    expect(rows.last.positionSeconds, 55);
  });

  test('相同进度不重复写入，重新播放可复活旧墓碑，未知来源仍须拒绝', () {
    final local = _snapshot([
      _row('same', 'tmdb:1'),
      _row('replay', 'tmdb:2', deleted: 200),
    ]);
    final remote = _snapshot([
      {
        ..._row('other', 'tmdb:1'),
        'updatedAtMs': 900,
        'sourceDeviceId': 'other',
      },
      _row('again', 'tmdb:2', time: 300, position: 15),
    ]);
    final plan = _slice.planMerge(local: local, remote: remote);
    expect(plan.skippedCount, 1);
    expect(plan.insertCount, 1);
    final item = plan.planData.recordsToUpsert.single;
    expect(item.id, 'replay');
    expect(item.isDeleted, isFalse);
    expect(item.positionSeconds, 15);
    expect(
      () => _slice.planMerge(
        local: local,
        remote: _snapshot([
          {..._row('same', 'tmdb:1'), 'sourceKind': 'unknown'},
        ]),
      ),
      throwsFormatException,
    );
  });

  test('长链等价作品统一指向最终代表并保留各自分集', () {
    const depth = 30000;
    final plan = _slice.planMerge(
      local: _snapshot([]),
      remote: _snapshot([
        for (var i = 0; i <= depth; i++)
          _row(
            'r$i',
            'tmdb:$i',
            aliases: i == 0 ? const [] : ['tmdb:${i - 1}'],
            episode: i + 1,
          ),
      ]),
    );
    final rows = plan.planData.recordsToUpsert;
    expect(rows, hasLength(depth + 1));
    expect(plan.insertCount, depth + 1);
    for (var i = 0; i <= depth; i++) {
      if (rows[i].playbackKey != 'playback::tmdb:$depth::s1::e${i + 1}') {
        fail('第 $i 项归组或分集不正确');
      }
    }
  });
}
