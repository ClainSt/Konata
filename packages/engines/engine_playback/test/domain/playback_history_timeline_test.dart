import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

PlaybackRecordEntity _record(
  String id,
  DateTime at,
  int? number, {
  String work = 'one',
}) => PlaybackRecordEntity(
  id: id,
  workId: WorkId(work),
  episodeId: EpisodeId('ep-$id'),
  variantId: VariantId('v-$id'),
  playedAtMs: at.millisecondsSinceEpoch,
  episodeNumber: number,
  episodeTitle: '第 $number 集',
  positionSeconds: 300,
  durationSeconds: 1440,
);

void main() {
  test('乱序时间轴按本地自然日分组，并列记录按集号和主键倒序', () {
    final midnight = DateTime(2026, 1, 1);
    final input = [
      _record('a', midnight, 1),
      _record(
        'yesterday',
        midnight.subtract(const Duration(milliseconds: 1)),
        2,
      ),
      _record('b', midnight, 1),
      _record('c', midnight, null),
      _record('d', midnight, 2, work: 'two'),
      _record('e', midnight, 3),
    ];
    final days = PlaybackHistoryTimelineBuilder.build(input);
    expect(input.first.id, 'a');
    expect(days.map((day) => day.dateKey), ['2026-01-01', '2025-12-31']);
    expect(days.first.dayDate, midnight);
    expect(days.first.works.map((w) => w.groupKey), [
      '2026-01-01::one',
      '2026-01-01::two',
    ]);
    expect(days.first.works.first.entries.map((e) => e.record.id), [
      'e',
      'b',
      'a',
      'c',
    ]);
    expect(days.last.works.single.latestRecord.id, 'yesterday');
    expect(days.first.works.clear, throwsUnsupportedError);
    expect(days.first.works.first.entries.clear, throwsUnsupportedError);
    expect(
      days.last.works.single.entries.single.localTime,
      midnight.subtract(const Duration(milliseconds: 1)),
    );
  });

  test('已按时间排序的五百条播放记录保留逐日、逐作品的顺序', () {
    final input = [
      for (var i = 0; i < 500; i++)
        _record(
          'item-$i',
          DateTime(2026, 7, 10 - i ~/ 100, 12, 0, 100 - i % 100),
          i,
          work: 'w-${i % 4}',
        ),
    ];
    final samples = <int>[];
    for (var round = 0; round <= 5; round++) {
      final timer = Stopwatch()..start();
      final days = PlaybackHistoryTimelineBuilder.build(input);
      if (round > 0) samples.add(timer.elapsedMicroseconds);
      expect(days, hasLength(5));
      for (var i = 0; i < 5; i++) {
        expect(days[i].dayDate, DateTime(2026, 7, 10 - i));
        expect(days[i].works, hasLength(4));
        for (final work in days[i].works) {
          expect(
            work.entries.map((e) => e.record),
            input.skip(i * 100).take(100).where((r) => r.workId == work.workId),
          );
        }
      }
    }
    stdout.writeln('时间轴 500 条分组耗时（微秒）$samples');
  });
}
