import '../models/episode.dart';
import '../models/media_variant.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import 'library_repository.dart';

/// 文件归属或编号改变时准备双库提交。这里不持有数据库连接或网络资源。
final class ScrapeTransfer {
  final works = <({Work work, Work? expected})>[];
  final episodes = <Episode>[];
  final variants = <MediaVariant>[];
  final removedVariants = <MediaVariant>[];
  final cleanupWorkIds = <String>{};
  final retiredEpisodes = <String, Set<String>>{};
  final reassignments = <String, FileReassignment>{};
  final candidates = <String, List<ScrapeCandidateSummary>>{};
  final moves = <String, Map<String, Map<String, Episode?>>>{};
  final afterCommit = <void Function()>[];

  /// 同一源作品可能拆到多个目标，按文件编号保存最终分集。
  void recordMoves(String targetId, Map<String, Map<String, Episode?>> moved) {
    for (final entry in moved.entries) {
      moves.putIfAbsent(entry.key, () => {})[targetId] = entry.value;
    }
  }
}

/// 支持双库恢复的仓储在取得写锁后复核准备期间的快照，成功后才发布内存变更。
abstract interface class ScrapeTransferStore {
  Future<void> commitScrapeTransfer(
    String firstWorkId,
    Future<void> Function(ScrapeTransfer transfer) prepare,
    void Function() checkCancelled,
  );
}
