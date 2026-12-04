import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/android_app.dart';
import 'package:konata_contracts/konata_contracts.dart';

void main() {
  testWidgets('竖屏兼容窗口不会把实际平板识别为手机', (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.display.size = const Size(2560, 1600);
    addTearDown(tester.view.reset);
    addTearDown(tester.view.display.reset);
    expect(
      detectAndroidFormFactor([tester.view]),
      KonataPlatform.androidTablet,
    );
    tester.view.display.size = const Size(1080, 2200);
    expect(detectAndroidFormFactor([tester.view]), KonataPlatform.androidPhone);
  });
}
