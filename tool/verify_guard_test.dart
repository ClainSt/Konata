import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'verify.dart';

void main() {
  late Directory root;
  const feature = 'packages/features/feature_a';
  const peer = 'packages/features/feature_b';
  const engine = 'packages/engines/engine_a';
  const domain = '$feature/lib/src/domain/probe.dart';

  void write(String relative, String content) {
    final file = File('${root.path}/$relative');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('konata_guard_test_');
    write(
      'pubspec.yaml',
      'name: guard_fixture\nworkspace:\n'
          '  - $feature\n  - $peer\n  - $engine\n',
    );
    write('$feature/pubspec.yaml', 'name: feature_a\n');
    write('$peer/pubspec.yaml', 'name: feature_b\n');
    write('$engine/pubspec.yaml', 'name: engine_a\n');
    write('$peer/lib/feature_b.dart', 'class Peer {}');
    write('$engine/lib/engine_a.dart', 'class Engine {}');
  });

  tearDown(() => root.deleteSync(recursive: true));

  final forbidden = <String, String>{
    '条件导入':
        "import 'dart:async' if (dart.library.io) 'package:feature_b/feature_b.dart';",
    '条件导出':
        "export 'dart:async' if (dart.library.io) 'package:feature_b/feature_b.dart';",
    '跨包 part': "part '../../../../feature_b/lib/feature_b.dart';",
    '跨包 part of': "part of 'package:feature_b/feature_b.dart';",
    '同一行指令': "library probe; import 'package:feature_b/feature_b.dart';",
    '条件引入框架':
        "import 'dart:async' if (dart.library.io) 'package:flutter_riverpod/flutter_riverpod.dart';",
    '转义 URI': r"import 'package:feature_\u0062/feature_b.dart';",
    '框架变体': "import 'package:hooks_riverpod/hooks_riverpod.dart';",
    '跨包内部路径': "import 'package:engine_a/src/private.dart';",
  };
  for (final entry in forbidden.entries) {
    test('拒绝${entry.key}', () async {
      write(domain, entry.value);
      expect(await runArchitectureGuard(root), 1);
    });
  }

  test('不把块注释及字符串当成指令', () async {
    write(domain, """
/* 模拟块注释中的伪指令
import 'package:feature_b/feature_b.dart'; // 此行属于注释，不产生依赖
/* 嵌套注释 */
*/
const message = '''
import 'package:feature_b/feature_b.dart';
''';
""");
    expect(await runArchitectureGuard(root), 0);
  });

  for (final expression in [
    'BackdropFilter(child: child, filter: filter)',
    'BackdropFilter.grouped(child: child, filter: filter)',
    'ui.BackdropFilter.new',
    'RenderBackdropFilter(filter: filter)',
  ]) {
    test('生产界面禁止绕过公共玻璃渲染器：$expression', () async {
      write('$feature/lib/src/ui/probe.dart', 'Object build() => $expression;');
      expect(await runArchitectureGuard(root), 1);
    });
  }

  test('玻璃门禁允许公共组件、注释、字符串及测试断言', () async {
    write('$feature/lib/src/ui/probe.dart', '''
// BackdropFilter 仅由公共组件实现。
const message = 'BackdropFilter.grouped';
Object build() => KonataAdaptiveBackdropBlur(filter: filter, child: child);
''');
    write('$feature/test/probe_test.dart', 'Object probe() => BackdropFilter;');
    expect(await runArchitectureGuard(root), 0);
  });

  test('仅公共玻璃实现文件可直接引用底层背景滤镜', () async {
    const design = 'packages/foundation/konata_design_system';
    const app = 'apps/konata';
    write(
      'pubspec.yaml',
      'name: guard_fixture\nworkspace:\n  - $design\n  - $app\n',
    );
    write('$design/pubspec.yaml', 'name: konata_design_system\n');
    write('$app/pubspec.yaml', 'name: konata\n');
    write(
      '$design/lib/src/widgets/konata_adaptive_blur.dart',
      'Object build() => BackdropFilter.grouped(filter: filter);',
    );
    expect(await runArchitectureGuard(root), 0);
    write(
      '$design/lib/src/widgets/other.dart',
      'Object build() => BackdropFilter.new;',
    );
    expect(await runArchitectureGuard(root), 1);
    File('${root.path}/$design/lib/src/widgets/other.dart').deleteSync();
    write('$app/lib/main.dart', 'Object build() => BackdropFilter.new;');
    expect(await runArchitectureGuard(root), 1);
  });

  test('拒绝未声明的合法层级依赖', () async {
    write(domain, "import 'package:engine_a/engine_a.dart';");
    expect(await runArchitectureGuard(root), 1);
  });

  test('拒绝跨框架隔离路径的 part', () async {
    write(
      '$feature/lib/src/ui/root.dart',
      "import 'package:flutter_riverpod/flutter_riverpod.dart'; part '../domain/probe.dart';",
    );
    write(domain, "part of '../ui/root.dart';");
    expect(await runArchitectureGuard(root), 1);
  });

  test('拒绝 Flutter 内部 Material 实现入口', () async {
    write(domain, "import 'package:flutter/src/material/button.dart';");
    expect(await runArchitectureGuard(root), 1);
  });

  test('允许多条件分支与合法 UI 引用', () async {
    write(
      '$feature/pubspec.yaml',
      'name: feature_a\ndependencies: {engine_a: any}\n',
    );
    write(
      '$feature/lib/src/ui/entry.dart',
      "import 'package:engine_a/engine_a.dart' if (dart.library.io) '../stub.dart' if (dart.library.js_interop) '../web.dart'; import 'package:flutter_riverpod/flutter_riverpod.dart';",
    );
    write('$feature/lib/src/stub.dart', 'class Stub {}');
    write('$feature/lib/src/web.dart', 'class Web {}');
    expect(await runArchitectureGuard(root), 0);
  });

  test('拒绝重复工作区包名', () async {
    write('$peer/pubspec.yaml', 'name: feature_a\n');
    expect(await runArchitectureGuard(root), 1);
  });

  test('允许同包 part 与合法公开入口', () async {
    write(
      '$feature/pubspec.yaml',
      'name: feature_a\ndependencies:\n  engine_a: any\n',
    );
    write(
      domain,
      "import 'package:engine_a/engine_a.dart'; part 'models.dart';",
    );
    write(
      '$feature/lib/src/domain/models.dart',
      "part of 'probe.dart'; class Model {}",
    );
    expect(await runArchitectureGuard(root), 0);
  });

  test('拒绝声明层横向依赖，即使尚无导入', () async {
    write(
      '$feature/pubspec.yaml',
      'name: feature_a\ndependencies: {feature_b: any}\n',
    );
    expect(await runArchitectureGuard(root), 1);
  });

  test('拒绝纯 Dart 包声明 Flutter SDK', () async {
    write(
      '$engine/pubspec.yaml',
      'name: engine_a\ndependencies:\n  flutter:\n    sdk: flutter\n',
    );
    expect(await runArchitectureGuard(root), 1);
  });

  test('禁止生产源码依赖仅在开发区声明的工作区包', () async {
    write(
      '$feature/pubspec.yaml',
      'name: feature_a\ndev_dependencies: {engine_a: any}\n',
    );
    write(domain, "import 'package:engine_a/engine_a.dart';");
    expect(await runArchitectureGuard(root), 1);
  });

  test('允许测试使用合法分层的开发依赖', () async {
    write(
      '$feature/pubspec.yaml',
      'name: feature_a\ndev_dependencies: {engine_a: any}\n',
    );
    write(
      '$feature/test/probe_test.dart',
      "import 'package:engine_a/engine_a.dart';",
    );
    expect(await runArchitectureGuard(root), 0);
  });

  test('拒绝成员包覆盖声明中的非法横向依赖', () async {
    write(
      '$feature/pubspec.yaml',
      'name: feature_a\ndependency_overrides: {feature_b: any}\n',
    );
    expect(await runArchitectureGuard(root), 1);
  });

  test('拒绝成员包覆盖声明中的纯 Dart 框架依赖', () async {
    write(
      '$engine/pubspec.yaml',
      'name: engine_a\ndependency_overrides:\n  flutter:\n    sdk: flutter\n',
    );
    expect(await runArchitectureGuard(root), 1);
  });

  test('拒绝转义 SDK 名称绕过纯 Dart 隔离', () async {
    write('$engine/lib/engine_a.dart', "import 'dart:%75i';");
    expect(await runArchitectureGuard(root), 1);
  });

  for (final uri in [
    'package:feature_a/../../feature_b/lib/feature_b.dart',
    'package:feature_a/%2e%2e/feature_b.dart',
    'package:feature_a/src/%2f..%2f..%2ffeature_b.dart',
    '..%2f..%2f..%2f..%2ffeature_b/lib/feature_b.dart',
  ]) {
    test('拒绝非规范依赖路径 $uri', () async {
      write(domain, "import '$uri';");
      expect(await runArchitectureGuard(root), 1);
    });
  }

  test('允许同包规范相对路径及命名 part', () async {
    write(domain, "library probe; import '../model.dart'; part 'models.dart';");
    write('$feature/lib/src/model.dart', 'class Model {}');
    write(
      '$feature/lib/src/domain/models.dart',
      'part of probe; class Item {}',
    );
    expect(await runArchitectureGuard(root), 0);
  });

  group('车道白名单 Git 路径与失败关闭', () {
    void git(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: root.path);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }

    void policy(Object allow, {String base = 'main'}) {
      write(
        '.git/konata-lane.json',
        jsonEncode({'base': base, 'allow': allow}),
      );
    }

    void commit(String message) {
      git([
        '-c',
        'user.name=Konata Fixture',
        '-c',
        'user.email=fixture@example.invalid',
        'commit',
        '-m',
        message,
      ]);
    }

    setUp(() {
      write('protected.txt', 'fixture');
      write('tool/anchor.txt', 'fixture');
      git(['init', '--initial-branch=main']);
      git(['add', '--all']);
      commit('fixture baseline');
      git(['checkout', '-b', 'lane/fixture']);
      policy(['tool/allowed.txt']);
    });

    for (final committed in [false, true]) {
      final stage = committed ? '已提交' : '暂存区';
      test('拒绝$stage重命名删除未授权旧路径', () async {
        git(['mv', '--', 'protected.txt', 'tool/allowed.txt']);
        if (committed) commit('fixture rename');
        expect(await runArchitectureGuard(root), 1);
      });
    }

    test('拒绝分离 HEAD 中已提交的越界修改', () async {
      git(['checkout', '--detach', 'main']);
      write('protected.txt', 'changed');
      git(['add', '--', 'protected.txt']);
      commit('fixture detached change');
      expect(await runArchitectureGuard(root), 1);
    });

    test('允许精确授权的中文与空格文件路径', () async {
      policy(['tool/空 格.txt']);
      write('tool/空 格.txt', 'fixture');
      expect(await runArchitectureGuard(root), 0);
    });

    test('拒绝无效基准引用而非静默跳过提交差异', () async {
      policy(['tool/allowed.txt'], base: 'missing-fixture-ref');
      expect(await runArchitectureGuard(root), 1);
    });

    test('拒绝空白名单而非默认放行', () async {
      policy([]);
      expect(await runArchitectureGuard(root), 1);
    });

    test('拒绝非字符串白名单项', () async {
      policy([42]);
      expect(await runArchitectureGuard(root), 1);
    });

    test('Git 状态查询失败时拒绝开放', () async {
      write('.git/index', 'invalid fixture index');
      expect(await runArchitectureGuard(root), 1);
    });

    test('允许精确授权路径的暂存及提交变更', () async {
      write('tool/allowed.txt', 'fixture');
      git(['add', '--', 'tool/allowed.txt']);
      expect(await runArchitectureGuard(root), 0);
      commit('fixture allowed');
      expect(await runArchitectureGuard(root), 0);
    });
  });

  test('拒绝依赖覆盖中的代码生成器', () async {
    write(
      '$feature/pubspec.yaml',
      'name: feature_a\ndependency_overrides: {build_runner: any}\n',
    );
    expect(await runArchitectureGuard(root), 1);
  });

  test('普通测试合并进程并去重父目录已覆盖的文件', () {
    expect(
      groupTestArguments({
        'test/a',
        'test/a/one_test.dart',
        'test/two_test.dart',
      }, wholePackage: false),
      [
        ['test/a', 'test/two_test.dart'],
      ],
    );
  });

  test('全包测试不吞掉真实集成入口，也不混用运行模式', () {
    final paths = {
      'test/a_test.dart',
      'integration_test/one_test.dart',
      'integration_test/two_test.dart',
    };
    expect(groupTestArguments(paths, wholePackage: true), [
      <String>[],
      ['integration_test/one_test.dart'],
      ['integration_test/two_test.dart'],
    ]);
    expect(groupTestArguments(paths, wholePackage: false), [
      ['test/a_test.dart'],
      ['integration_test/one_test.dart'],
      ['integration_test/two_test.dart'],
    ]);
  });

  if (Platform.isWindows) {
    group('Android 准备包输入凭证', () {
      final source = Directory.current;
      const folder = 'KonataSAFAudit-00000000000000000000000000000001';
      const driver = 'invoke SAF UTF8.ps1';

      Map<String, String> environment() => {
        'FLUTTER_ROOT': '${root.path}/sdk/flutter',
        'ANDROID_HOME': '${root.path}/sdk/android',
        'ANDROID_SDK_ROOT': '${root.path}/sdk/android',
        'JAVA_HOME': '${root.path}/sdk/java',
        'KONATA_ANDROID_AUDIT_DEVICE': '',
        'KONATA_SAF_PREPARED': '${root.path}/$folder',
        'KONATA_DETAIL_ENTRY_PREPARED': '',
        'KONATA_SETTINGS_IME_PREPARED': '',
        'KONATA_NATIVE_ROOT': '',
        'KONATA_SCRAPER_PACKAGE': '',
        'KONATA_RELEASE_VALIDATION': '',
      };

      Future<void> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: '${root.path}/repo',
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }

      Future<void> prepare() async {
        write(driver, r'''
param(
    [switch]$PrepareOnly,
    [switch]$DetailEntry,
    [switch]$SettingsIme
)
$ErrorActionPreference = 'Stop'
# 非终端主机的默认代码页可能在输出阶段丢失中文，先固定输出编码。
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
& (Join-Path $PSScriptRoot 'repo/scripts/android_saf_instrumented.ps1') -StageTag fixture @PSBoundParameters
''');
        for (final name in [
          'android_saf_instrumented.ps1',
          'toolchain.ps1',
          'android_prepared_input.ps1',
        ]) {
          final file = File('${source.path}/scripts/$name');
          write('repo/scripts/$name', file.readAsStringSync());
        }
        for (final marker in [
          'flutter/bin/flutter.bat',
          'flutter/bin/dart.bat',
          'flutter/bin/cache/flutter.version.json',
          'flutter/bin/cache/dart-sdk/version',
          'android/platform-tools/adb.exe',
          'android/build-tools/36.0.0/aapt.exe',
          'android/build-tools/36.0.0/apksigner.bat',
          'android/build-tools/36.0.0/source.properties',
          'java/bin/java.exe',
          'java/bin/javac.exe',
          'java/bin/keytool.exe',
          'java/release',
        ]) {
          write('sdk/$marker', '隔离标记，禁止执行');
        }
        write('repo/.gitignore', '.agent-work/\n');
        write('repo/source.dart', 'const revision = 1;\n');
        write('$folder/packages.json', '[]');
        await git(['init', '--quiet']);
        await git(['add', '.']);
      }

      Future<ProcessResult> invoke({List<String> flags = const []}) =>
          Process.run(
            'pwsh',
            ['-NoProfile', '-NonInteractive', '-File', '../$driver', ...flags],
            environment: environment(),
            workingDirectory: '${root.path}/repo',
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
          );

      Future<void> receipt() async {
        write('receipt.ps1', r'''
$ErrorActionPreference='Stop'
$repo=Join-Path $PSScriptRoot 'repo'
. (Join-Path $repo 'scripts/toolchain.ps1')
. (Join-Path $repo 'scripts/android_prepared_input.ps1')
$t=Initialize-KonataToolchain -RepoRoot $repo -Flutter -Android -Java -BuildTools
$inputReceipt=Get-KonataPreparedInput -RepoRoot $repo -Toolchain $t -Target 'integration_test/android_document_tree_runtime_test.dart' -Defines @('KONATA_LANE=android_saf_audit','KONATA_SAF_FIXTURE=KonataSAFAudit-00000000000000000000000000000001')
$folder=Join-Path $PSScriptRoot 'KonataSAFAudit-00000000000000000000000000000001'
@{input=$inputReceipt;packagesSha256=(Get-FileHash -LiteralPath (Join-Path $folder 'packages.json')).Hash}|ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $folder 'prepared-inputs.json') -Encoding utf8NoBOM
''');
        final result = await Process.run(
          'pwsh',
          ['-NoProfile', '-NonInteractive', '-File', 'receipt.ps1'],
          environment: environment(),
          workingDirectory: root.path,
        );
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      }

      void expectRejected(ProcessResult result, String reason) {
        expect(result.exitCode, isNot(0));
        expect('${result.stdout}\n${result.stderr}', contains(reason));
      }

      test('历史准备包缺少输入凭证时在设备命令前拒绝', () async {
        await prepare();
        expectRejected(await invoke(), '已准备包缺少输入凭证');
      });

      test('输入凭证与源码树一致时才进入设备预检', () async {
        await prepare();
        await receipt();
        expectRejected(await invoke(), '请指定本次验收的 USB 设备序列号');
        write('repo/source.dart', 'const revision = 2;\n');
        await git(['add', 'source.dart']);
        expectRejected(await invoke(), '已准备包输入与当前验收不一致');
      });

      test('未暂存及未跟踪的源码不得生成准备包凭证', () async {
        await prepare();
        await receipt();
        write('repo/source.dart', 'const revision = 2;\n');
        expectRejected(await invoke(), '准备包要求所有跟踪改动已暂存');
        await git(['restore', '--worktree', 'source.dart']);
        write('repo/new.dart', 'const newSource = true;\n');
        expectRejected(await invoke(), '准备包要求未跟踪源码已暂存');
      });

      test('SDK 版本变化或包证明被替换时拒绝复用', () async {
        await prepare();
        await receipt();
        write('sdk/java/release', '变更后的 JDK');
        expectRejected(await invoke(), '已准备包输入与当前验收不一致');
        write('sdk/java/release', '隔离标记，禁止执行');
        write('$folder/packages.json', '[{}]');
        expectRejected(await invoke(), '已准备包证明哈希不一致');
      });

      test('重新准备与旧准备包参数不能同时启用', () async {
        await prepare();
        expectRejected(await invoke(flags: ['-PrepareOnly']), '重新准备与复用不能同时启用');
        expectRejected(
          await invoke(flags: ['-DetailEntry', '-SettingsIme']),
          '原生验收模式不能同时启用',
        );
      });
    });
  }

  if (Platform.isWindows) {
    group('本机工具链统一解析', () {
      final source = Directory.current;

      Future<ProcessResult> probe(String body) {
        write(
          'toolchain.ps1',
          File('${source.path}/scripts/toolchain.ps1').readAsStringSync(),
        );
        for (final path in [
          'flutter sdk/bin/flutter.bat',
          'flutter sdk/bin/dart.bat',
          'android sdk/platform-tools/adb.exe',
          'android sdk/build-tools/35.0.0/aapt.exe',
          'android sdk/build-tools/35.0.0/apksigner.bat',
          'android sdk/build-tools/36.0.0/aapt.exe',
          'jdk/bin/java.exe',
          'jdk/bin/javac.exe',
          'jdk/bin/keytool.exe',
        ]) {
          write(path, '隔离工具夹具，不执行');
        }
        write(
          'repo/apps/konata/android/local.properties',
          'flutter.sdk=${root.path.replaceAll(r'\', r'\\')}/flutter sdk\n'
              'sdk.dir=${root.path.replaceAll(r'\', r'\\')}/android sdk\n',
        );
        write(
          'probe.ps1',
          r'''
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'toolchain.ps1')
$repo = Join-Path $PSScriptRoot 'repo'
$props = Join-Path $repo 'apps/konata/android/local.properties'
$env:JAVA_HOME = Join-Path $PSScriptRoot 'jdk'
$env:FLUTTER_ROOT = Join-Path $PSScriptRoot 'missing-flutter'
$env:ANDROID_HOME = Join-Path $PSScriptRoot 'missing-android'
$env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
''' +
              body,
        );
        return Process.run('pwsh', [
          '-NoProfile',
          '-NonInteractive',
          '-File',
          'probe.ps1',
        ], workingDirectory: root.path);
      }

      test('本地配置优先且仅选择完整同源工具', () async {
        final result = await probe(r'''
$t = Initialize-KonataToolchain -RepoRoot $repo -Flutter -Android -Java -BuildTools
if ($t.Flutter -ne (Join-Path $PSScriptRoot 'flutter sdk/bin/flutter.bat') -or
    $t.Dart -ne (Join-Path $PSScriptRoot 'flutter sdk/bin/dart.bat') -or
    $t.Adb -ne (Join-Path $PSScriptRoot 'android sdk/platform-tools/adb.exe') -or
    $t.BuildTools -ne (Join-Path $PSScriptRoot 'android sdk/build-tools/35.0.0') -or
    $t.Keytool -ne (Join-Path $PSScriptRoot 'jdk/bin/keytool.exe')) { throw '工具选择错误' }
if ($env:ANDROID_HOME -ne $env:ANDROID_SDK_ROOT -or $env:ANDROID_HOME -ne $t.AndroidSdk) { throw 'Android 环境不一致' }
$before = $env:PATH
$null = Initialize-KonataToolchain -RepoRoot $repo -Flutter -Android -Java -BuildTools
if ($env:PATH -ne $before) { throw '重复初始化改变 PATH' }
''');
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      });

      test('显式无效路径拒绝且不留下部分环境', () async {
        final result = await probe(r'''
$env:JAVA_HOME = Join-Path $PSScriptRoot 'missing-java'
$before = @($env:PATH, $env:FLUTTER_ROOT, $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, $env:JAVA_HOME)
$failed = $false
try { $null = Initialize-KonataToolchain -RepoRoot $repo -Flutter -Android -Java -BuildTools }
catch { $failed = $true }
if (!$failed) { throw '错误 JDK 未拒绝' }
$after = @($env:PATH, $env:FLUTTER_ROOT, $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, $env:JAVA_HOME)
if (@(Compare-Object $before $after -SyncWindow 0).Count) { throw '失败污染了环境' }
''');
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      });

      test('仅 ADB 不解析无关 Flutter 或 JDK', () async {
        final result = await probe(r'''
Add-Content -LiteralPath $props 'flutter.sdk='
$env:JAVA_HOME = Join-Path $PSScriptRoot 'missing-java'
$t = Initialize-KonataToolchain -RepoRoot $repo -Android
if ($t.Flutter -or $t.JavaHome -or $t.BuildTools -or !$t.Adb) { throw '按需解析失败' }
$failed = $false
try { $null = Initialize-KonataToolchain -RepoRoot $repo -Flutter }
catch { $failed = $true }
if (!$failed) { throw '重复 Flutter 配置未拒绝' }
''');
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      });

      test('没有完整构建工具或空显式配置时拒绝回退', () async {
        final result = await probe(r'''
Remove-Item -LiteralPath (Join-Path $PSScriptRoot 'android sdk/build-tools/35.0.0/apksigner.bat')
$failed = $false
try { $null = Initialize-KonataToolchain -RepoRoot $repo -BuildTools }
catch { $failed = $true }
if (!$failed) { throw '不完整 Build Tools 未拒绝' }
Set-Content -LiteralPath $props 'flutter.sdk='
$failed = $false
try { $null = Initialize-KonataToolchain -RepoRoot $repo -Flutter }
catch { $failed = $true }
if (!$failed) { throw '空 SDK 配置未拒绝' }
''');
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      });
    });
  }

  if (Platform.isWindows) {
    group('PowerShell 门禁分发', () {
      final sourceRoot = Directory.current;

      Map<String, String> fixtureEnvironment({String fail = ''}) => {
        'PATH': '${root.path}/bin;${Platform.environment['PATH']}',
        'KONATA_PROBE_LOG': '${root.path}/calls.txt',
        'KONATA_PROBE_FAIL': fail,
        'FLUTTER_ROOT': root.path,
      };

      Future<void> prepareDispatch() async {
        write(
          'scripts/verify_gate.ps1',
          File('${sourceRoot.path}/scripts/verify_gate.ps1').readAsStringSync(),
        );
        write(
          'scripts/toolchain.ps1',
          File('${sourceRoot.path}/scripts/toolchain.ps1').readAsStringSync(),
        );
        write('bin/flutter.bat', '@exit /b 93\n');
        write('bin/dart.bat', r'''
@echo off
if not "%1"=="run" exit /b 91
if not "%2"=="tool/verify.dart" exit /b 92
echo %3>>"%KONATA_PROBE_LOG%"
if "%3"=="%KONATA_PROBE_FAIL%" exit /b 23
exit /b 0
''');
        write(
          'scripts/check_comments.ps1',
          r'''
[IO.File]::AppendAllText($env:KONATA_PROBE_LOG, "comments§n")
exit 0
'''
              .replaceAll('§n', '\x60n'),
        );
        write(
          'scripts/workload_hook.ps1',
          r'''
param([string]$StageTag,[switch]$WindowsOnly)
if (!$WindowsOnly) { exit 94 }
[IO.File]::AppendAllText($env:KONATA_PROBE_LOG, "workload§n")
$evidence = Join-Path (Split-Path $PSScriptRoot -Parent) '.agent-work/benchmarks'
[IO.File]::WriteAllText((Join-Path $evidence 'latest.log'), $StageTag)
exit 0
'''
              .replaceAll('§n', '\x60n'),
        );
        // 先确认命令替身确实被解析，避免夹具误运行真实构建。
        final probe = await Process.run(
          'pwsh',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            '(Get-Command dart -CommandType Application | Select-Object -First 1).Source',
          ],
          environment: fixtureEnvironment(),
          workingDirectory: root.path,
        );
        expect(probe.exitCode, 0, reason: probe.stderr.toString());
        expect(
          (probe.stdout as String).trim().replaceAll(r'\', '/').toLowerCase(),
          '${root.path}/bin/dart.bat'.replaceAll(r'\', '/').toLowerCase(),
        );
      }

      Future<ProcessResult> dispatch(
        String mode, {
        bool workload = false,
        String fail = '',
      }) => Process.run(
        'pwsh',
        [
          '-NoProfile',
          '-NonInteractive',
          '-File',
          'scripts/verify_gate.ps1',
          '-Mode',
          mode,
          '-StageTag',
          'fixture',
          if (workload) '-RunWorkload',
        ],
        environment: fixtureEnvironment(fail: fail),
        workingDirectory: root.path,
      );

      List<String> calls() => File('${root.path}/calls.txt').readAsLinesSync();

      test('普通模块只执行增量检查和注释检查', () async {
        await prepareDispatch();
        final result = await dispatch('Module');
        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(calls(), ['changed', 'comments']);
      });

      test('增量失败阻断后续检查并记录真实子命令退出码', () async {
        await prepareDispatch();
        final result = await dispatch('Module', fail: 'changed');
        expect(result.exitCode, 1);
        expect(calls(), ['changed']);
        expect(result.stderr.toString(), contains('23'));
      });

      test('完整自动化门禁不触发任何实机负载', () async {
        await prepareDispatch();
        final result = await dispatch('Full');
        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(calls(), ['all', 'comments']);
      });

      test('完整自动化失败不得继续注释或实机负载', () async {
        await prepareDispatch();
        final result = await dispatch('Full', fail: 'all');
        expect(result.exitCode, 1);
        expect(calls(), ['all']);
        expect(result.stderr.toString(), contains('23'));
      });

      for (final mode in ['Full', 'Baseline', 'Module']) {
        test('$mode 显式负载只调用桌面专项并保持完整检查', () async {
          await prepareDispatch();
          final result = await dispatch(mode, workload: mode != 'Baseline');
          expect(result.exitCode, 0, reason: result.stderr.toString());
          expect(calls(), [
            'guard',
            'analyze',
            'comments',
            'test',
            'build',
            'workload',
          ]);
          if (mode == 'Baseline') {
            expect(
              File(
                '${root.path}/.agent-work/benchmarks/baseline.md',
              ).readAsStringSync(),
              'fixture',
            );
          }
        });
      }

      test('硬件锁直接分发实际门禁且失败后释放锁', () async {
        final repo = Directory('${root.path}/isolated_仓库 [中文]')..createSync();
        final init = await Process.run('git', [
          'init',
          '--quiet',
        ], workingDirectory: repo.path);
        expect(init.exitCode, 0);
        write(
          'isolated_仓库 [中文]/scripts/lane_manager.ps1',
          File(
            '${sourceRoot.path}/scripts/lane_manager.ps1',
          ).readAsStringSync(),
        );
        write('bin/flutter.cmd', '@exit /b 93\n');
        write('isolated_仓库 [中文]/scripts/verify_gate.ps1', r'''
param([string]$Mode, [string]$StageTag)
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$path = Join-Path $root '.konata-hardware-gate.lock'
try {
    $stream = [IO.File]::Open($path, 'Open', 'ReadWrite', 'None')
    $stream.Dispose()
    exit 94
} catch [IO.IOException] {
    [IO.File]::WriteAllText((Join-Path $root 'lock-observed.txt'), "$Mode/$StageTag")
    exit 23
}
''');
        final result = await Process.run(
          'pwsh',
          [
            '-NoProfile',
            '-NonInteractive',
            '-File',
            'scripts/lane_manager.ps1',
            '-Action',
            'lock-verify',
            '-Mode',
            'Module',
            '-StageTag',
            'fixture',
            '-LockTimeoutSeconds',
            '3',
          ],
          environment: fixtureEnvironment(),
          workingDirectory: repo.path,
        );
        expect(result.exitCode, 23, reason: result.stderr.toString());
        expect(
          File('${root.path}/lock-observed.txt').readAsStringSync(),
          'Module/fixture',
        );
        final release = await Process.run('pwsh', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r"$stream = [IO.File]::Open('.konata-hardware-gate.lock', 'Open', 'ReadWrite', 'None'); $stream.Dispose(); exit 0",
        ], workingDirectory: root.path);
        expect(release.exitCode, 0, reason: release.stderr.toString());
      });
    });
  }

  if (Platform.isWindows) {
    test('桌面负载使用指定 Flutter，保留五轮证据及失败阻断', () async {
      final source = Directory.current;
      for (final script in ['toolchain.ps1', 'workload_hook.ps1']) {
        write(
          'scripts/$script',
          File('${source.path}/scripts/$script').readAsStringSync(),
        );
      }
      write(
        'apps/konata/android/local.properties',
        'flutter.sdk=${root.path.replaceAll(r'\', '/')}/sdk\nsdk.dir=missing\n',
      );
      write('sdk/bin/dart.bat', '@exit /b 91\n');
      write('sdk/bin/flutter.bat', r'''
@echo off
if not "%1"=="drive" exit /b 92
if "%KONATA_PROBE_FAIL%"=="1" exit /b 23
pwsh -NoProfile -NonInteractive -File "%~dp0sample.ps1"
exit /b %ERRORLEVEL%
''');
      write('sdk/bin/sample.ps1', r'''
$samples = @(1..5 | ForEach-Object { @{frame_count=1;build_us=@(1);raster_us=@(2);elapsed_us=$_;cpu_us=($_*2);observed_peak_rss_bytes=($_*3)} })
[IO.File]::WriteAllText($env:KONATA_BENCHMARK_OUTPUT, (@{samples=$samples} | ConvertTo-Json -Depth 4))
''');
      Future<ProcessResult> run(String tag, {bool fail = false}) => Process.run(
        'pwsh',
        [
          '-NoProfile',
          '-NonInteractive',
          '-File',
          'scripts/workload_hook.ps1',
          '-StageTag',
          tag,
          '-WindowsOnly',
        ],
        environment: {
          'FLUTTER_ROOT': '${root.path}/missing-flutter',
          'JAVA_HOME': '${root.path}/missing-java',
          'KONATA_PROBE_FAIL': fail ? '1' : '',
        },
        workingDirectory: root.path,
      );
      final implicit = await Process.run(
        'pwsh',
        [
          '-NoProfile',
          '-NonInteractive',
          '-File',
          'scripts/workload_hook.ps1',
          '-StageTag',
          'implicit',
        ],
        environment: {
          'FLUTTER_ROOT': '${root.path}/missing-flutter',
          'JAVA_HOME': '${root.path}/missing-java',
        },
        workingDirectory: root.path,
      );
      expect(implicit.exitCode, isNot(0));
      expect(implicit.stderr.toString(), contains('WindowsOnly'));
      expect(
        File(
          '${root.path}/.agent-work/benchmarks/implicit-windows.json',
        ).existsSync(),
        isFalse,
      );
      final success = await run('fixture');
      expect(
        success.exitCode,
        0,
        reason: '${success.stdout}\n${success.stderr}',
      );
      final evidence = File(
        '${root.path}/.agent-work/benchmarks/fixture-windows.json',
      );
      final original = evidence.readAsStringSync();
      expect((jsonDecode(original) as Map)['samples'], hasLength(5));
      expect(
        File(
          '${root.path}/.agent-work/benchmarks/latest.log',
        ).readAsStringSync(),
        contains('| windows | 3 | 6 | 9 |'),
      );
      final duplicate = await run('fixture');
      expect(duplicate.exitCode, isNot(0));
      expect(evidence.readAsStringSync(), original);
      final failed = await run('failed', fail: true);
      expect(failed.exitCode, isNot(0));
      expect(failed.stderr.toString(), contains('23'));
      expect(
        File(
          '${root.path}/.agent-work/benchmarks/failed-windows.json',
        ).existsSync(),
        isFalse,
      );
    });
  }

  if (Platform.isWindows) {
    group('原生输入共享', () {
      final source = Directory.current;
      Future<ProcessResult> run(String exe, List<String> args, String cwd) =>
          Process.run(exe, args, workingDirectory: cwd);
      Future<void> checked(String exe, List<String> args, String cwd) async {
        final result = await run(exe, args, cwd);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      }

      Future<void> prepare(String prefix) async {
        final native = '$prefix/native/konata-native';
        for (final platform in ['windows', 'android']) {
          final relative = platform == 'windows'
              ? 'windows/libmpv-2.dll'
              : 'android/arm64-v8a/libc++_shared.so';
          final payload = utf8.encode('fixture $platform');
          final files = {
            relative: {
              'bytes': payload.length,
              'sha256': sha256.convert(payload).toString(),
            },
          };
          write(
            '$native/$platform-manifest.json',
            jsonEncode({
              'platform': platform == 'windows'
                  ? 'windows-x64'
                  : 'android-arm64',
              'mpv': 'fixture',
              'ffmpeg': 'fixture',
              'files': files,
            }),
          );
          write('$native/$relative', utf8.decode(payload));
        }
        write(
          '$prefix/tool/fetch_native.dart',
          File('${source.path}/tool/fetch_native.dart').readAsStringSync(),
        );
        write(
          '$prefix/scripts/lane_manager.ps1',
          File('${source.path}/scripts/lane_manager.ps1').readAsStringSync(),
        );
        write(
          '$prefix/.gitignore',
          '/native/konata-native/windows/\n/native/konata-native/android/\n/native/konata-native/.shared-root\n',
        );
      }

      Future<ProcessResult> fetch(String prefix, List<String> args) =>
          run(Platform.resolvedExecutable, [
            '--packages=${source.path}/.dart_tool/package_config.json',
            '${root.path}/$prefix/tool/fetch_native.dart',
            ...args,
          ], root.path);

      test('从其他工作目录按源码清单校验本地和外部输入', () async {
        await prepare('repo');
        final local = await fetch('repo', ['--check', '--local']);
        expect(local.exitCode, 0, reason: local.stderr.toString());
        await prepare('foreign');
        final path = '${root.path}/foreign/native/konata-native';
        final valid = await fetch('repo', ['--root', path]);
        expect(valid.exitCode, 0, reason: valid.stderr.toString());
        write(
          'foreign/native/konata-native/windows/libmpv-2.dll',
          'wrong payload',
        );
        final foreignManifest = File('$path/windows-manifest.json');
        final manifest = jsonDecode(foreignManifest.readAsStringSync()) as Map;
        final files = manifest['files'] as Map<String, dynamic>;
        files['windows/libmpv-2.dll'] = {
          'bytes': utf8.encode('wrong payload').length,
          'sha256': sha256.convert(utf8.encode('wrong payload')).toString(),
        };
        foreignManifest.writeAsStringSync(jsonEncode(manifest));
        final before = foreignManifest.readAsStringSync();
        final invalid = await fetch('repo', ['--root', path, 'windows']);
        expect(invalid.exitCode, 1);
        expect(foreignManifest.readAsStringSync(), before);
        expect(
          File('$path/windows/libmpv-2.dll').readAsStringSync(),
          'wrong payload',
        );
        expect(
          Directory(path).listSync().whereType<File>().any(
            (file) => file.path.endsWith('.download'),
          ),
          isFalse,
        );
      });

      test('两个独立车道复用同一缓存，损坏拒绝且回收不删除缓存', () async {
        await prepare('repo');
        final repo = '${root.path}/repo';
        await checked('git', ['init', '--quiet', '-b', 'main'], repo);
        await checked('git', ['add', '.'], repo);
        await checked('git', [
          '-c',
          'user.name=Fixture',
          '-c',
          'user.email=fixture@example.invalid',
          'commit',
          '--quiet',
          '-m',
          'fixture',
        ], repo);
        final lanes = '${root.path}/Konata-lanes';
        for (final name in ['one', 'two']) {
          await checked('git', [
            'worktree',
            'add',
            '--quiet',
            '-b',
            'lane/$name',
            '$lanes/$name',
            'main',
          ], repo);
        }
        Future<ProcessResult> sync(String name) => run('pwsh', [
          '-NoProfile',
          '-NonInteractive',
          '-File',
          'scripts/lane_manager.ps1',
          '-Action',
          'sync-env',
          '-Name',
          name,
        ], repo);
        for (final name in ['one', 'two']) {
          final result = await sync(name);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
          expect(
            Directory('$lanes/$name/native/konata-native/windows').existsSync(),
            isFalse,
          );
        }
        File pointer(String name) =>
            File('$lanes/$name/native/konata-native/.shared-root');
        final shared = pointer('one').readAsStringSync().trim();
        expect(pointer('two').readAsStringSync().trim(), shared);
        final sharedFile = File('$shared/windows/libmpv-2.dll');
        final original = sharedFile.readAsStringSync();
        sharedFile.writeAsStringSync('damaged');
        final failed = await sync('two');
        expect(failed.exitCode, isNot(0));
        expect(sharedFile.readAsStringSync(), 'damaged');
        expect(pointer('two').readAsStringSync().trim(), shared);
        sharedFile.writeAsStringSync(original);
        final archive = '${root.path}/archive';
        write(
          'archive/native/konata-native/.shared-root',
          pointer('one').readAsStringSync(),
        );
        final cleanup = await run('pwsh', [
          '-NoProfile',
          '-NonInteractive',
          '-File',
          'scripts/lane_manager.ps1',
          '-Action',
          'cleanup',
          '-Name',
          'one',
          '-EvidenceArchive',
          archive,
        ], repo);
        expect(
          cleanup.exitCode,
          0,
          reason: '${cleanup.stdout}\n${cleanup.stderr}',
        );
        expect(Directory('$lanes/one').existsSync(), isFalse);
        expect(sharedFile.readAsStringSync(), original);
        final second = await fetch('Konata-lanes/two', ['--check']);
        expect(second.exitCode, 0, reason: second.stderr.toString());
      });
    });
  }

  group('增量选测计划', () {
    const app = 'apps/konata';
    const secondEngine = 'packages/engines/engine_b';
    const firstTest = '$feature/test/one_test.dart';
    const secondTest = '$feature/test/two_test.dart';

    setUp(() {
      write(
        'pubspec.yaml',
        'name: guard_fixture\nworkspace:\n'
            '  - $app\n  - $feature\n  - $peer\n  - $engine\n  - $secondEngine\n',
      );
      write(
        '$app/pubspec.yaml',
        'name: konata\ndependencies: {feature_a: any}\n',
      );
      write(
        '$feature/pubspec.yaml',
        'name: feature_a\ndependencies: {engine_b: any}\n',
      );
      write(
        '$secondEngine/pubspec.yaml',
        'name: engine_b\ndependencies: {engine_a: any}\n',
      );
      write(firstTest, 'void main() {}');
      write(secondTest, 'void main() {}');
    });

    test('生产变更覆盖传递消费者，不选择无关业务', () {
      final plan = planChangedVerification(root, {'$engine/lib/engine_a.dart'});
      expect(plan.tests, unorderedEquals([engine, secondEngine, feature, app]));
      expect(plan.analyze, unorderedEquals(plan.tests));
      expect(plan.tests, isNot(contains(peer)));
    });

    test('仅独立单测时精确选择现存文件', () {
      final plan = planChangedVerification(root, {firstTest, secondTest});
      expect(plan.tests, unorderedEquals([firstTest, secondTest]));
      expect(plan.analyze, unorderedEquals(plan.tests));
      expect(plan.specialties, isEmpty);
    });

    for (final source in [
      "import 'one_test.dart';",
      r"import '\u006fne_test.dart';",
    ]) {
      test('其他测试引用入口时扩大回归：$source', () {
        write(secondTest, source);
        final plan = planChangedVerification(root, {firstTest});
        expect(plan.tests, unorderedEquals([feature, app]));
      });
    }

    test('生产源码直接引用测试入口时不按独立单测缩减', () {
      write('$feature/lib/probe.dart', "import '../test/one_test.dart';");
      final plan = planChangedVerification(root, {firstTest});
      expect(plan.tests, unorderedEquals([feature, app]));
    });

    test('非PowerShell脚本仍提示专项且分析现存Dart入口', () {
      const script = 'scripts/fixture_server.dart';
      write(script, 'void main() {}');
      final plan = planChangedVerification(root, {script});
      expect(plan.analyze, unorderedEquals([script, 'tool']));
      expect(plan.tests, ['tool/verify_guard_test.dart']);
      expect(plan.specialties.single, contains(script));
    });

    test('未注册Android集成入口不冒充现有门禁覆盖', () {
      const path = '$app/integration_test/android_unknown_test.dart';
      write(path, 'void main() {}');
      final plan = planChangedVerification(root, {path});
      expect(plan.specialties.single, contains('Android 独立集成'));
      expect(plan.specialties.single, isNot(contains('AndroidRuntime')));
    });

    test('共享夹具变化不按单个测试缩减', () {
      const fixture = '$feature/test/support/shared.dart';
      write(fixture, 'class Shared {}');
      final plan = planChangedVerification(root, {fixture});
      expect(plan.tests, unorderedEquals([feature, app]));
      expect(plan.specialties, isNotEmpty);
    });

    test('删除与跨包改名保留原业务回归范围', () {
      File('${root.path}/$firstTest').deleteSync();
      const renamed = '$peer/test/renamed_test.dart';
      write(renamed, 'void main() {}');
      final plan = planChangedVerification(root, {firstTest, renamed});
      expect(plan.tests, unorderedEquals([feature, app, renamed]));
    });

    test('生产变更覆盖同包精确测试而不重复选择', () {
      final plan = planChangedVerification(root, {
        firstTest,
        '$feature/lib/a.dart',
      });
      expect(plan.tests, unorderedEquals([feature, app]));
      expect(plan.analyze, unorderedEquals(plan.tests));
    });

    test('根配置和成员清单保守扩大到全工作区', () {
      for (final path in ['pubspec.lock', '$feature/pubspec.yaml']) {
        final plan = planChangedVerification(root, {path});
        expect(
          plan.tests,
          unorderedEquals([
            app,
            feature,
            peer,
            engine,
            secondEngine,
            'tool/verify_guard_test.dart',
          ]),
        );
      }
    });

    test('纯脚本必须选择语法检查且提示独立行为验收', () {
      const script = 'scripts/verify_gate.ps1';
      write(script, 'exit 0');
      final plan = planChangedVerification(root, {script});
      expect(plan.scripts, [script]);
      expect(plan.tests, ['tool/verify_guard_test.dart']);
      expect(plan.specialties.single, contains(script));
    });

    test('删除脚本保留行为验收要求', () {
      final plan = planChangedVerification(root, {'scripts/removed.ps1'});
      expect(plan.scripts, isEmpty);
      expect(plan.tests, ['tool/verify_guard_test.dart']);
      expect(plan.specialties, isNotEmpty);
    });

    test('真实集成测试不以宿主单元测试冒充', () {
      const path =
          '$app/integration_test/windows_detail_management_runtime_test.dart';
      write(path, 'void main() {}');
      final plan = planChangedVerification(root, {path});
      expect(plan.analyze, [path]);
      expect(plan.tests, isEmpty);
      expect(
        plan.specialties.single,
        contains('WindowsDetailManagementRuntime'),
      );
    });

    test('非工作区插件选择声明消费者且保留原生专项', () {
      write(
        '$app/pubspec.yaml',
        'name: konata\ndependencies: {fixture_plugin: any}\n',
      );
      final plan = planChangedVerification(root, {
        'packages/native_plugins/fixture_plugin/windows/a.cpp',
      });
      expect(plan.tests, [app]);
      expect(plan.specialties.single, contains('原生插件'));
    });

    test('未知路径不能只运行守卫', () {
      final plan = planChangedVerification(root, {'unknown/config.bin'});
      expect(
        plan.tests,
        unorderedEquals([
          app,
          feature,
          peer,
          engine,
          secondEngine,
          'tool/verify_guard_test.dart',
        ]),
      );
      expect(plan.specialties, isNotEmpty);
    });

    test('空改动及已知说明文档不启动无关测试', () {
      for (final paths in [
        <String>{},
        {'README.md'},
      ]) {
        final plan = planChangedVerification(root, paths);
        expect(plan.analyze, isEmpty);
        expect(plan.tests, isEmpty);
        expect(plan.specialties, isEmpty);
      }
    });
  });
  group('子进程退出及输出门禁', () {
    Future<int> runFixture(
      String source, {
      Duration timeout = const Duration(seconds: 10),
      WindowsAppTestBudget? appTestBudget,
    }) {
      write('fixture.dart', source);
      return runProcessStep(
        executable: Platform.resolvedExecutable,
        arguments: ['fixture.dart'],
        workingDirectory: root.path,
        label: '受控进程夹具',
        timeout: timeout,
        beepOnTimeout: false,
        appTestBudget: appTestBudget,
      );
    }

    group('Windows 应用冷启动预算', () {
      const start = {'type': 'start', 'protocolVersion': '0.1.1', 'pid': 42};
      const suite = {
        'type': 'suite',
        'suite': {'id': 1, 'path': 'a_test.dart'},
      };
      const groupEvent = {
        'type': 'group',
        'group': {'id': 2, 'suiteID': 1},
      };
      Map<String, Object?> begin(
        int id, {
        String name = '正常用例',
        List<int> groups = const [2],
      }) => {
        'type': 'testStart',
        'test': {'id': id, 'suiteID': 1, 'name': name, 'groupIDs': groups},
      };

      Map<String, Object?> finish(
        int id, {
        bool skipped = false,
        bool hidden = false,
        String result = 'success',
      }) => {
        'type': 'testDone',
        'testID': id,
        'skipped': skipped,
        'hidden': hidden,
        'result': result,
      };

      List<int> line(Map<String, Object?> event) =>
          utf8.encode('${jsonEncode({'time': 987654321, ...event})}\r\n');

      void inject(
        WindowsAppTestBudget budget,
        Map<String, Object?> event,
        int s,
      ) {
        budget.addStdout(line(event), Duration(seconds: s));
      }

      WindowsAppTestBudget seeded({String version = '0.1.1'}) {
        final budget = WindowsAppTestBudget();
        inject(budget, {...start, 'protocolVersion': version}, 1);
        inject(budget, suite, 2);
        inject(budget, groupEvent, 3);
        return budget;
      }

      test('仅真实 Windows Actions 应用整包单独切换报告器与两段预算', () {
        bool hasBudget({
          bool win = true,
          String? ci = 'true',
          String path = 'apps/konata',
          bool whole = true,
          List<String> extra = const [],
        }) => usesWindowsAppCiTestBudget(
          isWindows: win,
          githubActions: ci,
          packagePath: path,
          wholePackage: whole,
          extraArguments: extra,
        );
        expect(hasBudget(), isTrue);
        expect(hasBudget(win: false), isFalse);
        expect(hasBudget(ci: null), isFalse);
        expect(hasBudget(ci: 'false'), isFalse);
        expect(hasBudget(ci: 'TRUE'), isFalse);
        expect(hasBudget(path: 'packages/features/feature_settings'), isFalse);
        expect(hasBudget(whole: false), isFalse);
        expect(
          hasBudget(extra: ['test/settings_acceptance_test.dart']),
          isFalse,
        );
      });

      test('虚拟加载、前后置、未知组、进度和持续字节不切换冷截止', () {
        final b = seeded();
        inject(b, begin(3, groups: [], name: 'loading a_test.dart'), 160);
        inject(b, begin(4, name: '组 (setUpAll)'), 188);
        inject(b, begin(5, name: '组 (tearDownAll)'), 198);
        inject(b, begin(6, groups: [111]), 201);
        inject(b, {'type': 'print', 'message': '新进度'}, 239);
        expect(b.firstBusinessTest, isNull);
        expect(b.deadline, const Duration(seconds: 240));
        expect(b.expireIfDue(const Duration(seconds: 240)), isTrue);
        inject(b, begin(9), 241);
        expect(b.firstBusinessTest, isNull);
      });

      test('分包和异常行不伪造测试，175 秒真开始只获得至 355 秒', () {
        final b = seeded();
        b.addStdout(
          utf8.encode('Flutter 原生资源准备\n{坏行}\n'),
          const Duration(seconds: 9),
        );
        b.addStdout([
          123,
          ...List<int>.filled(129 * 1024, 97),
          10,
        ], const Duration(seconds: 18));
        final bytes = line(begin(3));
        final split = bytes.indexOf(0xe6) + 1;
        expect(split, greaterThan(0));
        b.addStdout(bytes.sublist(0, split), const Duration(seconds: 174));
        expect(b.firstBusinessTest, isNull);
        b.addStdout(bytes.sublist(split), const Duration(seconds: 175));
        expect(b.firstBusinessTest, const Duration(seconds: 175));
        inject(b, begin(4), 191);
        inject(b, {'type': 'print', 'message': '持续输出'}, 349);
        expect(b.deadline, const Duration(seconds: 355));
        expect(b.hardDeadline, const Duration(seconds: 420));
        expect(b.expireIfDue(const Duration(seconds: 355)), isTrue);
      });

      test('跳过和隐藏撤回时用下个原始开始时刻，迟到跳过不复活冷窗口', () {
        final b = seeded();
        inject(b, begin(3), 100);
        inject(b, begin(4), 120);
        inject(b, begin(5), 150);
        inject(b, finish(3, skipped: true), 155);
        expect(b.deadline, const Duration(seconds: 300));
        inject(b, finish(4, hidden: true), 170);
        expect(b.deadline, const Duration(seconds: 330));
        inject(b, finish(5), 175);
        inject(b, {'type': 'done', 'success': true}, 195);
        expect(b.acceptsSuccess, isTrue);

        final late = seeded();
        inject(late, begin(3), 200);
        inject(late, finish(3, skipped: true), 250);
        inject(late, begin(4), 251);
        expect(late.firstBusinessTest, isNull);
        expect(late.expireIfDue(const Duration(seconds: 251)), isTrue);
      });

      test('无真实完成、无终态、失败或重复终态均不通过协议', () {
        final b = seeded();
        inject(b, begin(3), 25);
        expect(b.acceptsSuccess, isFalse);
        inject(b, finish(3), 26);
        expect(b.acceptsSuccess, isFalse);
        inject(b, {'type': 'done', 'success': false}, 27);
        expect(b.acceptsSuccess, isFalse);
        inject(b, {'type': 'done', 'success': true}, 28);
        expect(b.acceptsSuccess, isFalse);

        final failed = seeded();
        inject(failed, begin(3), 25);
        inject(failed, finish(3, result: 'failure'), 26);
        inject(failed, {'type': 'done', 'success': true}, 27);
        expect(failed.acceptsSuccess, isFalse);
      });

      group('协议完成语义', () {
        test('接收新增重试标记的已知版本，仍按最终结果、跳过和隐藏处理', () {
          final b = seeded(version: '0.1.2');
          inject(b, begin(3), 90);
          inject(b, {...finish(3, skipped: true), 'retried': false}, 91);
          inject(b, begin(4), 92);
          inject(b, {...finish(4, hidden: true), 'retried': false}, 93);
          expect(b.firstBusinessTest, isNull);
          inject(b, begin(5), 100);
          inject(b, {...finish(5), 'retried': true}, 105);
          inject(b, {'type': 'done', 'success': true}, 110);
          expect(b.firstBusinessTest, const Duration(seconds: 100));
          expect(b.acceptsSuccess, isTrue);

          final failed = seeded(version: '0.1.2');
          inject(failed, begin(3), 25);
          inject(failed, {
            ...finish(3, result: 'failure'),
            'retried': true,
          }, 26);
          inject(failed, {'type': 'done', 'success': false}, 27);
          expect(failed.acceptsSuccess, isFalse);
        });

        test('未明确支持的协议即使声称完成也不通过', () {
          for (final unknown in ['0.1', '0.1.3', '1.0.0', '任意版本']) {
            final b = seeded(version: unknown);
            inject(b, begin(3), 25);
            inject(b, finish(3), 26);
            inject(b, {'type': 'done', 'success': true}, 27);
            expect(b.firstBusinessTest, isNull);
            expect(b.acceptsSuccess, isFalse);
          }
        });

        test('已有真实成功但另一条早期用例未结束，提前成功终态必须拒绝', () {
          final b = seeded();
          inject(b, begin(3), 25);
          inject(b, begin(4), 26);
          inject(b, finish(3), 27);
          inject(b, {'type': 'done', 'success': true}, 28);
          expect(b.firstBusinessTest, const Duration(seconds: 25));
          expect(b.acceptsSuccess, isFalse);
        });
      });

      String fixtureProgram(String body) =>
          '''
import 'dart:convert';
import 'dart:io';
void send(Map<String, Object?> event) =>
    stdout.writeln(jsonEncode({'time': 1, ...event}));
void protocol() {
  send({'type': 'start', 'protocolVersion': '0.1.1', 'pid': pid});
  send({'type': 'suite', 'suite': {'id': 1, 'path': 'a_test.dart'}});
  send({'type': 'group', 'group': {'id': 2, 'suiteID': 1}});
}
void begin(int id, {bool loader = false}) {
  send({'type': 'testStart',
    'test': {'id': id, 'suiteID': 1, 'name': loader ? 'loading' : '正常用例',
      'groupIDs': loader ? <int>[] : [2]}});
}
void finish(int id) {
  send({'type': 'testDone', 'testID': id, 'result': 'success', 'skipped': false, 'hidden': false});
}
Future<void> main(List<String> args) async {
  $body
}
''';

      for (final diagnostic in [true, false]) {
        test('超时遇到输出刷新时不抢写诊断，后续步骤仍可使用同一输出，诊断流 $diagnostic', () async {
          final sink = _SlowOutput();
          addTearDown(() => sink.close());
          final budget = WindowsAppTestBudget(
            bootstrap: const Duration(seconds: 4),
            execution: const Duration(milliseconds: 160),
          );
          final complete = fixtureProgram('''
  protocol();
  begin(3);
  finish(3);
  send({'type':'done','success':true});
''');
          final codes = await IOOverrides.runZoned(
            () async {
              final first = await runFixture(complete, appTestBudget: budget);
              final second = await runFixture(complete);
              return (first, second);
            },
            stdout: diagnostic ? null : () => sink,
            stderr: diagnostic ? () => sink : null,
          );
          expect(codes, (124, 0));
          expect(budget.firstBusinessTest, isNotNull);
          if (diagnostic) {
            expect(
              sink.lines.any(
                (line) => line.contains('超过 ') && line.contains('业务测试与输出收尾'),
              ),
              isTrue,
            );
          } else {
            expect(sink.lines.any((line) => line.contains('截止')), isTrue);
            expect(sink.lines.any((line) => line.contains('通过')), isTrue);
          }
          expect(sink.overlaps, 0);
          expect(sink.flushes, 2);
        });
      }
      test('真进程冷启后正常完成，宽于原单段并收齐两流', () async {
        final b = WindowsAppTestBudget(
          bootstrap: const Duration(seconds: 4),
          execution: const Duration(seconds: 2),
        );
        expect(
          await runFixture(
            fixtureProgram('''
  stdout.writeln('资源准备');
  await stdout.flush();
  await Future<void>.delayed(const Duration(milliseconds: 1300));
  protocol();
  begin(3);
  finish(3);
  send({'type': 'done', 'success': true});
  stderr.writeln('结束诊断');
'''),
            timeout: const Duration(seconds: 1),
            appTestBudget: b,
          ),
          0,
        );
        expect(b.firstBusinessTest!, greaterThan(const Duration(seconds: 1)));
        expect(b.acceptsSuccess, isTrue);
        expect(b.firstStderr, isNotNull);
      });

      test('真进程加载及杂音不续期，真实首测试挂住不被第二条挽救', () async {
        for (final loader in [true, false]) {
          final b = WindowsAppTestBudget(
            bootstrap: const Duration(seconds: 3),
            execution: const Duration(seconds: 1),
          );
          expect(
            await runFixture(
              fixtureProgram('''
  protocol();
  begin(3, loader: $loader);
  await stdout.flush();
  for (var i = 0; i < 26; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 150));
    if (i == 1) begin(4, loader: $loader);
    stdout.writeln('仍有字节');
    await stdout.flush();
  }
'''),
              appTestBudget: b,
            ),
            124,
          );
          if (loader) {
            expect(b.firstBusinessTest, isNull);
            expect(b.deadline, b.bootstrap);
          } else {
            expect(b.firstBusinessTest, isNotNull);
            expect(b.deadline, b.firstBusinessTest! + b.execution);
            expect(b.expireIfDue(b.deadline), isTrue);
          }
        }
      }, timeout: const Timeout(Duration(seconds: 25)));

      test('真进程原非零不掩盖，零退出并无完整成功协议仍拒绝', () async {
        for (final (body, code) in [
          ("stdout.writeln('业务失败'); stderr.writeln('实际诊断'); exit(23);", 23),
          ("protocol(); begin(3); finish(3);", 1),
          (
            "protocol(); begin(3, loader: true); send({'type': 'done', 'success': true});",
            1,
          ),
        ]) {
          expect(
            await runFixture(
              fixtureProgram(body),
              appTestBudget: WindowsAppTestBudget(
                bootstrap: const Duration(seconds: 4),
                execution: const Duration(seconds: 2),
              ),
            ),
            code,
          );
        }
      });

      test('真进程已报终态但后代持有输出，仍按截止返回超时', () async {
        final b = WindowsAppTestBudget(
          bootstrap: const Duration(seconds: 4),
          execution: const Duration(milliseconds: 1300),
        );
        final done = File('${root.path}/holder-done');
        final holder = File('${root.path}/holder-pid');
        try {
          expect(
            await runFixture(
              fixtureProgram(r'''
  if (args.isNotEmpty) {
    await Future<void>.delayed(const Duration(milliseconds: 2900));
    File('holder-done').writeAsStringSync('1');
    return;
  }
  protocol();
  begin(3);
  finish(3);
  send({'type': 'done', 'success': true});
  await stdout.flush();
  final child = await Process.start(
    Platform.resolvedExecutable,
    [Platform.script.toFilePath(), 'hold'],
    mode: ProcessStartMode.inheritStdio,
  );
  File('holder-pid').writeAsStringSync('${child.pid}');
  exit(0);
'''),
              appTestBudget: b,
            ),
            124,
          );
          expect(holder.existsSync(), isTrue);
          expect(done.existsSync(), isFalse);
        } finally {
          final wait = Stopwatch()..start();
          while (!done.existsSync() &&
              wait.elapsed < const Duration(seconds: 8)) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          if (Platform.isWindows && holder.existsSync()) {
            final child = holder.readAsStringSync();
            while (wait.elapsed < const Duration(seconds: 8)) {
              final status = await Process.run('tasklist', [
                '/FI',
                'PID eq $child',
                '/FO',
                'CSV',
                '/NH',
              ]);
              expect(status.exitCode, 0);
              if (!status.stdout.toString().contains(',"$child",')) break;
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
            expect(wait.elapsed, lessThan(const Duration(seconds: 8)));
          }
        }
        expect(done.existsSync(), isTrue);
      });
    });

    for (final code in [0, 23]) {
      test('保留正常诊断输出与实际退出码 $code', () async {
        expect(
          await runFixture('''
import 'dart:io';
void main() {
  stdout.writeln('标准输出');
  stderr.writeln('诊断输出');
  exit($code);
}
'''),
          code,
        );
      });
    }

    test('父进程成功退出但输出管道未关闭仍判超时', () async {
      final done = File('${root.path}/done');
      try {
        expect(
          await runFixture(r'''
import 'dart:io';
Future<void> main(List<String> args) async {
  if (args.isNotEmpty) {
    File('started').writeAsStringSync('$pid');
    await Future<void>.delayed(const Duration(seconds: 6));
    File('done').writeAsStringSync('1');
    return;
  }
  final child = await Process.start(
    Platform.resolvedExecutable,
    [Platform.script.toFilePath(), 'child'],
    mode: ProcessStartMode.inheritStdio,
  );
  File('launcher').writeAsStringSync('${child.pid}');
  exit(0);
}
''', timeout: const Duration(seconds: 3)),
          124,
        );
        expect(File('${root.path}/started').existsSync(), isTrue);
        expect(File('${root.path}/launcher').existsSync(), isTrue);
        expect(done.existsSync(), isFalse);
      } finally {
        // 文件标记早于进程退出；Windows 必须确认真实后代已释放工作目录。
        final started = File('${root.path}/started');
        final wait = Stopwatch()..start();
        while (!done.existsSync() &&
            wait.elapsed < const Duration(seconds: 10)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (Platform.isWindows) {
          final launcher = File('${root.path}/launcher');
          final pending = {
            for (final marker in [started, launcher])
              if (marker.existsSync()) int.parse(marker.readAsStringSync()),
          };
          while (pending.isNotEmpty &&
              wait.elapsed < const Duration(seconds: 10)) {
            for (final childPid in pending.toList()) {
              final status = await Process.run('tasklist', [
                '/FI',
                'PID eq $childPid',
                '/FO',
                'CSV',
                '/NH',
              ]);
              expect(status.exitCode, 0);
              if (!status.stdout.toString().contains(',"$childPid",')) {
                pending.remove(childPid);
              }
            }
            if (pending.isNotEmpty) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
          expect(pending, isEmpty, reason: '受控启动器与执行进程必须退出后才清理');
        }
      }
      expect(done.existsSync(), isTrue);
    });

    test('正在运行的根进程超时不能假通过', () async {
      expect(
        await runFixture(r'''
import 'dart:io';
Future<void> main() async {
  File('started').writeAsStringSync('$pid');
  await Future<void>.delayed(const Duration(seconds: 8));
}
''', timeout: const Duration(seconds: 3)),
        124,
      );
      final started = File('${root.path}/started');
      expect(started.existsSync(), isTrue);
      if (Platform.isWindows) {
        final childPid = started.readAsStringSync();
        final result = await Process.run('tasklist', [
          '/FI',
          'PID eq $childPid',
          '/FO',
          'CSV',
          '/NH',
        ]);
        expect(result.exitCode, 0);
        expect(result.stdout.toString(), isNot(contains(',"$childPid",')));
      }
    });

    test('启动不存在的程序必须失败', () async {
      expect(
        await runProcessStep(
          executable: '${root.path}/missing-program.exe',
          arguments: [],
          workingDirectory: root.path,
          label: '启动失败夹具',
          timeout: const Duration(seconds: 3),
          beepOnTimeout: false,
        ),
        1,
      );
    });
  });
}

// 模拟慢速标准输出，flush 尚未完成时与真实 IOSink 一样拒绝新写入。
final class _SlowOutput implements Stdout {
  final lines = <String>[];
  int flushes = 0;
  int overlaps = 0;
  bool _flushing = false;
  bool _closed = false;

  @override
  Future<void> close() async {
    _check();
    _closed = true;
  }

  void _check() {
    if (_closed) throw StateError('输出已关闭');
    if (_flushing) {
      overlaps++;
      throw StateError('输出尚未排空');
    }
  }

  @override
  void add(List<int> data) => _check();

  @override
  void writeln([Object? object = '']) {
    _check();
    lines.add(object.toString());
  }

  @override
  Future<void> flush() async {
    _check();
    _flushing = true;
    try {
      if (++flushes == 1) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    } finally {
      _flushing = false;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
