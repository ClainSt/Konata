/// 已核验的低频证据，只包含当前原生会话的标量，不携带媒体数据。
typedef SourceAudioReceipt = ({
  int physicalEpoch,
  int playlistEntryId,
  int selectedTrackId,
  int loadGeneration,
  int sourceBits,
});

typedef SourceAudioWireField = ({String key, int format, Object? value});
typedef SourceAudioReadback = ({
  int? selectedTrackId,
  List<SourceAudioWireField>? fields,
});
typedef SourceAudioLoadReply = ({int status, int? entryId});

typedef _Load = ({int epoch, int entry});

/// 由现有事件泵唯一调用。借用的队列数据必须在下一次取事件之前复制。
final class SourceAudioPrecisionOwner {
  SourceAudioPrecisionOwner({required bool freshAndObserved})
    : _usable = freshAndObserved;

  bool _usable;
  int _generation = 0;
  int? _startedEntry;
  bool _loaded = false;
  _Load? _pending;
  _Load? _matched;
  SourceAudioReceipt? _staged;
  SourceAudioReceipt? _current;

  SourceAudioReceipt? get current => _current;

  /// 先废弃旧值，再执行一次装载。命令状态不被可选证据覆盖。
  int replace(int epoch, SourceAudioLoadReply Function() run) {
    _clearTrack();
    _matched = null;
    if (_pending != null) {
      // 尚未确认的旧命令可能随后进入队列，不能以同编号猜归属。
      invalidateCore();
    }
    final reply = run();
    final entry = reply.entryId;
    if (_usable && reply.status >= 0 && epoch > 0 && entry != null && entry > 0) {
      _pending = (epoch: epoch, entry: entry);
    }
    return reply.status;
  }

  void untrackedLoadOrStop() {
    if (_pending != null) invalidateCore();
    _pending = null;
    _matched = null;
    _clearTrack();
  }

  void invalidateTrack() {
    _clearTrack();
    _matched = null;
  }

  void invalidateCore() {
    _usable = false;
    _pending = null;
    _matched = null;
    _clearTrack();
  }

  void onStart(int? entry) {
    _clearTrack();
    if (!_usable) return;
    if (entry == null ||
        entry <= 0 ||
        _startedEntry != null ||
        _generation == 0x7fffffffffffffff) {
      invalidateCore();
      return;
    }
    _generation++;
    _startedEntry = entry;
    _loaded = false;
    final pending = _pending;
    _pending = null;
    _matched = pending != null && pending.entry == entry ? pending : null;
  }

  void onEnd(int? entry) {
    _clearTrack();
    if (!_usable) return;
    if (entry == null || _startedEntry != entry) {
      invalidateCore();
      return;
    }
    _startedEntry = null;
    _loaded = false;
    _matched = null;
  }

  void onLoaded(SourceAudioReadback Function() read) {
    if (!_usable) return;
    if (_startedEntry == null || _loaded) {
      invalidateCore();
      return;
    }
    _loaded = true;
    final matched = _matched;
    if (matched == null) return;
    final readback = read();
    final fields = readback.fields;
    final selected = readback.selectedTrackId;
    if (!_usable || _matched != matched || fields == null || selected == null) {
      return;
    }
    final spec = parseSourceAudioWireFields(fields);
    if (spec == null ||
        spec.playlistEntryId != matched.entry ||
        spec.selectedTrackId != selected ||
        spec.loadGeneration != _generation) {
      return;
    }
    _staged = (
      physicalEpoch: matched.epoch,
      playlistEntryId: spec.playlistEntryId,
      selectedTrackId: spec.selectedTrackId,
      loadGeneration: spec.loadGeneration,
      sourceBits: spec.sourceBits,
    );
  }

  void onSelectedTrack(int? track) {
    final receipt = _staged ?? _current;
    if (receipt != null && receipt.selectedTrackId != track) {
      invalidateTrack();
    }
  }

  /// 必须看到真实队尾；同批次稍后到达的溢出或切轨可撤销待发布证据。
  void onQueueEmpty() {
    if (!_usable) return;
    final staged = _staged;
    if (staged != null) {
      _current = staged;
      _staged = null;
    }
  }

  void _clearTrack() {
    _staged = null;
    _current = null;
  }
}

typedef SourceAudioWireSpec = ({
  int sourceBits,
  int selectedTrackId,
  int playlistEntryId,
  int loadGeneration,
});

/// 逐条验证原始键和 wire 类型，不能先转成会覆盖重复键的通用字典。
SourceAudioWireSpec? parseSourceAudioWireFields(
  List<SourceAudioWireField> fields,
) {
  if (fields.length != 6) return null;
  const stringFormat = 1;
  const int64Format = 4;
  final values = <String, Object>{};
  for (final field in fields) {
    final key = field.key;
    final value = field.value;
    if (values.containsKey(key)) return null;
    if (key == 'provenance') {
      if (field.format != stringFormat || value != 'flac-streaminfo') {
        return null;
      }
      values[key] = 'flac-streaminfo';
      continue;
    }
    if (!const {
          'schema',
          'sourceBits',
          'actualSelectedTrackId',
          'actualPlaylistEntryId',
          'loadGeneration',
        }.contains(key) ||
        field.format != int64Format ||
        value is! int) {
      return null;
    }
    values[key] = value;
  }
  if (values['schema'] != 1) return null;
  final bits = values['sourceBits']! as int;
  final track = values['actualSelectedTrackId']! as int;
  final entry = values['actualPlaylistEntryId']! as int;
  final generation = values['loadGeneration']! as int;
  if (bits < 4 || bits > 32 || track <= 0 || entry <= 0 || generation <= 0) {
    return null;
  }
  return (
    sourceBits: bits,
    selectedTrackId: track,
    playlistEntryId: entry,
    loadGeneration: generation,
  );
}
