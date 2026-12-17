import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:test/test.dart';

import '../support/playback_test_fixtures.dart';

const _source =
    '[Script Info]\r\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize\nStyle: OP,Source,36\r\n'
    '[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n'
    r'Dialogue: 0,0:00:01.00,0:00:03.00,OP,,0,0,0,,{\an8}为了泪\N涙の理由{\p1}m 0 0 l 2 5{\p0}'
    '\n';

String _subset(String text, String coverage) {
  final font = PlaybackTestFixtures.generateMinimalDualGlyphTtf(familyName: 'F0ED1A02', extraHan: coverage);
  return text
      .replaceFirst('OP,Source', 'OP,F0ED1A02')
      .replaceFirst(
        '[Events]',
        '\r[fOnTs]\nfontname:F0ED1A02_0_400_0.ttf\n${AssUueFontDecoder.encode(font)}\n\n[Events]',
      );
}

/// 只拒绝新轨，仍可重新选择原有字幕。两个写入通道都必须失败才算选轨异常。
class _SubtitleClient extends FakeLibMpvClient {
  int? onlyAllowedSid;

  @override
  int setPropertyInt64(String name, int value) {
    if (name == 'sid' && onlyAllowedSid != null && value != onlyAllowedSid) return MpvError.propertyUnavailable;
    final result = super.setPropertyInt64(name, value);
    if (name == 'sid' && result >= 0) stringProps[name] = '$value';
    return result;
  }

  @override
  int setPropertyString(String name, String value) {
    if (name == 'sid' && onlyAllowedSid != null && value != 'no' && value != '$onlyAllowedSid') {
      return MpvError.propertyUnavailable;
    }
    return super.setPropertyString(name, value);
  }
}

