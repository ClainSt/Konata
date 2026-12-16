import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 海报墙基准仅使用本轮样本目录，隔离真实媒体与数据库。
SourceId addWorkloadSource(LibraryDatabase db, Directory root) {
  final sourceId = SourceId('benchmark-source');
  db.mediaSources.upsert(
    MediaSourceRecord(
      id: sourceId,
      kind: MediaSourceKind.local,
      label: '性能测试专用虚拟媒体源',
      location: root.path,
      createdAtMs: 1,
      updatedAtMs: 1,
    ),
  );
  return sourceId;
}

/// 对照测试与设备负载测试按相同顺序写入作品、单集和版本。
void seedLibraryWorkload(LibraryDatabase db, SourceId sourceId, List<String> covers, int count, {bool scored = false}) {
  for (var i = 0; i < count; i++) {
    final workId = WorkId('benchmark-work-$i');
    final episodeId = EpisodeId('benchmark-episode-$i');
    db.works.upsert(
      WorkRecord(
        id: workId,
        title: '测试动画 第$i部',
        originalTitle: 'テストアニメ $i',
        year: 2023,
        bangumiScore: scored ? 7.4 + (i % 12) / 10 : null,
        tmdbId: 900000 + i,
        tmdbMediaType: TmdbMediaType.tv,
        posterRef: ArtworkRef.localCustom(localPath: covers[i % covers.length]),
        scrapeStatus: ScrapeStatus.matched,
        updatedAtMs: 1,
      ),
    );
    db.episodes.upsert(
      EpisodeRecord(
        id: episodeId,
        workId: workId,
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
        title: '第1话',
        updatedAtMs: 1,
      ),
    );
    db.mediaVariants.upsert(
      MediaVariantRecord(
        id: VariantId('benchmark-variant-$i'),
        workId: workId,
        episodeId: episodeId,
        sourceId: sourceId,
        relativePath: '作品$i/01.mkv',
        fileName: '01.mkv',
        fileSize: 1024,
        updatedAtMs: 1,
      ),
    );
  }
}

/// 读取进程累计内核与用户态处理器时间，避免把等待时间当作 CPU 时间。
int processCpuMicros() {
  if (Platform.isWindows) {
    final kernel = DynamicLibrary.open('kernel32.dll');
    final getProcess = kernel.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('GetCurrentProcess');
    final getTimes = kernel
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
          int Function(Pointer<Void>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
        >('GetProcessTimes');
    final times = calloc<Uint64>(4);
    try {
      if (getTimes(getProcess(), times, times + 1, times + 2, times + 3) == 0) {
        throw StateError('读取 Windows 进程处理器时间失败');
      }
      return (times[2] + times[3]) ~/ 10;
    } finally {
      calloc.free(times);
    }
  }
  if (Platform.isAndroid && sizeOf<IntPtr>() == 8) {
    final clock = DynamicLibrary.open(
      'libc.so',
    ).lookupFunction<Int32 Function(Int32, Pointer<IntPtr>), int Function(int, Pointer<IntPtr>)>('clock_gettime');
    final time = calloc<IntPtr>(2);
    try {
      if (clock(2, time) != 0) {
        throw StateError('读取 Android 进程处理器时间失败');
      }
      return time[0] * 1000000 + time[1] ~/ 1000;
    } finally {
      calloc.free(time);
    }
  }
  throw UnsupportedError('当前设备不支持进程处理器时间采样');
}
