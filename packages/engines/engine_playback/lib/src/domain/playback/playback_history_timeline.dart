import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../models/playback_record_helpers.dart';

/// 播放记录时间轴的单日分组（日记模式）。
class PlaybackHistoryDaySection {
  /// 创建单日分组。
  const PlaybackHistoryDaySection({
    required this.dateKey,
    required this.dayDate,
    required this.dateLabel,
    required this.works,
  });

  /// 本地自然日键值（格式 `YYYY-MM-DD`）。
  final String dateKey;

  /// 本地自然日零点时间戳。
  final DateTime dayDate;

  /// 展示日期文案（固定 `YYYY.MM.DD` 格式，例如 `2026.10.23`）。
  final String dateLabel;

  /// 当天按最近观看时间倒序排列的作品聚合列表。
  final List<PlaybackHistoryWorkGroup> works;
}

/// 同一自然日内按作品聚合的一组播放记录。
class PlaybackHistoryWorkGroup {
  /// 创建单日作品聚合分组。
  const PlaybackHistoryWorkGroup({
    required this.groupKey,
    required this.dateKey,
    required this.workId,
    required this.entries,
  });

  /// 唯一分组键（`${dateKey}::${workId.value}`），用于展开状态与组件标识。
  final String groupKey;

  /// 所属自然日键值（`YYYY-MM-DD`）。
  final String dateKey;

  /// 作品唯一主键。
  final WorkId workId;

  /// 当天该作品的播放记录及分组时的本地时间，展示时可复用同一次时区转换。
  final List<({PlaybackRecordEntity record, DateTime localTime})> entries;

  /// 当天该作品最近一次播放的记录。
  PlaybackRecordEntity get latestRecord => entries.first.record;

  /// 当天该作品记录总条数。
  int get entryCount => entries.length;
}

/// 播放记录时间轴分组与摘要纯领域构造器。
abstract final class PlaybackHistoryTimelineBuilder {
  /// 将平铺播放记录按「本地自然日 → 作品」二级结构聚合成日记式时间轴。
  static List<PlaybackHistoryDaySection> build(
    List<PlaybackRecordEntity> records,
  ) {
    if (records.isEmpty) {
      return const <PlaybackHistoryDaySection>[];
    }

    // 按插入顺序保留首次出现的日期和作品，每个自然日只构造一次本地零点。
    final days =
        <
          (int, int, int),
          Map<WorkId, List<({PlaybackRecordEntity record, DateTime localTime})>>
        >{};
    for (final rec in _newestFirst(records)) {
      final local = DateTime.fromMillisecondsSinceEpoch(rec.playedAtMs);
      final date = (local.year, local.month, local.day);
      final works = days[date] ??= {};
      (works[rec.workId] ??= []).add((record: rec, localTime: local));
    }
    return days.entries
        .map((day) {
          final (year, month, number) = day.key;
          final dayDate = DateTime(year, month, number);
          final dateKey = formatDateKey(dayDate);
          return PlaybackHistoryDaySection(
            dateKey: dateKey,
            dayDate: dayDate,
            dateLabel: formatDayHeaderLabel(dayDate),
            works: List<PlaybackHistoryWorkGroup>.unmodifiable(
              day.value.entries.map(
                (work) => PlaybackHistoryWorkGroup(
                  groupKey: '$dateKey::${work.key.value}',
                  dateKey: dateKey,
                  workId: work.key,
                  entries: List.unmodifiable(work.value),
                ),
              ),
            ),
          );
        })
        .toList(growable: false);
  }

  static int _compare(PlaybackRecordEntity a, PlaybackRecordEntity b) {
    final time = b.playedAtMs.compareTo(a.playedAtMs);
    if (time != 0) return time;
    final episode = (b.episodeNumber ?? -1).compareTo(a.episodeNumber ?? -1);
    return episode != 0 ? episode : b.id.compareTo(a.id);
  }