void main() {
  test('字符映射不能借用其他子表、非万国码项或越界字形编号', () {
    final data = PlaybackTestFixtures.generateMinimalDualGlyphTtf();
    final directory = Uint8List.sublistView(data, 12);
    final count = ByteData.sublistView(data).getUint16(4);
    final record = AssUueFontDecoder.findTableRecord(directory, count, 'cmap')!;
    final map = Uint8List.sublistView(data, record.offset, record.offset + record.length);
    final code = '中'.codeUnitAt(0);
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code, glyphCount: 3), isTrue);
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code, glyphCount: 2), isFalse);
    final header = ByteData.sublistView(map);
    header.setUint16(6, 0);
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code), isFalse);
    header
      ..setUint16(6, 1)
      ..setUint16(14, 14);
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code), isFalse);
  });

  test('扩展汉字拒绝空字形、越界字形和残缺的字符分组', () {
    const code = 0x20000;
    final table = ByteData(40)
      ..setUint16(2, 1)
      ..setUint16(4, 3)
      ..setUint16(6, 10)
      ..setUint32(8, 12)
      ..setUint16(12, 12)
      ..setUint32(16, 28)
      ..setUint32(24, 1)
      ..setUint32(28, code)
      ..setUint32(32, code)
      ..setUint32(36, 2);
    final map = table.buffer.asUint8List();
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code, glyphCount: 3), isTrue);
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code, glyphCount: 2), isFalse);
    table.setUint32(36, 0);
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code), isFalse);
    table
      ..setUint32(36, 2)
      ..setUint32(24, 2);
    expect(AssUueFontDecoder.cmapTableContainsCodePoint(map, code), isFalse);
  });

  late _SubtitleClient client;
  late SubtitleMemoryEngine engine;
  late Directory folder;
  late File source;
  late List<String> sent, ingested;
  late Future<String?> Function(String) response;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('konata_subtitle_modes_');
    source = File('${folder.path}/ep.ass')..writeAsStringSync(_source);
    sent = [];
    ingested = [];
    response = (text) async => _subset(text, '爲了淚涙理由');
    client = _SubtitleClient()..initialize();
    engine = SubtitleMemoryEngine(
      clientSupplier: () => client,
      cloudSubsetTransform: (input) async {
        sent.add(input);
        return response(input);
      },
      onAssContentPrepared: (text) async => ingested.add(text),
    );
  });
  tearDown(() async {
    engine.dispose();
    await client.dispose();
    folder.deleteSync(recursive: true);
  });

  Future<SubtitleMemoryApplyResult> switchMode({bool Function()? valid}) => engine.applyIntent(
    AuthoritativeSubtitleIntent(
      primary: SubtitleSlotRequest.memory(
        localFilePath: source.path,
        enableCloudSubset: true,
        requireCloudSubset: true,
        openCcMode: SubtitleOpenCcMode.toTraditional,
        timelineTransform: const SubtitleTimelineTransform(offsetSeconds: 2),
      ),
      canCommit: valid,
    ),
  );

  test('转换后的原始时间轴用于请求，挂载时才调轴，日文、绘图与原文件保持不变', () async {
    final result = await switchMode();
    final converted = _source.replaceFirst('为了泪', '爲了淚');
    expect(sent.single, converted);
    expect(result.applied, isTrue);
    expect(result.cloudSubsetApplied, isTrue);
    expect(ingested.single, _subset(converted, '爲了淚涙理由'));
    final mounted = client.commands.singleWhere((e) => e.first == 'sub-add')[1];
    expect(mounted, contains('0:00:03.00,0:00:05.00'));
    expect(mounted, contains(r'爲了淚\N涙の理由{\p1}m 0 0 l 2 5{\p0}'));
    expect(source.readAsStringSync(), _source);
  });

  for (final failFonts in [false, true]) {
    test('新子集${failFonts ? '字库绑定' : '选轨写入'}失败时恢复旧轨和旧字库，下次切换仍可成功', () async {
      response = (input) async => _subset(input, '为了泪爲淚涙理由');
      String? currentDir;
      var refuseFonts = false;
      Future<SubtitleMemoryApplyResult> select(SubtitleOpenCcMode mode) => engine.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(
            localFilePath: source.path,
            fileName: 'ep.ass',
            displayTitle: 'ep.ass',
            enableCloudSubset: true,
            requireCloudSubset: true,
            openCcMode: mode,
          ),
          forceRebindPrimaryDecoder: true,
          beforeSelectPrimary: (id) {
            currentDir = id == null ? null : 'dir-$id';
            if (refuseFonts) {
              refuseFonts = false;
              throw StateError('模拟播放器拒绝字库');
            }
            if (id != null) engine.registerCloudSubsetFontsDir(id, currentDir!);
          },
        ),
      );
      final original = (await select(SubtitleOpenCcMode.none)).primaryTrackId!;
      refuseFonts = failFonts;
      if (!failFonts) client.onlyAllowedSid = original;
      final failure = await select(SubtitleOpenCcMode.toTraditional);
      expect(failure.applied, isFalse);
      expect(failure.staleAborted, isFalse);
      expect(client.getPropertyString('sid'), '$original');
      expect(client.tracks.single.id, original);
      expect(currentDir, 'dir-$original');
      expect(engine.lookupCloudSubsetTrackIdForSourcePath(source.path), original);
      expect(engine.cloudSubsetTrackIdsSnapshot, {original});
      expect(engine.mountedMemoryTrackCount, 1);
      client.onlyAllowedSid = null;
      final retry = await select(SubtitleOpenCcMode.toTraditional);
      expect(retry.applied, isTrue);
      expect(client.tracks.single.id, retry.primaryTrackId);
      expect(client.tracks.single.externalFilename, contains('爲了淚'));
      expect(engine.cloudSubsetTrackIdsSnapshot, {retry.primaryTrackId});
    });
  }

  test('旧字体回包漏字时语义校验拒绝写缓存，引擎也不替换有效轨或写入延迟', () async {
    final current = await engine.applyIntent(
      AuthoritativeSubtitleIntent(primary: SubtitleSlotRequest.memory(localFilePath: source.path)),
    );
    final writes = client.propWrites.length;
    final commands = client.commands.length;
    response = (input) async => _subset(input, '为了泪涙理由');
    final result = await switchMode();
    final verification = AssSemanticVerifier.verify(
      originalAss: sent.single,
      subsettedAss: await response(sent.single) ?? '',
    );
    expect(verification.isValid, isFalse);
    expect(verification.failureReason, SubtitleContentProcessor.missingGlyphs);
    expect(result.applied, isFalse);
    expect(result.primaryOpenCcSkipReason, SubtitleContentProcessor.missingGlyphs);
    expect(ingested, isEmpty);
    expect(client.commands, hasLength(commands));
    expect(client.propWrites, hasLength(writes));
    expect(client.tracks.single.id, current.primaryTrackId);
  });

  test('回车分隔的内嵌字体不会被上传，小文件与后台大文件都拦截缺字', () async {
    final embedded = _subset(_source, '为了泪涙理由');
    expect(AssUueFontDecoder.extractEmbeddedFonts(embedded), hasLength(1));
    for (final suffix in ['', ';${'x' * 70000}']) {
      source.writeAsStringSync('$embedded$suffix');
      final result = await switchMode();
      expect(result.applied, isFalse);
      expect(result.primaryOpenCcSkipReason, SubtitleContentProcessor.missingGlyphs);
      final local = SubtitleMemoryEngine(clientSupplier: () => client);
      final localResult = await local.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(localFilePath: source.path, openCcMode: SubtitleOpenCcMode.toTraditional),
        ),
      );
      expect(localResult.primaryOpenCcSkipReason, SubtitleContentProcessor.missingGlyphs);
      expect(localResult.applied, isFalse);
      local.dispose();
    }
    expect(sent, isEmpty);
    expect(client.commands, isEmpty);
    expect(ingested, isEmpty);
  });

  test('缓存只查记住的转换正文，损坏或漏字时回到原轨且不上传', () async {
    final memory = CloudSubsetTrackMemory()
      ..select(source.path, mode: SubtitleOpenCcMode.toTraditional)
      ..select(null);
    expect(memory.selected(source.path), isFalse);
    final inputs = <String>[];
    final result = await engine.mountDiscoveredExternalSubtitles(
      textSubtitlePaths: [source.path],
      trackMemory: const CrossEpisodeTrackMemory(),
      trackPreferences: const TrackPreferences(),
      cachedSubsetMode: memory.modeFor,
      readCachedSubset: (path, text) async {
        inputs.add(text);
        return (content: _subset(text, '为了泪涙理由'), fontsDir: null, selected: true, isValid: () => true);
      },
    );
    expect(inputs.single, _source.replaceFirst('为了泪', '爲了淚'));
    expect(client.tracks, hasLength(1));
    expect(result.primaryTrackId, engine.lookupOriginalTrackIdForSourcePath(source.path));
    expect(engine.cloudSubsetTrackIdsSnapshot, isEmpty);
    expect(sent, isEmpty);
  });

  test('旧意图在源读取期间失效不再发请求，响应期间失效不提取字体', () async {
    final bytes = Completer<Uint8List>();
    final pending = engine.applyIntent(
      AuthoritativeSubtitleIntent(
        primary: SubtitleSlotRequest.memory(loadBytes: () => bytes.future, fileName: 'ep.ass', enableCloudSubset: true),
      ),
    );
    engine.invalidatePendingIntents();
    bytes.complete(utf8.encode(_source));
    expect((await pending).staleAborted, isTrue);
    expect(sent, isEmpty);
    var valid = true;
    response = (text) async {
      valid = false;
      return _subset(text, '爲了淚涙理由');
    };
    expect((await switchMode(valid: () => valid)).staleAborted, isTrue);
    expect(ingested, isEmpty);
    expect(client.commands, isEmpty);
  });
}
