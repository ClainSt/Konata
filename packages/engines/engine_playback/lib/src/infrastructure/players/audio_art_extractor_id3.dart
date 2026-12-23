part of 'audio_art_extractor.dart';

EmbeddedAudioHeaderTags _extractId3v2Tags(Uint8List bytes, {LegacyCodePageDecoder? legacyDecoder}) {
  String? title;
  String? artist;
  String? albumArtist;
  String? album;
  double? durationSeconds;

  _walkId3v2Frames(bytes, const {'TIT2', 'TT2', 'TPE1', 'TP1', 'TPE2', 'TP2', 'TALB', 'TAL', 'TLEN', 'TLE'}, (
    frameId,
    frameData,
  ) {
    final isTitle = frameId == 'TIT2' || frameId == 'TT2';
    final isArtist = frameId == 'TPE1' || frameId == 'TP1';
    final isAlbumArtist = frameId == 'TPE2' || frameId == 'TP2';
    final isAlbum = frameId == 'TALB' || frameId == 'TAL';
    final isDuration = frameId == 'TLEN' || frameId == 'TLE';
    final text = _parseId3TextFrame(
      frameData,
      legacyDecoder: legacyDecoder,
      joinMultiValues: isArtist || isAlbumArtist,
    );
    if (text == null || text.isEmpty) return false;
    if (isTitle) {
      title ??= text;
    } else if (isArtist) {
      artist ??= text;
    } else if (isAlbumArtist) {
      albumArtist ??= text;
    } else if (isAlbum) {
      album ??= text;
    } else if (isDuration) {
      final ms = double.tryParse(text);
      if (ms != null && ms > 0) {
        durationSeconds ??= ms / 1000.0;
      }
    }
    return false;
  });

  return (title: title, artist: artist ?? albumArtist, album: album, durationSeconds: durationSeconds);
}

