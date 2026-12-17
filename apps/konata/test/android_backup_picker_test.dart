import 'package:android_file_picker/android_file_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const adapter = HostFilePickerAdapter();
  late MethodCall request;
  const name = 'konata_backup_20261217_0806.konata';
  const path = '/data/user/0/com.anime.konata/cache/$name';

  setUp(() {
    final original = FilePickerPlatform.instance;
    final picker = FilePickerAndroid();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    FilePickerPlatform.instance = picker;
    messenger.setMockMethodCallHandler(picker.methodChannel, (call) async {
      request = call;
      if (defaultTargetPlatform == TargetPlatform.windows) return null;
      return [
        <String, Object>{'name': name, 'path': path, 'size': 10810000},
      ];
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(picker.methodChannel, null);
      FilePickerPlatform.instance = original;
      debugDefaultTargetPlatformOverride = null;
    });
  });

  test('Android 恢复单选任意文档，保留自定义后缀备份的可读副本', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final selected = await adapter.pickBackupFile();
    expect(request.method, 'any');
    final args = request.arguments as Map<Object?, Object?>;
    expect(args['allowedExtensions'], isNull);
    expect(args['allowMultipleSelection'], isFalse);
    expect(args['androidSafOptions'], containsPair('copyToCache', true));
    expect(selected, Uri.file(path).toFilePath());
  });

  test('桌面恢复仍传递备份后缀，取消选择不会返回路径', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(await adapter.pickBackupFile(), isNull);
    expect(request.method, 'custom');
    expect(request.arguments, containsPair('allowedExtensions', ['konata', 'json']));
  });
}