  static List<PlaybackRecordEntity> _newestFirst(
    List<PlaybackRecordEntity> records,
  ) {
    // 数据库已按时间倒序返回，仍需检查同一毫秒内的集号和主键次序。
    for (var i = 1; i < records.length; i++) {
      if (_compare(records[i - 1], records[i]) > 0) {
        return List.of(records)..sort(_compare);
      }
    }
    return records;
  }

  /// 生成规范自然日键（`YYYY-MM-DD`）。
  static String formatDateKey(DateTime localDay) {
    final y = localDay.year.toString().padLeft(4, '0');
    final m = localDay.month.toString().padLeft(2, '0');
    final d = localDay.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  /// 格式化时间轴日期分组头（统一为 `YYYY.MM.DD`，例如 `2026.07.08`）。
  static String formatDayHeaderLabel(DateTime localDay) {
    final y = localDay.year.toString().padLeft(4, '0');
    final m = localDay.month.toString().padLeft(2, '0');
    final d = localDay.day.toString().padLeft(2, '0');
    return '$y.$m.$d';
  }

  /// 格式化播放时间点（24 小时制 `HH:mm`）。
  static String formatClockHm(DateTime playedAt) {
    final local = playedAt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  /// 格式化收起态作品卡片的第二行摘要（如 `第 12 集 - 17:52`、`第 12 集 - 17:52 · 共 3 集`）。
  static String formatCollapsedSummary({
    required PlaybackRecordEntity latestRecord,
    required int entryCount,
    required bool isAudio,
    WorkRecord? work,
    String? workTitle,
    TmdbMediaType? workMediaType,
    int? mainEpisodeCount,
  }) {
    final timeStr = formatClockHm(latestRecord.playedAt);
    final leadLabel = _formatLatestLeadLabel(
      record: latestRecord,
      isAudio: isAudio,
      work: work,
      workTitle: workTitle,
      workMediaType: workMediaType,
      mainEpisodeCount: mainEpisodeCount,
    );
    final unit = isAudio ? '首' : '集';
    if (entryCount > 1) {
      return '$leadLabel - $timeStr · 共 $entryCount $unit';
    }
    return '$leadLabel - $timeStr';
  }

  static String _formatLatestLeadLabel({
    required PlaybackRecordEntity record,
    required bool isAudio,
    WorkRecord? work,
    String? workTitle,
    TmdbMediaType? workMediaType,
    int? mainEpisodeCount,
  }) {
    if (isAudio || record.isAudioRecord) {
      return EpisodeTitleFormatter.formatHistorySubtitleFields(
        episodeTitle: record.episodeTitle,
        isAudioRecord: record.isAudioRecord,
        seasonNumber: record.seasonNumber,
        episodeNumber: record.episodeNumber,
        workTitle: work?.title ?? workTitle,
        workMediaType: work?.tmdbMediaType ?? workMediaType,
        mainEpisodeCount: mainEpisodeCount,
      );
    }

    if (record.seasonNumber == 0) {
      return EpisodeTitleFormatter.formatHistorySubtitleFields(
        episodeTitle: record.episodeTitle,
        isAudioRecord: record.isAudioRecord,
        seasonNumber: record.seasonNumber,
        episodeNumber: record.episodeNumber,
        workTitle: work?.title ?? workTitle,
        workMediaType: work?.tmdbMediaType ?? workMediaType,
        mainEpisodeCount: mainEpisodeCount,
      );
    }

    final effectiveType = work?.tmdbMediaType ?? workMediaType;
    final isSingleMain =
        effectiveType == TmdbMediaType.movie ||
        (mainEpisodeCount == 1 && record.episodeNumber == null);
    if (isSingleMain) {
      return '正片';
    }

    final epNum = record.episodeNumber;
    if (epNum != null) {
      return '第 $epNum 集';
    }
    return EpisodeTitleFormatter.formatHistorySubtitleFields(
      episodeTitle: record.episodeTitle,
      isAudioRecord: record.isAudioRecord,
      seasonNumber: record.seasonNumber,
      episodeNumber: record.episodeNumber,
      workTitle: work?.title ?? workTitle,
      workMediaType: work?.tmdbMediaType ?? workMediaType,
      mainEpisodeCount: mainEpisodeCount,
    );
  }
}
