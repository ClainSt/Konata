import 'dart:async';

/// 一个 PotPlayer 进程同一时刻只能为一集回报进度。单实例切换文件后释放原集的跟踪。
final class PotPlayerSession {
  PotPlayerSession(this.pid) {
    _owners[pid]?._replaced.complete();
    _owners[pid] = this;
  }

  static final _owners = <int, PotPlayerSession>{};
  final int pid;
  final _replaced = Completer<void>();

  bool get active => identical(_owners[pid], this);
  Future<void> get replaced => _replaced.future;

  void release() {
    if (active) _owners.remove(pid);
  }

  /// 未取得有效采样、正常且迅速退出的启动进程才可能是单实例转发器。
  static bool mayHaveForwarded({required int exitCode, required Duration lifetime, required bool sampled}) =>
      exitCode == 0 && !sampled && lifetime < const Duration(seconds: 4);
}
