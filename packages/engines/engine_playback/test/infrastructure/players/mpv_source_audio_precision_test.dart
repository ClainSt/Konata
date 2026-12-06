import 'package:engine_playback/src/infrastructure/players/libmpv_ffi.dart';
import 'package:engine_playback/src/infrastructure/players/mpv_source_audio_precision.dart';
import 'package:test/test.dart';

List<SourceAudioWireField> _wire({
  required int bits,
  int entry = 11,
  int track = 1,
  int generation = 1,
}) => [
  (key: 'schema', format: 4, value: 1),
  (key: 'sourceBits', format: 4, value: bits),
  (key: 'provenance', format: 1, value: 'flac-streaminfo'),
  (key: 'actualSelectedTrackId', format: 4, value: track),
  (key: 'actualPlaylistEntryId', format: 4, value: entry),
  (key: 'loadGeneration', format: 4, value: generation),
];

SourceAudioPrecisionOwner _fresh() =>
    SourceAudioPrecisionOwner(freshAndObserved: true);

int _replace(SourceAudioPrecisionOwner owner, int epoch, int entry) =>
    owner.replace(epoch, () => (status: 0, entryId: entry));

void _loaded(
  SourceAudioPrecisionOwner owner, {
  required int bits,
  int entry = 11,
  int track = 1,
  int generation = 1,
}) {
  owner.onLoaded(
    () => (
      selectedTrackId: track,
      fields: _wire(
        bits: bits,
        entry: entry,
        track: track,
        generation: generation,
      ),
    ),
  );
}

