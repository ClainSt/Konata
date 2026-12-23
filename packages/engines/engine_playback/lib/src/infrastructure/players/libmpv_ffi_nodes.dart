part of 'libmpv_ffi.dart';

extension _FfiLibMpvClientNodes on FfiLibMpvClient {
  T? _withNodeProperty<T>(String name, T Function(_MpvNodeNative node) reader) {
    return using((arena) {
      final nodePtr = arena<_MpvNodeNative>();
      final rc = _mpvGetProperty(_handle, name.toNativeUtf8(allocator: arena), MpvFormat.node, nodePtr.cast<Void>());
      if (rc < 0) return null;
      try {
        return reader(nodePtr.ref);
      } finally {
        _mpvFreeNodeContents(nodePtr);
      }
    });
  }

  Map<String, Object?>? _readNodeMapFields(_MpvNodeNative node) {
    if (node.format != MpvFormat.nodeMap || node.u.list == nullptr) {
      return null;
    }
    final list = node.u.list.ref;
    final out = <String, Object?>{};
    for (var i = 0; i < list.num; i++) {
      final keyPtr = list.keys[i];
      if (keyPtr == nullptr) continue;
      final key = _safeReadUtf8(keyPtr);
      out[key] = _readPrimitiveNodeValue(list.values[i], filename: key == 'external-filename');
    }
    return out;
  }

  Object? _readPrimitiveNodeValue(_MpvNodeNative node, {required bool filename}) {
    switch (node.format) {
      case MpvFormat.string:
      case MpvFormat.osdString:
        final value = node.u.string;
        if (value == nullptr) return '';
        // 内存字幕的伪路径可能包含整份 ASS 和内嵌字库，轨道合并只需要协议前缀。
        if (filename) {
          const prefix = 'memory://';
          final bytes = value.cast<Uint8>();
          var i = 0;
          while (i < prefix.length && bytes[i] == prefix.codeUnitAt(i)) {
            i++;
          }
          if (i == prefix.length) return prefix;
        }
        return _safeReadUtf8(value);
      case MpvFormat.flag:
        return node.u.flag != 0;
      case MpvFormat.int64:
        return node.u.int64;
      case MpvFormat.double_:
        return node.u.double_;
      case MpvFormat.byteArray:
        if (node.u.ba == nullptr) return null;
        final ba = node.u.ba.ref;
        if (ba.data == nullptr || ba.size <= 0) return Uint8List(0);
        return Uint8List.fromList(ba.data.asTypedList(ba.size));
      default:
        return null;
    }
  }
}

String _safeReadUtf8(Pointer<Utf8> ptr) {
  if (ptr == nullptr) return '';
  try {
    return ptr.toDartString();
  } catch (_) {
    final bytes = ptr.cast<Uint8>();
    final buf = <int>[];
    var i = 0;
    while (i < 65536) {
      final b = bytes[i];
      if (b == 0) break;
      buf.add(b);
      i++;
    }
    return String.fromCharCodes(buf);
  }
}

String _asString(Object? value) => value is String ? value : '';
bool _asBool(Object? value) => value is bool ? value : false;
int? _asInt(Object? value) => value is int ? value : (value is double ? value.round() : null);
double? _asDouble(Object? value) => value is double ? value : (value is int ? value.toDouble() : null);
