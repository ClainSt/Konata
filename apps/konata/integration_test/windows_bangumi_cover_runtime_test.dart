import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

const _subject = 1606;
const _work = WorkId.trusted('windows-public-bangumi-cover');
const _boundary = ValueKey('bangumi_cover_capture');

/// 匿名独立核对公开条目，仅取参照地址，不把参照内容注入应用或图片缓存。
Future<Uri> _publicCover(Map<String, Object?> report) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12)
    ..userAgent = 'ClainSt/Konata (+https://github.com/ClainSt/Konata)';
  try {
    final request = await client.getUrl(
      Uri.https('api.bgm.tv', '/v0/subjects/$_subject'),
    );
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close().timeout(const Duration(seconds: 18));
    report['reference_api_status'] = response.statusCode;
    expect(response.statusCode, HttpStatus.ok, reason: '匿名条目接口未成功');
    final bytes = <int>[];
    await for (final part in response.timeout(const Duration(seconds: 10))) {
      if (bytes.length + part.length > 1024 * 1024) {
        throw const FormatException('条目响应超出上限');
      }
      bytes.addAll(part);
    }
    final item = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    expect(item['id'], _subject);
    final images = item['images'] as Map<String, Object?>;
    final cover = ['large', 'common', 'medium']
        .map((key) => images[key])
        .whereType<String>()
        .map(Uri.tryParse)
        .whereType<Uri>()
        .firstWhere((u) => u.scheme == 'https');
    expect(cover.host, anyOf('lain.bgm.tv', 'lain.bangumi.tv', 'lain.chii.in'));
    expect(cover.userInfo, isEmpty);
    expect(cover.hasQuery, isFalse);
    expect(cover.path, contains('/pic/cover/'));
    report['reference_cover'] = cover.toString();
    return cover;
  } finally {
    client.close(force: true);
  }
}

