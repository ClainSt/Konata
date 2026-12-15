import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';

/// 明确的未找到由调用方单独处理，其余错误在成功缓存之前报告。
T readMetadataJson<T>(KonataHttpResponse response, String operation) {
  if (response.statusCode != 200) {
    throw MetadataResponseError(
      '$operation失败，HTTP ${response.statusCode}',
      statusCode: response.statusCode,
    );
  }
  try {
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    if (data is T) return data;
  } on FormatException {
    // 原始正文可能来自网关错误页，不得进入错误信息。
  }
  throw MetadataResponseError('$operation返回的内容无效');
}

/// 校验接口列表的条目类型，防止损坏的一页被截短并永久记作完整结果。
Iterable<Map<String, Object?>> metadataRows(
  Object? value,
  String operation,
) sync* {
  if (value is! List) throw MetadataResponseError('$operation缺少列表');
  for (final item in value) {
    if (item is! Map<String, Object?>) {
      throw MetadataResponseError('$operation包含无效条目');
    }
    yield item;
  }
}

/// 对远端编号只接受正整数，不能将浮点数截断后绑定到另一条目。
int metadataId(Object? value, String operation) {
  if (value is int && value > 0) return value;
  throw MetadataResponseError('$operation返回了无效编号');
}
