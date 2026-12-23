part of 'local_stream_bridge.dart';

/// 本地回环流网桥集中配置常量。
abstract final class StreamBridgeConfig {
  /// 单路回环会话无活跃连接后的默认空闲回收时长。
  static const Duration sessionIdleTimeout = Duration(minutes: 20);

  /// 后台巡检空闲会话的周期。
  static const Duration reaperInterval = Duration(minutes: 2);

  /// 本地套接字写入心跳与空转判定超时。
  static const Duration socketIdleTimeout = Duration(seconds: 45);

  /// 外挂字幕最大允许拉取体积上限（32 MiB，防止误将视频流当作字幕）。
  static const int maxSubtitleMaterializeBytes = 32 * 1024 * 1024;
}

class _SingleDigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) {
    digest = data;
  }

  @override
  void close() {}
}

class _RegisteredStreamSession {
  _RegisteredStreamSession({
    required this.token,
    required this.gateway,
    required this.relativePath,
    required this.fileName,
    required this.ownsGateway,
    required this.etag,
    this.sourceKind = MediaSourceKind.webdav,
    DateTime? createdAt,
    this.cachedLength,
  }) : lastAccessedAt = createdAt ?? DateTime.now();

  final String token;
  final ByteRangeReadableGateway gateway;
  final String relativePath;
  final String fileName;
  final bool ownsGateway;
  final String etag;
  final MediaSourceKind sourceKind;
  DateTime lastAccessedAt;
  int activeStreams = 0;
  bool revoked = false;
  final transferCancels = <Future<void> Function()>{};

  /// 先撤销传输租约，再释放共享网关，防止迟到的预取读到已关闭句柄。
  Future<void> revokeTransfers() async {
    revoked = true;
    final cancels = transferCancels.toList(growable: false);
    await Future.wait(
      cancels.map((cancel) async {
        try {
          await cancel();
        } catch (error, stack) {
          developer.log('撤销传输租约失败', name: 'konata.local_stream_bridge', error: error, stackTrace: stack);
        }
      }),
    );
    windowReader?.clear();
  }

  int? cachedLength;
  Future<int?>? inflightLengthProbe;
  RemoteWindowReader? windowReader;
  Future<void> Function()? prewarmCancel;
  String? lastDiagnosticError;
  SourceAccessProblemKind? lastDiagnosticKind;
}