/// 将图片服务的独立诊断与正式组件自身的结果分列，不替代正式组件成功判据。
Future<void> _explainCdnFailure(Uri cover, Map<String, Object?> report) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final request = await client.headUrl(cover);
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 10));
    report['diagnostic_cdn_head_status'] = response.statusCode;
    report['diagnostic_cdn_content_type'] =
        response.headers.contentType?.mimeType;
  } catch (error) {
    report['diagnostic_cdn_error_type'] = error.runtimeType.toString();
  } finally {
    client.close(force: true);
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    '真实 Windows 编辑封面显示匿名 Bangumi 公网候选',
    (tester) async {
      expect(Platform.isWindows, isTrue);
      const capture = String.fromEnvironment('KONATA_BANGUMI_COVER_CAPTURE');
      expect(capture, isNotEmpty);
      final output = Directory(capture).absolute;
      expect(output.path.toLowerCase(), startsWith('d:'));
      expect(output.existsSync(), isTrue);
      expect(output.listSync(), isEmpty);
      final parent = File(Platform.resolvedExecutable).parent;
      expect(parent.path.toLowerCase(), startsWith('d:'));
      final root = await parent.createTemp('konata-public-cover-');
      final report = <String, Object?>{
        'subject': _subject,
        'platform': 'Windows',
        'metadata_fixture': 'isolated-memory-library-bangumi-id-only',
        'media_fixture': 'live-public-api-and-cover-no-local-image',
        'result': 'failed',
      };
      KonataBootstrapContext? boot;
      Uri? reference;
      var stage = 'public_subject';
      final dialog = find.byType(WorkArtworkPickerDialog);
      Future<void> until(bool Function() ready, String reason) async {
        final timer = Stopwatch()..start();
        while (!ready() && timer.elapsed < const Duration(seconds: 45)) {
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(ready(), isTrue, reason: reason);
      }

      Future<void> tap(Finder target) async {
        await until(() => target.evaluate().length == 1, '未找到操作入口：$target');
        await tester.ensureVisible(target);
        await until(
          () => target.hitTestable().evaluate().length == 1,
          '入口不可触达',
        );
        await tester.tap(target.hitTestable());
        await tester.pump();
      }

      try {
        final cover = await _publicCover(report);
        reference = cover;
        stage = 'host';
        await acrylic.Window.initialize();
        final window = wm.WindowManager.instance.getCurrent()!;
        window.show();
        final ctx = await KonataBootstrapContext.initialize(
          platform: KonataPlatform.windows,
          storageRoot: PortableStorageRootService(overrideRootPath: root.path),
          secureStorage: InMemorySecureStorage(),
          filePicker: const NoopFilePickerPort(),
          backupFilePort: const NoopBackupFilePort(),
          urlOpener: const NoopUrlOpenerPort(),
          hostWindow: WindowsPlaybackWindowAdapter(),
          desktopSurfaceBridge: WindowsD3d11VideoBridge(),
          desktopProfileDelegate: createWindowsMpvProfileDelegate(),
          legacyCodePageDecoder: windowsLegacyCodePageDecoder,
          useInMemoryDatabases: true,
          autoStartDetailWarmupAndBackfill: false,
          autoStartOngoingWorksSync: false,
        );
        boot = ctx;
        ctx.databases.library.works.upsert(
          const WorkRecord(
            id: _work,
            title: '匿名封面实测作品',
            bangumiId: _subject,
            metadataLocked: true,
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: _boundary,
            child: KonataBootstrapApp(
              bootstrap: ctx,
              platformLabel: 'Windows',
              windowHost: WindowsWindowHost(),
            ),
          ),
        );
        final shell = find.byType(KonataAdaptiveShell);
        await until(() => shell.evaluate().length == 1, '主界面未就绪');
        final providers = ProviderScope.containerOf(tester.element(shell));
        unawaited(providers.read(appNavigatorProvider).openWorkDetail(_work));
        await tap(find.byKey(const Key('detail_gear_menu_button')));
        await tap(
          find.descendant(
            of: find.byType(KonataPopoverOptionTile),
            matching: find.text('编辑封面海报'),
          ),
        );
        stage = 'public_candidate';
        await until(() => dialog.evaluate().length == 1, '未进入正式封面选择器');
        final picker = tester.widget<WorkArtworkPickerDialog>(dialog);
        final bundle = picker.controller.bundle!;
        expect(picker.kind, WorkArtworkKind.poster);
        for (final work in [picker.work, bundle.work]) {
          expect(work.id, _work.value);
          expect(work.bangumiId, _subject);
          expect(work.bangumiPosterPath, isNull);
          expect(work.posterPath, isNull);
          expect(work.tmdbId, isNull);
          expect(work.tvdbId, isNull);
        }
        report['controller_subject'] = bundle.work.bangumiId;
        final mirror = Uri.parse(
          KonataNetworkConfig.defaultBangumiBackupImageBase,
        );
        final candidate = find.descendant(
          of: dialog,
          matching: find.byWidgetPredicate((w) {
            if (w is! DetailManagedImage) return false;
            final u = Uri.tryParse(w.url);
            return u != null &&
                (u == cover || u == cover.replace(host: mirror.host));
          }),
        );
        await until(() => candidate.evaluate().length == 1, '未显示与匿名条目一致的候选');
        expect(
          find.descendant(
            of: dialog,
            matching: find.text('Bangumi 官方候选图片 (1)'),
          ),
          findsOneWidget,
        );
        final chosen = Uri.parse(
          tester.widget<DetailManagedImage>(candidate).url,
        );
        reference = chosen;
        report['candidate_url'] = chosen.toString();
        report['candidate_address_kind'] = chosen == cover
            ? 'official-address'
            : 'packaged-public-mirror-address';
        stage = 'cdn_decode_paint';
        await tester.ensureVisible(candidate);
        final decoded = find.descendant(
          of: candidate,
          matching: find.byWidgetPredicate(
            (w) => w is RawImage && w.image != null,
          ),
        );
        await until(() => decoded.evaluate().length == 1, '远程候选未解码为可绘制的图片');
        final image = tester.widget<RawImage>(decoded).image!;
        expect(image.width, greaterThan(1));
        expect(image.height, greaterThan(1));
        final resolution = find.descendant(
          of: dialog,
          matching: find.text('${image.width}×${image.height}'),
        );
        await until(
          () => resolution.evaluate().length == 1,
          '生产回调未显示候选首帧的实际尺寸',
        );
        final rect = tester.getRect(decoded);
        final view = tester.view.physicalSize / tester.view.devicePixelRatio;
        final visible = rect.intersect(Offset.zero & view);
        expect(visible.contains(rect.center), isTrue);
        expect(visible.width, greaterThan(16));
        expect(visible.height, greaterThan(16));
        expect(candidate.hitTestable(), findsOneWidget);
        report['decoded_pixels'] = [image.width, image.height];
        report['visible_logical_size'] = [visible.width, visible.height];
        stage = 'capture';
        final screenshot = await tester
            .renderObject<RenderRepaintBoundary>(find.byKey(_boundary))
            .toImage(pixelRatio: tester.view.devicePixelRatio);
        try {
          final data = (await screenshot.toByteData(
            format: ImageByteFormat.png,
          ))!;
          await File('${output.path}/bangumi-cover.png').writeAsBytes(
            data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
            flush: true,
          );
        } finally {
          screenshot.dispose();
        }
        expect(tester.takeException(), isNull);
        report['result'] = 'passed';
      } catch (error) {
        report['failed_stage'] = stage;
        report['error_type'] = error.runtimeType.toString();
        report['observed_picker_items'] = tester
            .widgetList<DetailManagedImage>(
              find.descendant(
                of: dialog,
                matching: find.byType(DetailManagedImage),
              ),
            )
            .map((widget) {
              final uri = Uri.tryParse(widget.url);
              return uri != null &&
                      uri.scheme == 'https' &&
                      {
                        'lain.bgm.tv',
                        'lain.bgm.lat',
                        'lain.bangumi.tv',
                        'lain.chii.in',
                      }.contains(uri.host) &&
                      uri.path.startsWith('/pic/cover/')
                  ? '${uri.host}${uri.path}'
                  : 'unrecognized-address';
            })
            .toList();
        report['picker_messages'] = tester
            .widgetList<Text>(
              find.descendant(of: dialog, matching: find.byType(Text)),
            )
            .map((t) => t.data ?? '')
            .where(
              (s) =>
                  s.contains('失败') ||
                  s.contains('异常') ||
                  s.contains('不存在') ||
                  s.contains('重试') ||
                  s.contains('暂无') ||
                  s.contains('候选图'),
            )
            .toSet()
            .toList();
        // 空列表既可能是请求失败，也可能没有海报；只在界面已经判失败后核对同一正式服务。
        // 成功结果会复用缓存，失败可能重新请求。此独立诊断不得改变原结果或充当界面证据。
        if (stage == 'public_candidate' &&
            dialog.evaluate().length == 1 &&
            report['controller_subject'] == _subject) {
          final elapsed = Stopwatch()..start();
          final observation = <String, Object?>{
            'kind': 'after-failure-same-service-cache-or-requery',
            'subject_path': '/v0/subjects/1606',
          };
          report['after_failure_subject'] = observation;
          try {
            final scope = ProviderScope.containerOf(tester.element(dialog));
            final item = await scope
                .read(detailBangumiServiceProvider)
                .getSubjectDetail(
                  _subject,
                  priority: RequestPriority.interactive,
                )
                .timeout(const Duration(seconds: 30));
            observation['subject_id'] = item?.id;
            final url = Uri.tryParse(item?.posterUrl ?? '');
            observation['result'] = item == null
                ? 'no-subject'
                : 'subject-returned';
            if (url != null &&
                url.scheme == 'https' &&
                {
                  'lain.bgm.tv',
                  'lain.bgm.lat',
                  'lain.bangumi.tv',
                  'lain.chii.in',
                }.contains(url.host) &&
                url.path.startsWith('/pic/cover/')) {
              observation['public_poster'] = '${url.host}${url.path}';
            }
          } catch (problem) {
            observation['result'] = 'error';
            observation['error_type'] = problem.runtimeType.toString();
            if (problem is StateError) {
              final status = RegExp(
                r'HTTP (\d{3})',
              ).firstMatch(problem.toString());
              if (status != null) observation['http_status'] = status.group(1);
            }
          } finally {
            observation['elapsed_ms'] = elapsed.elapsedMilliseconds;
          }
        }
        if (stage == 'cdn_decode_paint' && reference != null) {
          await _explainCdnFailure(reference, report);
        }
        rethrow;
      } finally {
        try {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await boot?.dispose();
          await root.delete(recursive: true);
        } catch (_) {
          report['result'] = 'failed';
          report['cleanup_failed'] = true;
          rethrow;
        } finally {
          await File(
            '${output.path}/bangumi-cover.json',
          ).writeAsString(jsonEncode(report), flush: true);
          binding.reportData = report;
        }
      }
    },
    skip: !const bool.fromEnvironment('KONATA_LIVE_BANGUMI_COVER'),
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
