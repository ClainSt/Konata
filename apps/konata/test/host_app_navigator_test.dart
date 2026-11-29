import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  testWidgets('宿主导航未启用功能时不入栈，设置深链及返回保持语义', (tester) async {
    final key = GlobalKey<NavigatorState>();
    final calls = <String>[];
    final host = HostAppNavigator(
      navigatorKey: key,
      hasDetailFeature: false,
      hasVideoFeature: false,
      hasAudioFeature: false,
      onSwitchNavSection: (id) => calls.add('section:$id'),
      onOpenSettingsSection: (id) => calls.add('settings:$id'),
      onVideoStageVisibilityChanged: (visible) => calls.add('video:$visible'),
      onAudioStageVisibilityChanged: (visible) => calls.add('audio:$visible'),
      onShowMessage: calls.add,
    );
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xff000000),
        navigatorKey: key,
        builder: (_, child) => child!,
        onGenerateRoute: (_) =>
            CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink()),
      ),
    );
    await tester.pumpAndSettle();
    const work = WorkId.trusted('nav-fixture');
    await host.openWorkDetail(work);
    await host.openVideoPlayer(workId: work);
    await host.openAudioPlayer(workId: work);
    await host.expandActiveAudioStage();
    expect(key.currentState!.canPop(), isFalse);
    expect(calls, ['作品详情功能未启用', '视频播放功能未启用', '音频播放功能未启用', '音频播放功能未启用']);
    unawaited(
      key.currentState!.push<void>(
        CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink()),
      ),
    );
    await tester.pumpAndSettle();
    expect(key.currentState!.canPop(), isTrue);
    await host.openSettings(sectionId: 'backup');
    await tester.pumpAndSettle();
    expect(calls.sublist(4), ['settings:backup', 'section:settings']);
    expect(key.currentState!.canPop(), isFalse);
    expect(await host.pop(), isFalse);
    unawaited(
      key.currentState!.push<void>(
        CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink()),
      ),
    );
    await tester.pumpAndSettle();
    expect(await host.pop(), isTrue);
    await tester.pumpAndSettle();
    expect(key.currentState!.canPop(), isFalse);
  });
}
