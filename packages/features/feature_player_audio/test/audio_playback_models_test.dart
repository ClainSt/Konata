import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('音频规格按来源呈现', () {
    test('AAC 普通规格不显示源码率或浮点解码精度', () {
      const snapshot = AudioPlaybackSnapshot(
        audioCodecName: ' aac ',
        sampleRateHz: 44100,
        bitDepth: 32,
        bitrateKbps: 128,
        channelCount: 2,
      );
      expect(snapshot.formattedAudioSpec, 'AAC · 44.1 kHz');
      expect(snapshot.audioSpecDescription, '源编码：AAC · 解码采样率：44.1 kHz');
      expect(
        snapshot.copyWith(bitrateKbps: 0).formattedAudioSpec,
        'AAC · 44.1 kHz',
      );
    });

    test('FLAC 的解码位宽和旧曲码率不构成当前源规格', () {
      for (final decodedBits in [16, 32, 64]) {
        for (final knownOrOldBitrate in [0, 691]) {
          final snapshot = AudioPlaybackSnapshot(
            audioCodecName: 'flac',
            sampleRateHz: 44100,
            bitDepth: decodedBits,
            bitrateKbps: knownOrOldBitrate,
          );
          expect(snapshot.formattedAudioSpec, 'FLAC · 44.1 kHz');
          expect(
            snapshot.audioSpecDescription,
            '源编码：FLAC · 解码采样率：44.1 kHz',
          );
          expect(snapshot.bitDepth, decodedBits);
          expect(snapshot.bitrateKbps, knownOrOldBitrate);
        }
      }
    });

    test('已知各字段独立显示，未知或无效不补造', () {
      const unknown = AudioPlaybackSnapshot(
        sampleRateHz: -1,
        bitDepth: -1,
        bitrateKbps: -1,
        channelCount: -1,
      );
      expect(unknown.formattedAudioSpec, isEmpty);
      expect(unknown.audioSpecDescription, isEmpty);
      expect(unknown.copyWith(bitrateKbps: 726).formattedAudioSpec, isEmpty);
      expect(unknown.copyWith(bitrateKbps: 726).audioSpecDescription, isEmpty);
      expect(
        unknown.copyWith(sampleRateHz: 11025, bitDepth: 32).formattedAudioSpec,
        '11.025 kHz',
      );
      expect(
        unknown
            .copyWith(audioCodecName: 'pcm_s24le', bitDepth: 24)
            .formattedAudioSpec,
        'PCM_S24LE',
      );
    });

    test('仅在存在可信源位深回执时展示源位深，且忽略解码位宽与越界值', () {
      const flac24 = AudioPlaybackSnapshot(
        audioCodecName: 'flac',
        sampleRateHz: 96000,
        bitDepth: 32,
        verifiedSourceBitDepth: 24,
        bitrateKbps: 2800,
      );
      expect(flac24.formattedAudioSpec, 'FLAC · 24-bit · 96 kHz');
      expect(
        flac24.audioSpecDescription,
        '源编码：FLAC · 源位深：24-bit · 解码采样率：96 kHz',
      );

      final cleared = flac24.copyWith(clearVerifiedSourceBitDepth: true);
      expect(cleared.verifiedSourceBitDepth, isNull);
      expect(cleared.formattedAudioSpec, 'FLAC · 96 kHz');
      expect(cleared.audioSpecDescription, '源编码：FLAC · 解码采样率：96 kHz');

      for (final invalid in [0, 3, 33, -16]) {
        final bad = flac24.copyWith(verifiedSourceBitDepth: invalid);
        expect(bad.formattedAudioSpec, 'FLAC · 96 kHz');
        expect(bad.audioSpecDescription, '源编码：FLAC · 解码采样率：96 kHz');
      }
    });
  });
}
