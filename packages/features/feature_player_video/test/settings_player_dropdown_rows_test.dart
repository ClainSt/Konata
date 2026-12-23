import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'support/video_test_harness.dart';

void _viewport(WidgetTester tester, TargetPlatform platform, Size size, double scale) {
  debugDefaultTargetPlatformOverride = platform;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(tester.view.reset);
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

void main() {
  for (final (platform, target, size, scale) in const [
    (KonataPlatform.androidPhone, TargetPlatform.android, Size(320, 720), 1.5),
    (KonataPlatform.androidTablet, TargetPlatform.android, Size(1024, 700), 1.0),
    (KonataPlatform.windows, TargetPlatform.windows, Size(1100, 780), 1.0),
  ]) {
    testWidgets('画质和音频下拉各与标题同排并靠右 $platform', (tester) async {
      _viewport(tester, target, size, scale);
      final harness = await VideoTestHarness.create(platform: platform);
      addTearDown(harness.dispose);
      final shaders = ShaderDiscoveryService(
        storageRoot: harness.storageRoot,
        preferencesStore: harness.preferencesStore,
      );
      addTearDown(shaders.dispose);
      await tester.pumpWidget(
        wrapVideoTestApp(
          dependencies: harness.buildDependencies(pickShaderFiles: () async => []),
          child: SingleChildScrollView(child: SettingsPlayersPanel(shaderDiscoveryService: shaders)),
        ),
      );
      await tester.pumpAndSettle();
      final card = find.ancestor(of: find.text('播放设置'), matching: find.byType(KonataSurfaceCard)).first;
      final lines = find.descendant(of: card, matching: find.byType(KonataSettingsDivider));
      expect(lines, findsNWidgets(platform == KonataPlatform.windows ? 8 : 7));
      for (final key in ['showOpeningSkip', 'showEndingSkip', 'autoCloudSubset']) {
        final control = find.byKey(ValueKey('settings_$key'));
        await tester.ensureVisible(control);
        await tester.pumpAndSettle();
        await tester.tap(control);
        await tester.pumpAndSettle();
      }
      final prefs = harness.preferencesStore.read();
      expect(prefs.showOpeningSkip, isFalse);
      expect(prefs.showEndingSkip, isFalse);
      expect(prefs.autoCloudSubset, isTrue);
      for (final line in tester.widgetList<KonataSettingsDivider>(lines)) {
        expect(line.indent, 0);
      }
      for (final (label, control) in [
        ('画质档位', find.byType(KonataDropdown<VideoQualityPreset>)),
        ('音频输出模式', find.byKey(const ValueKey('video_audio_route_mode'))),
      ]) {
        final title = find.text(label);
        await tester.ensureVisible(title);
        await tester.pumpAndSettle();
        final textBox = tester.getRect(title);
        final dropBox = tester.getRect(control);
        final row = find.ancestor(of: title, matching: find.byType(Row)).first;
        expect(dropBox.center.dy, closeTo(textBox.center.dy, 1));
        expect(dropBox.left, greaterThan(textBox.left));
        expect(dropBox.right, closeTo(tester.getRect(row).right, 1));
        expect(tester.widget<Text>(title).maxLines, 1);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
