import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';

/// 独立合成音频的逐帧校验，覆盖解码后、设备格式转换前的 PCM。
Future<List<Map<String, Object>>> auditDecodedPcm(Directory root) async {
  final dir = await Directory('${root.path}/pcm-audit').create();
  final results = <Map<String, Object>>[];
  try {
    for (final rate in [44100, 48000, 96000]) {
      for (final bits in [16, 24]) {
        final bytesPerSample = bits ~/ 8;
        final decodedBytesPerSample = bits == 16 ? 2 : 4;
        final data = ByteData(rate * 2 * bytesPerSample);
        final decoded = ByteData(rate * 2 * decodedBytesPerSample);
        final amplitude = bits == 16 ? 10000 : 2500000;
        for (var frame = 0; frame < rate; frame++) {
          for (var channel = 0; channel < 2; channel++) {
            final index = frame * 2 + channel;
            final frequency = channel == 0 ? 997 : 1703;
            final value =
                (amplitude * math.sin(2 * math.pi * frequency * frame / rate))
                    .round();
            if (bits == 16) {
              data.setInt16(index * 2, value, Endian.little);
              decoded.setInt16(index * 2, value, Endian.little);
            } else {
              for (var i = 0; i < 3; i++) {
                data.setUint8(index * 3 + i, (value >> (i * 8)) & 255);
              }
              decoded.setInt32(index * 4, value << 8, Endian.little);
            }
          }
        }
        final header = ByteData(44);
        void tag(int offset, String value) {
          for (var i = 0; i < value.length; i++) {
            header.setUint8(offset + i, value.codeUnitAt(i));
          }
        }

        tag(0, 'RIFF');
        header.setUint32(4, 36 + data.lengthInBytes, Endian.little);
        tag(8, 'WAVE');
        tag(12, 'fmt ');
        header.setUint32(16, 16, Endian.little);
        header.setUint16(20, 1, Endian.little);
        header.setUint16(22, 2, Endian.little);
        header.setUint32(24, rate, Endian.little);
        header.setUint32(28, rate * 2 * bytesPerSample, Endian.little);
        header.setUint16(32, 2 * bytesPerSample, Endian.little);
        header.setUint16(34, bits, Endian.little);
        tag(36, 'data');
        header.setUint32(40, data.lengthInBytes, Endian.little);
        final fixture = File('${dir.path}/$rate-$bits.wav');
        await fixture.writeAsBytes([
          ...header.buffer.asUint8List(),
          ...data.buffer.asUint8List(),
        ]);
        final expected = decoded.buffer.asUint8List();
        final sampleTimes = <int>[];
        for (var round = 0; round < 6; round++) {
          final timer = Stopwatch()..start();
          await _auditOne(
            fixture: fixture,
            configDir: dir,
            rate: rate,
            format: bits == 16 ? 's16' : 's32',
            expected: expected,
            bytesPerFrame: 2 * decodedBytesPerSample,
          );
          if (round > 0) sampleTimes.add(timer.elapsedMicroseconds);
        }
        results.add({
          'rate': rate,
          'bits': bits,
          'frames': rate,
          'rounds': sampleTimes.length,
          'allFrameChecksumsMatch': true,
          'elapsedUs': sampleTimes,
        });
      }
    }
    return results;
  } finally {
    await dir.delete(recursive: true);
  }
}

int _adler32(Uint8List bytes, int start, int end) {
  var a = 0;
  var b = 0;
  for (var i = start; i < end; i++) {
    a = (a + bytes[i]) % 65521;
    b = (b + a) % 65521;
  }
  return (b << 16) | a;
}

Future<void> _auditOne({
  required File fixture,
  required Directory configDir,
  required int rate,
  required String format,
  required Uint8List expected,
  required int bytesPerFrame,
}) async {
  final client = FfiLibMpvClient.create();
  StreamSubscription<MpvClientEvent>? subscription;
  final done = Completer<void>();
  final framePattern = RegExp(
    r'fmt:(\S+) channels:(\d+) chlayout:\S+ rate:(\d+) '
    r'nb_samples:(\d+) checksum:([0-9a-fA-F]+)',
  );
  var cursor = 0;
  var ended = false;
  void check(int result, String action) {
    if (result < 0) {
      throw StateError('$action：${client.errorString(result)}');
    }
  }

  try {
    MpvQualityProfile.applyPreInitAudioOptions(
      client,
      config: const PlaybackQualityConfig(),
      mpvConfigDir: configDir,
      desktopDelegate: Platform.isWindows
          ? const WindowsMpvProfileDelegate()
          : null,
    );
    // 隔离数字校验，不在物理扬声器播放测试信号，也不改变用户安全链。
    for (final entry in {
      'config': 'no',
      'ao': 'null',
      'ao-null-untimed': 'yes',
      'audio-samplerate': '$rate',
      'audio-channels': 'stereo',
      'audio-format': format,
      'af': 'lavfi=[aformat=sample_fmts=$format,ashowinfo]',
      'audio-spdif': '',
      'replaygain': 'no',
      'volume': '100',
    }.entries) {
      check(client.setOptionString(entry.key, entry.value), entry.key);
    }
    check(client.initialize(), '初始化数字输出');
    check(client.requestLogMessages('debug'), '开启逐帧采样校验');
    subscription = client.events.listen((event) {
      if (done.isCompleted) return;
      try {
        if (event is MpvLogMessageEvent && event.text.contains('ashowinfo')) {
          for (final match in framePattern.allMatches(event.text)) {
            final frames = int.parse(match[4]!);
            final next = cursor + frames * bytesPerFrame;
            if (match[1] != format ||
                int.parse(match[2]!) != 2 ||
                int.parse(match[3]!) != rate ||
                frames <= 0 ||
                next > expected.length ||
                _adler32(expected, cursor, next) !=
                    int.parse(match[5]!, radix: 16)) {
              throw StateError('PCM 不一致：$rate Hz $format，偏移 $cursor');
            }
            cursor = next;
          }
        } else if (event is MpvEndFileEvent) {
          if (event.reason != MpvEndFileReason.eof || event.errorCode < 0) {
            throw StateError('PCM 未正常解码结束：${event.errorCode}');
          }
          ended = true;
        }
        // 日志与文件结束事件可能异序，必须同时收齐完整 PCM 与 EOF。
        if (ended && cursor == expected.length) done.complete();
      } catch (error, stack) {
        done.completeError(error, stack);
      }
    });
    check(client.command(['loadfile', fixture.path, 'replace']), '装载合成音频');
    await done.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () => throw StateError(
        'PCM 校验未收齐：$rate Hz $format，$cursor/${expected.length} 字节',
      ),
    );
  } finally {
    await subscription?.cancel();
    await client.dispose();
  }
}

/// 解码格式与 libmpv 设备交付格式分开记录，不以源格式冒充实际输出。
Map<String, Object?> captureAudioRouteEvidence(LibMpvClient client) => {
  'inputRate': client.getPropertyInt64('audio-params/samplerate'),
  'inputFormat': client.getPropertyString('audio-params/format'),
  'inputChannels': client.getPropertyInt64('audio-params/channel-count'),
  'outputRate': client.getPropertyInt64('audio-out-params/samplerate'),
  'outputFormat': client.getPropertyString('audio-out-params/format'),
  'outputChannels': client.getPropertyInt64('audio-out-params/channel-count'),
  'backend': client.getPropertyString('current-ao'),
  'device': client.getPropertyString('audio-device'),
  'exclusiveRequested': client.getPropertyFlag('audio-exclusive'),
};
