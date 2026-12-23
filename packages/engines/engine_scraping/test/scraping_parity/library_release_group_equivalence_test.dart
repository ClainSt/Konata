import 'dart:convert';
import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

void main() {
  test('过滤校验码和技术规格，保留真实联合组名', () {
    for (final tag in [
      for (var n = 1; n <= 9; n++) 'Vol.$n',
      'Disc-02',
      '第3巻',
      'WebRip',
      'WebRip 1080p HEVC-10bit AAC ASS×2',
      'WebRip 1080p HEVC-10bit OPUS',
      'BDRip 1920x1080p x265 HEVC FLAC, AACx2 2.0x3',
      'BDRip x264 DTS-HDMA×2 Chap',
      'UHD HEVC 1920x1080 SDR yuv444p10le FLAC 字幕 rev',
      'MV',
      '简日内嵌',
      'Multi-Subs',
      'Multi Subs',
      'USA BD Menu',
      'Characters Designs',
      '5.1',
      '0D70CDF9',
      '4ac04ff0',
      '1080p',
      'BDRip',
      'HEVC',
      'CHS',
      '1920x1080',
    ]) {
      for (final name in ['动画 01 [$tag].mkv', '[$tag] 动画 01.mkv', '【$tag】动画 01.mkv']) {
        expect(BdripParser.extractGroups(name), isEmpty, reason: name);
        final parsed = BdripParser.parseFileName(name, relativePath: name, folderTitle: '动画');
        expect(parsed.releaseGroup, isNull, reason: name);
        expect(parsed.subtitleGroup, isNull, reason: name);
      }
    }
    expect(BdripParser.extractGroups('[AI-Raws&星空字幕组] 动画 [1080p][0D70CDF9].mkv'), ['AI-Raws', '星空字幕组']);
    expect(BdripParser.extractGroups('动画 [中文字幕][简繁内封].mkv'), isEmpty);
    expect(BdripParser.extractGroups('[AI-Raws] 动画 [1080p][0D70CDF9].mkv'), ['AI-Raws']);
    expect(BdripParser.extractGroups('[中文片名][English Title][01][GB][1080P].mp4'), isEmpty);
    expect(BdripParser.extractGroups('动画.1080p-HDR.mkv'), isEmpty);
    expect(BdripParser.extractGroups('[Vol.1][VCB-Studio] 动画 [WebRip].mkv'), ['VCB-Studio']);
  });

  test('历史命名夹具的压制组按需解析与完整解析一致', () {
    final root =
        jsonDecode(File('test/scraping_parity/fixtures/r7_scrape_benchmark.json').readAsStringSync())
            as Map<String, Object?>;
    final videoExtension = RegExp(r'\.(mkv|mp4|avi|m2ts|ts|webm|mov|wmv)$', caseSensitive: false);
    var count = 0;
    for (final work in (root['works'] as List<Object?>).cast<Map<String, Object?>>()) {
      final path = work['path'] as String;
      final title = path.split('/').last;
      for (final entry in (work['files'] as List<Object?>).cast<List<Object?>>()) {
        final relative = entry[0] as String;
        if (!videoExtension.hasMatch(relative)) continue;
        final name = relative.split(RegExp(r'[/\\]')).last;
        final full = BdripParser.parseFileName(name, relativePath: '$path/$relative', folderTitle: title);
        final fast = BdripParser.parseFileName(
          name,
          relativePath: '$path/$relative',
          folderTitle: title,
          resolveEpisode: false,
          resolveExtraClassification: false,
          resolveTitleAndSeason: false,
        );
        expect(fast.releaseGroup, full.releaseGroup, reason: name);
        expect(fast.subtitleGroup, full.subtitleGroup, reason: name);
        expect(
          BdripParser.extractGroups(name),
          [full.releaseGroup, full.subtitleGroup].whereType<String>(),
          reason: name,
        );
        count++;
      }
    }
    expect(count, greaterThanOrEqualTo(4399));
  });
}
