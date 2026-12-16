import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  testWidgets('详情连续打开同一作品只进入一次，退出后可立即重开且允许进入拆分出的作品', (tester) async {
    final key = GlobalKey<NavigatorState>();
    final host = HostAppNavigator(navigatorKey: key, onSwitchNavSection: (_) {});
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xff000000),
        navigatorKey: key,
        onGenerateRoute: (_) => CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink()),
      ),
    );
    const work = WorkId.trusted('original');
    final first = host.openWorkDetail(work);
    var secondReturned = false;
    final second = host.openWorkDetail(work).then((_) => secondReturned = true);
    await tester.idle();
    expect(secondReturned, isFalse);
    expect(await host.pop(), isTrue);
    expect(key.currentState!.canPop(), isFalse);
    final reopened = host.openWorkDetail(work);
    final split = host.openWorkDetail(const WorkId.trusted('split'));
    expect(await host.pop(), isTrue);
    expect(await host.pop(), isTrue);
    expect(key.currentState!.canPop(), isFalse);
    await Future.wait<void>([first, second, reopened, split]);
    await tester.pumpAndSettle();
  });

  testWidgets('播放器连点和小窗回弹共享退场，旧返回回调不会关闭下一次打开的舞台', (tester) async {
    final key = GlobalKey<NavigatorState>();
    final events = <String>[];
    final host = HostAppNavigator(
      navigatorKey: key,
      onSwitchNavSection: (_) {},
      onVideoStageVisibilityChanged: (visible) => events.add('video:$visible'),
      onAudioStageVisibilityChanged: (visible) => events.add('audio:$visible'),
    );
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xff000000),
        navigatorKey: key,
        onGenerateRoute: (_) => CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink()),
      ),
    );
    const work = WorkId.trusted('player');
    final first = host.openVideoPlayer(workId: work);
    var exited = false;
    final second = host.openVideoPlayer(workId: work).then((_) => exited = true);
    await tester.idle();
    expect(exited, isFalse);
    expect(events, ['video:true']);
    final closeVideo = host.playerBackAction!;
    closeVideo();
    expect(key.currentState!.canPop(), isFalse);
    final audio = host.openAudioPlayer(workId: work);
    final expansion = host.expandActiveAudioStage();
    await Future.wait<void>([first, second]);
    await tester.idle();
    closeVideo();
    expect(key.currentState!.canPop(), isTrue);
    expect(events, ['video:true', 'video:false', 'audio:true']);
    host.playerBackAction!();
    await Future.wait<void>([audio, expansion]);
    expect(key.currentState!.canPop(), isFalse);
    expect(events, ['video:true', 'video:false', 'audio:true', 'audio:false']);
    await tester.pumpAndSettle();
  });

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
        onGenerateRoute: (_) => CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink()),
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
    unawaited(key.currentState!.push<void>(CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink())));
    await tester.pumpAndSettle();
    expect(key.currentState!.canPop(), isTrue);
    await host.openSettings(sectionId: 'backup');
    await tester.pumpAndSettle();
    expect(calls.sublist(4), ['settings:backup', 'section:settings']);
    expect(key.currentState!.canPop(), isFalse);
    expect(await host.pop(), isFalse);
    unawaited(key.currentState!.push<void>(CupertinoPageRoute<void>(builder: (_) => const SizedBox.shrink())));
    await tester.pumpAndSettle();
    expect(await host.pop(), isTrue);
    await tester.pumpAndSettle();
    expect(key.currentState!.canPop(), isFalse);
  });
}
