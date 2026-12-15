import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 记录桌面播放器的启动参数，按场景手动送回进度。
final class FakeVideoRelay implements DesktopRelayGateway {
  bool configured = false;
  bool succeeds = true;
  int calls = 0;
  int? start;
  String? target;
  VariantId? variant;
  PlaybackProgressCallback? progress;
  Future<void> Function()? beforeResult;

  @override
  Future<List<RelayTargetDescriptor>> listVideoTargets() async => configured
      ? [
          const RelayTargetDescriptor(
            id: 'other',
            name: '其他',
            kindKey: 'mpv',
            isDefault: false,
            configured: true,
          ),
          const RelayTargetDescriptor(
            id: 'default',
            name: '默认',
            kindKey: 'mpv',
            isDefault: true,
            configured: true,
          ),
        ]
      : [];

  @override
  Future<LaunchPlaybackResult> launchVideo({
    required WorkRecord work,
    required EpisodeSummaryView episode,
    required MediaVariantRecord variant,
    MediaSourceView? source,
    String? targetId,
    String? preferredKindKey,
    int startSeconds = 0,
    int? mainEpisodeCount,
    PlaybackProgressCallback? onProgressUpdate,
  }) async {
    calls++;
    start = startSeconds;
    target = targetId;
    this.variant = variant.id;
    progress = onProgressUpdate;
    await beforeResult?.call();
    return LaunchPlaybackResult(
      launched: succeeds,
      message: succeeds ? '已启动外部播放器' : '播放器启动失败',
    );
  }

  @override
  Future<LaunchPlaybackResult> launchAudio({
    required WorkRecord work,
    required EpisodeSummaryView episode,
    required MediaVariantRecord variant,
    MediaSourceView? source,
    String? targetId,
    int startSeconds = 0,
    double? exactStartSeconds,
    PlaybackProgressCallback? onProgressUpdate,
  }) async => throw StateError('不应调用外部音频');

  @override
  Future<LaunchPlaybackResult> launchAudioAlbum(
    ExternalAudioAlbumRelayRequest request, {
    ExternalAudioProgressCallback? onTrackProgress,
  }) async => throw StateError('不应调用外部音频专辑');

  @override
  Future<FoobarComponentStatusSnapshot> probeAudioPlayerStatus({
    int beefwebPort = 8880,
  }) async => throw StateError('不应探测音频组件');

  @override
  Future<void> stopActiveExternalAudioSession({int beefwebPort = 8880}) async =>
      throw StateError('不应直接停止外部音频');
}
