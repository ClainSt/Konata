import 'package:engine_playback/src/infrastructure/players/potplayer_session.dart';
import 'package:test/test.dart';

void main() {
  test('单实例切换文件仅结束对应进程的旧跟踪，迟到释放不影响新集', () async {
    final first = PotPlayerSession(101);
    final other = PotPlayerSession(102);
    final next = PotPlayerSession(101);
    addTearDown(other.release);
    addTearDown(next.release);
    await first.replaced.timeout(const Duration(seconds: 1));
    expect(first.active, isFalse);
    first.release();
    expect(next.active, isTrue);
    expect(other.active, isTrue);
    next.release();
    expect(next.active, isFalse);
  });

  test('已有采样、启动失败或正常长时间播放后不接管其它进程', () {
    for (final (code, seconds, sampled, eligible) in [
      (0, 1, false, true),
      (0, 1, true, false),
      (1, 1, false, false),
      (0, 4, false, false),
    ]) {
      expect(
        PotPlayerSession.mayHaveForwarded(
          exitCode: code,
          lifetime: Duration(seconds: seconds),
          sampled: sampled,
        ),
        eligible,
      );
    }
  });
}