void main() {
  group('源位深只读原生队列合同', () {
    test('同一核按真实选轨和装载代次交替报告十六位、二十四位', () {
      final owner = _fresh();
      expect(_replace(owner, 17, 11), 0);
      owner.onStart(11);
      _loaded(owner, bits: 16);
      expect(owner.current, isNull);
      owner.onQueueEmpty();
      expect(
        owner.current,
        (
          physicalEpoch: 17,
          playlistEntryId: 11,
          selectedTrackId: 1,
          loadGeneration: 1,
          sourceBits: 16,
        ),
      );
      expect(_replace(owner, 18, 12), 0);
      expect(owner.current, isNull);
      owner.onEnd(11);
      owner.onStart(12);
      _loaded(owner, bits: 24, entry: 12, track: 3, generation: 2);
      owner.onQueueEmpty();
      expect(
        owner.current,
        (
          physicalEpoch: 18,
          playlistEntryId: 12,
          selectedTrackId: 3,
          loadGeneration: 2,
          sourceBits: 24,
        ),
      );
      owner.onEnd(12);
      expect(owner.current, isNull);
    });

    test('无属性的旧库或未知格式不阻塞装载且不继承旧值', () {
      final owner = _fresh();
      _replace(owner, 1, 11);
      owner.onStart(11);
      _loaded(owner, bits: 24);
      owner.onQueueEmpty();
      expect(owner.current?.sourceBits, 24);

      _replace(owner, 2, 12);
      owner.onEnd(11);
      owner.onStart(12);
      var reads = 0;
      owner.onLoaded(() {
        reads++;
        return (selectedTrackId: 1, fields: null);
      });
      owner.onQueueEmpty();
      expect(reads, 1);
      expect(owner.current, isNull);
    });

    test('命令乱序回执后的旧到达和同编号不可区分时不猜', () {
      final owner = _fresh();
      _replace(owner, 1, 11);
      _replace(owner, 2, 11);
      owner.onStart(11);
      owner.onLoaded(() => throw StateError('不应读取未确认的装载'));
      owner.onQueueEmpty();
      expect(owner.current, isNull);
    });

    test('本次装载失败不会重发并停止原值发布', () {
      final owner = _fresh();
      _replace(owner, 1, 11);
      owner.onStart(11);
      _loaded(owner, bits: 16);
      owner.onQueueEmpty();
      var issued = 0;
      final result = owner.replace(2, () {
        expect(owner.current, isNull);
        issued++;
        return (status: -12, entryId: null);
      });
      expect(result, -12);
      expect(issued, 1);
      expect(owner.current, isNull);
    });

    test('同一真实条目经重新打开后不接收旧的原生代次', () {
      final owner = _fresh();
      _replace(owner, 1, 11);
      owner.onStart(11);
      _loaded(owner, bits: 16);
      owner.onQueueEmpty();
      owner.onEnd(11);

      _replace(owner, 2, 11);
      owner.onStart(11);
      _loaded(owner, bits: 16, generation: 1);
      owner.onQueueEmpty();
      expect(owner.current, isNull);
    });

    test('选中编号不一致时丢弃原始节点', () {
      final owner = _fresh();
      _replace(owner, 1, 11);
      owner.onStart(11);
      owner.onLoaded(
        () => (selectedTrackId: 9, fields: _wire(bits: 16)),
      );
      owner.onQueueEmpty();
      expect(owner.current, isNull);
    });

    test('同批队列溢出撤销候选，后续该核不重新信任', () {
      final owner = _fresh();
      _replace(owner, 1, 11);
      owner.onStart(11);
      _loaded(owner, bits: 16);
      expect(owner.current, isNull);
      owner.invalidateCore();
      owner.onQueueEmpty();
      expect(owner.current, isNull);
      _replace(owner, 2, 12);
      owner.onStart(12);
      owner.onLoaded(() => throw StateError('溢出后不应读取'));
      owner.onQueueEmpty();
      expect(owner.current, isNull);
    });

    test('换轨在队尾之前或已经发布后都会撤销而不复活', () {
      for (final afterQueue in [false, true]) {
        final owner = _fresh();
        _replace(owner, 1, 11);
        owner.onStart(11);
        _loaded(owner, bits: 24);
        if (afterQueue) owner.onQueueEmpty();
        owner.onSelectedTrack(2);
        owner.onSelectedTrack(1);
        owner.onQueueEmpty();
        expect(owner.current, isNull);
      }
    });

    test('无 opt-in、无主命令或队列自动开始时不触属性', () {
      final disabled = SourceAudioPrecisionOwner(freshAndObserved: false);
      _replace(disabled, 1, 11);
      disabled.onStart(11);
      disabled.onLoaded(() => throw StateError('无法证明新核'));
      disabled.onQueueEmpty();
      expect(disabled.current, isNull);
      final owner = _fresh();
      owner.onStart(11);
      owner.onLoaded(() => throw StateError('不应查询自动装载'));
      owner.onQueueEmpty();
      expect(owner.current, isNull);
    });

    test('严格拒绝重复、缺键、额外键、错类型、伪来源和越界', () {
      final cases = <List<SourceAudioWireField>>[
        _wire(bits: 16)..removeLast(),
        _wire(bits: 16)..add((key: 'extra', format: 4, value: 1)),
        _wire(bits: 16)..[5] = (key: 'schema', format: 4, value: 1),
        _wire(bits: 16)..[1] = (key: 'sourceBits', format: 1, value: '16'),
        _wire(bits: 16)..[1] = (key: 'sourceBits', format: 5, value: 16),
        _wire(bits: 16)..[2] = (key: 'provenance', format: 1, value: 's32'),
        _wire(bits: 16)..[0] = (key: 'schema', format: 4, value: 2),
        _wire(bits: 3),
        _wire(bits: 33),
        _wire(bits: 16, entry: 0),
        _wire(bits: 16, track: -1),
        _wire(bits: 16, generation: 0),
      ];
      for (final fields in cases) {
        expect(parseSourceAudioWireFields(fields), isNull);
      }
      expect(parseSourceAudioWireFields(_wire(bits: 4))?.sourceBits, 4);
      expect(parseSourceAudioWireFields(_wire(bits: 32))?.sourceBits, 32);
    });
  });

  group('FFI 原生事件与命令返回节点合同', () {
    test('常量对齐原生 libmpv ABI 与私有属性名', () {
      expect(MpvEventId.commandReply, 5);
      expect(MpvEventId.queueOverflow, 24);
      expect(
        FfiLibMpvClient.konataSourceAudioSpecProperty,
        'konata-source-audio-spec-v1',
      );
      expect(const MpvQueueOverflowEvent(), isA<MpvClientEvent>());
    });

    test('playlist_entry_id 节点提取严格校验唯一正 int64', () {
      expect(
        FfiLibMpvClient.extractPlaylistEntryIdFromWireFields([
          (key: 'playlist_entry_id', format: MpvFormat.int64, value: 42),
        ]),
        42,
      );
      expect(
        FfiLibMpvClient.extractPlaylistEntryIdFromWireFields([
          (key: 'playlist_entry_id', format: MpvFormat.int64, value: 0),
        ]),
        isNull,
      );
      expect(
        FfiLibMpvClient.extractPlaylistEntryIdFromWireFields([
          (key: 'playlist_entry_id', format: MpvFormat.string, value: '42'),
        ]),
        isNull,
      );
      expect(
        FfiLibMpvClient.extractPlaylistEntryIdFromWireFields([
          (key: 'playlist_entry_id', format: MpvFormat.int64, value: 11),
          (key: 'playlist_entry_id', format: MpvFormat.int64, value: 12),
        ]),
        isNull,
      );
    });
  });
}
