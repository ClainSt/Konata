import 'dart:convert';

final _jsonFromBytes = utf8.decoder.fuse<Object?>(json.decoder);

/// 在正文大小与解压完整性检查后直接解析字节，避免为整份归档分配中间字符串。
Object? decodeSyncJson(
  List<int> bytes, {
  required Exception invalidJson,
  Exception? invalidEncoding,
  Exception? empty,
}) {
  try {
    return _jsonFromBytes.convert(bytes);
  } on FormatException {
    // 合并解码只报告格式错误。仅在需要区分编码、空白或语法错误时再检查文本。
    if (invalidEncoding != null || empty != null) {
      final String text;
      try {
        text = utf8.decode(bytes);
      } on FormatException {
        throw invalidEncoding ?? invalidJson;
      }
      if (empty != null && text.trim().isEmpty) throw empty;
    }
    throw invalidJson;
  }
}
