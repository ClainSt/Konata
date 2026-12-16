import 'dart:convert';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:test/test.dart';

Uint8List _buildFlacWithTagsAndDuration({
  required int sampleRate,
  required int totalSamples,
  required List<String> comments,
}) {
  final out = BytesBuilder();
  out.add(ascii.encode('fLaC'));

  // STREAMINFO 元数据块（34 字节，非最后一块）。
  final streamInfo = Uint8List(34);
  streamInfo[10] = (sampleRate >> 12) & 0xFF;
  streamInfo[11] = (sampleRate >> 4) & 0xFF;
  streamInfo[12] = ((sampleRate & 0x0F) << 4) | 0x02;
  streamInfo[13] = ((totalSamples >> 32) & 0x0F) | (23 << 4);
  streamInfo[14] = (totalSamples >> 24) & 0xFF;
  streamInfo[15] = (totalSamples >> 16) & 0xFF;
  streamInfo[16] = (totalSamples >> 8) & 0xFF;
  streamInfo[17] = totalSamples & 0xFF;
  out.add(<int>[0x00, 0x00, 0x00, 34]);
  out.add(streamInfo);

  // VORBIS_COMMENT 元数据块（最后一块）。
  final vc = BytesBuilder();
  void addUint32Le(int value) {
    vc.add(<int>[value & 0xFF, (value >> 8) & 0xFF, (value >> 16) & 0xFF, (value >> 24) & 0xFF]);
  }

  final vendor = utf8.encode('konata-test');
  addUint32Le(vendor.length);
  vc.add(vendor);
  addUint32Le(comments.length);
  for (final item in comments) {
    final encoded = utf8.encode(item);
    addUint32Le(encoded.length);
    vc.add(encoded);
  }
  final vcBytes = vc.takeBytes();
  out.add(<int>[0x84, (vcBytes.length >> 16) & 0xFF, (vcBytes.length >> 8) & 0xFF, vcBytes.length & 0xFF]);
  out.add(vcBytes);
  return out.takeBytes();
}

Uint8List _buildId3v24WithTags({
  required String title,
  required String artist,
  required String album,
  required String tlenMs,
}) {
  final frames = BytesBuilder();
  void addTextFrame(String id, String text) {
    final payload = <int>[3, ...utf8.encode(text)];
    final size = payload.length;
    frames.add(ascii.encode(id));
    frames.add(<int>[(size >> 21) & 0x7F, (size >> 14) & 0x7F, (size >> 7) & 0x7F, size & 0x7F, 0x00, 0x00]);
    frames.add(payload);
  }

  addTextFrame('TIT2', title);
  addTextFrame('TPE1', artist);
  addTextFrame('TALB', album);
  addTextFrame('TLEN', tlenMs);
  final body = frames.takeBytes();
  final len = body.length;
  return Uint8List.fromList(<int>[
    ...ascii.encode('ID3'),
    4,
    0,
    0,
    (len >> 21) & 0x7F,
    (len >> 14) & 0x7F,
    (len >> 7) & 0x7F,
    len & 0x7F,
    ...body,
  ]);
}

void main() {
  test('同一文件头提取独立封面、同步歌词与标签，可按需跳过各类资源', () {
    final tagged = _buildFlacWithTagsAndDuration(
      sampleRate: 48000,
      totalSamples: 48000 * 90,
      comments: ['TITLE=合成曲目', 'LYRICS=纯文本', 'SYNCEDLYRICS=[00:01]同步歌词'],
    );
    // 在音频流信息和最后的注释块之前插入短封面，验证单独取图也不持有原始文件头。
    final bytes = Uint8List.fromList([
      ...tagged.take(4),
      6,
      0,
      0,
      35,
      ...List.filled(28, 0),
      0,
      0,
      0,
      3,
      1,
      2,
      3,
      ...tagged.skip(4),
    ]);
    const extract = AudioAssetExtractor.extractEmbeddedHeaderAssetsFromBytes;
    final combined = extract(bytes);
    expect(combined.lyrics, '[00:01]同步歌词');
    expect(combined.tags.title, '合成曲目');
    expect(combined.tags.durationSeconds, 90);
    final only = extract(bytes, probeLyrics: false, probeTags: false);
    expect(only.lyrics, isNull);
    expect(only.tags.title, isNull);
    expect(extract(bytes, probeCover: false).cover, isNull);
    bytes.fillRange(0, bytes.length, 0);
    expect(combined.cover, [1, 2, 3]);
    expect(only.cover, [1, 2, 3]);
  });

  test('从 FLAC STREAMINFO 与 VorbisComment 提取歌手、专辑、曲名及精确时长', () {
    final bytes = _buildFlacWithTagsAndDuration(
      sampleRate: 96000,
      totalSamples: 96000 * 193,
      comments: const ['TITLE=65535', 'ARTIST=中川翔子', 'ALBUM=65535'],
    );
    final tags = AudioAssetExtractor.extractEmbeddedTagsFromHeaderBytes(bytes);
    expect(tags.title, '65535');
    expect(tags.artist, '中川翔子');
    expect(tags.album, '65535');
    expect(tags.durationSeconds, closeTo(193.0, 0.01));
  });

  test('支持 FLAC 多演唱者与 ID3v2.4 多值演唱者及 TLEN 时长提取', () {
    final flacBytes = _buildFlacWithTagsAndDuration(
      sampleRate: 44100,
      totalSamples: 44100 * 215,
      comments: const ['TITLE=合作曲', 'ARTIST=歌手甲', 'ARTIST=歌手乙', 'ALBUM=OST'],
    );
    final flacTags = AudioAssetExtractor.extractEmbeddedTagsFromHeaderBytes(flacBytes);
    expect(flacTags.artist, '歌手甲/歌手乙');
    expect(flacTags.durationSeconds, closeTo(215.0, 0.01));

    final id3Bytes = _buildId3v24WithTags(title: '65535', artist: '中川翔子\u0000Guest', album: '65535', tlenMs: '193000');
    final id3Tags = AudioAssetExtractor.extractEmbeddedTagsFromHeaderBytes(id3Bytes);
    expect(id3Tags.title, '65535');
    expect(id3Tags.artist, '中川翔子/Guest');
    expect(id3Tags.album, '65535');
    expect(id3Tags.durationSeconds, closeTo(193.0, 0.01));
  });
}
