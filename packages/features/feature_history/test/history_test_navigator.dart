import 'package:konata_contracts/konata_contracts.dart';

/// 记录播放历史在列表和控制器中发起的导航参数。
final class HistoryTestNavigator implements AppNavigator {
  final videoCalls = <({WorkId workId, EpisodeId? episodeId, VariantId? variantId})>[];
  final audioCalls =
      <({WorkId workId, VariantId? variantId, int? initialCueTrackIndex, int? initialPositionSeconds})>[];
  final List<WorkId> detailCalls = <WorkId>[];

  @override
  Future<void> openAudioPlayer({
    required WorkId workId,
    VariantId? variantId,
    int? initialCueTrackIndex,
    int? initialPositionSeconds,
  }) async {
    audioCalls.add((
      workId: workId,
      variantId: variantId,
      initialCueTrackIndex: initialCueTrackIndex,
      initialPositionSeconds: initialPositionSeconds,
    ));
  }

  @override
  Future<void> openSettings({String? sectionId}) async {}

  @override
  Future<void> openVideoPlayer({required WorkId workId, EpisodeId? episodeId, VariantId? variantId}) async {
    videoCalls.add((workId: workId, episodeId: episodeId, variantId: variantId));
  }

  @override
  Future<void> openWorkDetail(WorkId workId, {String? initialTabId}) async {
    detailCalls.add(workId);
  }

  @override
  Future<bool> pop() async => true;

  @override
  Future<void> switchNavSection(String sectionId) async {}
}