String? _parseId3TextFrame(Uint8List frame, {LegacyCodePageDecoder? legacyDecoder, bool joinMultiValues = false}) {
  if (frame.length < 2) return null;
  final encoding = frame[0];
  final raw = _decodeId3StringBytes(
    Uint8List.sublistView(frame, 1),
    encoding,
    legacyDecoder: legacyDecoder,
    preserveNullSeparator: joinMultiValues,
  );
  if (!joinMultiValues || !raw.contains('\u0000')) {
    final trimmed = raw.replaceAll('\u0000', '').trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  final parts = raw.split('\u0000').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
  return parts.isEmpty ? null : parts.join('/');
}

/// 通用 ID3v2 帧遍历器（兼容 v2.2/v2.3/v2.4 扩展头与帧头长度），回调返回 `true` 时提前终止。
void _walkId3v2Frames(Uint8List bytes, Set<String> ids, bool Function(String id, Uint8List data) onFrame) {
  if (bytes.length < 10) return;
  final majorVersion = bytes[3];
  final flags = bytes[5];
  final tagSize = AudioAssetExtractor._readSyncSafeInt(bytes, 6);
  var offset = 10;
  if ((flags & 0x40) != 0 && offset + 4 <= bytes.length) {
    final extSize = majorVersion >= 4
        ? AudioAssetExtractor._readSyncSafeInt(bytes, offset)
        : AudioAssetExtractor._readUint32Be(bytes, offset);
    offset += extSize + (majorVersion >= 4 ? 0 : 4);
  }
  final tagEnd = (10 + tagSize) <= bytes.length ? (10 + tagSize) : bytes.length;

  while (offset + (majorVersion == 2 ? 6 : 10) <= tagEnd) {
    if (bytes[offset] == 0) break;
    final String frameId;
    final int frameSize;
    final int headerLen;
    var frameFlags2 = 0;
    if (majorVersion == 2) {
      frameId = String.fromCharCodes(bytes, offset, offset + 3);
      frameSize = (bytes[offset + 3] << 16) | (bytes[offset + 4] << 8) | bytes[offset + 5];
      headerLen = 6;
    } else {
      frameId = String.fromCharCodes(bytes, offset, offset + 4);
      frameSize = majorVersion >= 4
          ? AudioAssetExtractor._readSyncSafeInt(bytes, offset + 4)
          : AudioAssetExtractor._readUint32Be(bytes, offset + 4);
      frameFlags2 = bytes[offset + 9];
      headerLen = 10;
    }
    offset += headerLen;
    if (frameSize <= 0 || offset + frameSize > tagEnd) break;
    if (ids.contains(frameId)) {
      // 图像沿用原有帧负载；文本与歌词跳过 ID3v2.4 可选的四字节数据长度指示。
      final hasLength = majorVersion >= 4 && (frameFlags2 & 0x01) != 0 && frameId != 'APIC' && frameId != 'PIC';
      final start = offset + (hasLength ? 4 : 0);
      if (start < offset + frameSize && onFrame(frameId, Uint8List.sublistView(bytes, start, offset + frameSize))) {
        break;
      }
    }
    offset += frameSize;
  }
}

String? _extractId3v2Lyrics(Uint8List bytes, {LegacyCodePageDecoder? legacyDecoder}) {
  String? syncedBest;
  String? plainBest;

  _walkId3v2Frames(bytes, const {'USLT', 'ULT', 'TXXX'}, (frameId, frameData) {
    final text = frameId == 'TXXX'
        ? _parseId3TxxxLyrics(frameData, legacyDecoder: legacyDecoder)
        : _parseId3UsltPayload(frameData, legacyDecoder: legacyDecoder);
    if (text != null && text.trim().isNotEmpty) {
      final trimmed = text.trim();
      if (AudioAssetExtractor._lrcTimestampProbe.hasMatch(trimmed)) {
        syncedBest ??= trimmed;
      } else {
        plainBest ??= trimmed;
      }
    }
    return false;
  });
  return syncedBest ?? plainBest;
}

String? _parseId3UsltPayload(Uint8List frame, {LegacyCodePageDecoder? legacyDecoder}) {
  if (frame.length < 5) return null;
  final encoding = frame[0];
  // 跳过 3 字节语言码，再跳过按编码终止的描述文本。
  var cursor = 4;
  cursor = _skipId3EncodedString(frame, cursor, encoding);
  if (cursor >= frame.length) return null;
  return _decodeId3StringBytes(Uint8List.sublistView(frame, cursor), encoding, legacyDecoder: legacyDecoder);
}

String? _parseId3TxxxLyrics(Uint8List frame, {LegacyCodePageDecoder? legacyDecoder}) {
  if (frame.length < 3) return null;
  final encoding = frame[0];
  final valueStart = _skipId3EncodedString(frame, 1, encoding);
  if (valueStart >= frame.length) return null;
  final termLen = (encoding == 1 || encoding == 2) ? 2 : 1;
  final descEnd = (valueStart - termLen).clamp(1, frame.length);
  final desc = _decodeId3StringBytes(
    Uint8List.sublistView(frame, 1, descEnd),
    encoding,
    legacyDecoder: legacyDecoder,
  ).trim().toUpperCase();
  if (desc != 'LYRICS' && desc != 'UNSYNCEDLYRICS' && desc != 'UNSYNCED LYRICS' && desc != 'SYNCEDLYRICS') {
    return null;
  }
  return _decodeId3StringBytes(Uint8List.sublistView(frame, valueStart), encoding, legacyDecoder: legacyDecoder);
}

int _skipId3EncodedString(Uint8List frame, int start, int encoding) {
  var cursor = start;
  if (encoding == 1 || encoding == 2) {
    while (cursor + 1 < frame.length) {
      if (frame[cursor] == 0 && frame[cursor + 1] == 0) {
        return cursor + 2;
      }
      cursor += 2;
    }
    return frame.length;
  }
  while (cursor < frame.length && frame[cursor] != 0) {
    cursor++;
  }
  return cursor < frame.length ? cursor + 1 : frame.length;
}

String _decodeId3StringBytes(
  Uint8List bytes,
  int encoding, {
  LegacyCodePageDecoder? legacyDecoder,
  bool preserveNullSeparator = false,
}) {
  if (bytes.isEmpty) return '';
  // 去掉尾部零填充字节，防止解码结果残留空字符。
  var end = bytes.length;
  if (encoding == 1 || encoding == 2) {
    while (end >= 2 && bytes[end - 1] == 0 && bytes[end - 2] == 0) {
      end -= 2;
    }
    final slice = Uint8List.sublistView(bytes, 0, end);
    return _decodeUtf16Bytes(slice, defaultBigEndian: encoding == 2, preserveNullSeparator: preserveNullSeparator);
  }
  while (end > 0 && bytes[end - 1] == 0) {
    end--;
  }
  final slice = Uint8List.sublistView(bytes, 0, end);
  if (encoding == 3) {
    return utf8.decode(slice, allowMalformed: true);
  }
  // 编码 0（标称 ISO-8859-1）在实际动漫曲库中常存放 GBK / Shift-JIS / UTF-8，交由多字节探测解码器兼容还原。
  return MultibyteTextDecoder.decodeBytes(slice, legacyDecoder: legacyDecoder);
}

String _decodeUtf16Bytes(Uint8List bytes, {required bool defaultBigEndian, bool preserveNullSeparator = false}) {
  if (bytes.length < 2) return '';
  var offset = 0;
  var bigEndian = defaultBigEndian;
  if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
    bigEndian = false;
    offset = 2;
  } else if (bytes[0] == 0xFE && bytes[1] == 0xFF) {
    bigEndian = true;
    offset = 2;
  }
  final codeUnits = <int>[];
  for (var i = offset; i + 1 < bytes.length; i += 2) {
    final unit = bigEndian ? ((bytes[i] << 8) | bytes[i + 1]) : (bytes[i] | (bytes[i + 1] << 8));
    if (unit == 0 && !preserveNullSeparator) continue;
    codeUnits.add(unit);
  }
  return String.fromCharCodes(codeUnits);
}
