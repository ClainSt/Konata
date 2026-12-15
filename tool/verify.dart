import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'architecture_guard.dart';

/// Konata v3 多包工作区统一门禁与增量验证运行器（语法树与 YAML 解析仅用于开发门禁）。
///
/// 支持子命令：
/// - `guard`：校验跨包单向 DAG、内部路径禁令、禁用依赖与车道写权限白名单
/// - `changed`：按改动计划执行 `guard + analyze + test`
/// - `analyze [路径...]`：对全仓或指定包执行静态分析（90 秒超时）
/// - `test [包或测试路径...]`：纯 Dart 包走 `dart test`，Flutter 包走 `flutter test`（180 秒超时）
/// - `build`：在 `apps/konata` 执行 Windows Debug 构建校验（240 秒超时）
/// - `all`：串行执行 `guard -> analyze -> test -> build`（完成或超时触发提示音）
Future<void> main(List<String> args) async {
  if (args.isEmpty || args.first == '-h' || args.first == '--help') {
    _printUsage();
    exitCode = args.isEmpty ? 64 : 0;
    return;
  }

  final repoRoot = _resolveRepoRoot();
  final command = args.first;
  final extraArgs = args.sublist(1);

  switch (command) {
    case 'guard':
      exitCode = await runArchitectureGuard(repoRoot);
    case 'changed':
      exitCode = await _runChanged(repoRoot, extraArgs);
    case 'analyze':
      exitCode = await _runAnalyze(repoRoot, extraArgs);
    case 'test':
      exitCode = await _runTest(repoRoot, extraArgs);
    case 'build':
      if (extraArgs.isNotEmpty) {
        stderr.writeln('提示：build 子命令不接收额外参数，将忽略：${extraArgs.join(' ')}');
      }
      exitCode = await _runBuild(repoRoot);
    case 'all':
      if (extraArgs.isNotEmpty) {
        stderr.writeln('错误：all 子命令不接受额外参数：${extraArgs.join(' ')}');
        _printUsage();
        exitCode = 64;
        return;
      }
      exitCode = await _runAll(repoRoot);
    default:
      stderr.writeln('错误：未知子命令 "$command"。');
      _printUsage();
      exitCode = 64;
  }
}

/// 单个工作区成员包的元信息模型。
final class _WorkspacePackage {
  const _WorkspacePackage({
    required this.name,
    required this.relPath,
    required this.absPath,
    required this.layer,
    required this.usesFlutter,
    required this.dependencies,
    required this.productionDependencies,
  });

  final String name;
  final String relPath;
  final String absPath;
  final _PackageLayer layer;
  final bool usesFlutter;
  final Set<String> dependencies;
  final Set<String> productionDependencies;
}

/// 工作区包分层枚举，用于硬拦截跨包单向依赖方向。
enum _PackageLayer {
  app,
  contracts,
  storage,
  designSystem,
  engine,
  feature,
  other,
}

/// 串行执行全套交付门禁流程，任一阶段失败立即终止。
Future<int> _runAll(Directory repoRoot) async {
  final steps = <({String label, Future<int> Function() action})>[
    (
      label: '阶段 1/4 · 架构边界守门 (guard)',
      action: () => runArchitectureGuard(repoRoot),
    ),
    (
      label: '阶段 2/4 · 全仓静态分析 (analyze)',
      action: () => _runAnalyze(repoRoot, const []),
    ),
    (
      label: '阶段 3/4 · 全量分层测试 (test)',
      action: () => _runTest(repoRoot, const []),
    ),
    (
      label: '阶段 4/4 · Windows Debug 构建 (build)',
      action: () => _runBuild(repoRoot),
    ),
  ];

  for (final step in steps) {
    stdout.writeln('>>> ${step.label}');
    final code = await step.action();
    if (code != 0) {
      await _playBeep();
      return code;
    }
  }

  await _playBeep();
  stdout.writeln('✅ 全部门禁检查已通过 (guard -> analyze -> test -> build)。');
  return 0;
}

/// 执行架构边界与车道写权限硬拦截，并输出非阻断体量软提醒。
Future<int> runArchitectureGuard(Directory repoRoot) async {
  final stopwatch = Stopwatch()..start();
  final packages = _discoverWorkspacePackages(repoRoot);
  final byName = {for (final pkg in packages) pkg.name: pkg};
  final errors = <String>[];
  final warnings = <String>[];
  if (packages.isEmpty || byName.length != packages.length) {
    errors.add('工作区必须包含成员包，且包名不得重复');
  }

  // 1. 校验根与各包 pubspec.yaml 严禁引入代码生成依赖。
  const forbiddenDeps = {
    'build_runner',
    'drift',
    'drift_dev',
    'freezed',
    'freezed_annotation',
    'json_serializable',
    'riverpod_generator',
  };
  final pubspecTargets = <File>[
    File(_join(repoRoot.path, 'pubspec.yaml')),
    for (final pkg in packages) File(_join(pkg.absPath, 'pubspec.yaml')),
  ];
  for (final pubspec in pubspecTargets) {
    if (!pubspec.existsSync()) continue;
    final deps = dependencyDeclarations(
      parseManifest(pubspec.readAsStringSync()),
      includeOverrides: true,
    ).map((entry) => entry.key).toSet();
    final rel = _relativePosix(repoRoot.path, pubspec.path);
    for (final dep in deps) {
      if (forbiddenDeps.contains(dep)) {
        errors.add('$rel: 禁止引入受限代码生成或废弃持久化依赖 `$dep`');
      }
    }
  }

  // 2. 扫描各成员包源码，拦截非法跨包依赖与内部路径渗透。
  for (final pkg in packages) {
    final scanRoots = <Directory>[
      Directory(_join(pkg.absPath, 'lib')),
      Directory(_join(pkg.absPath, 'test')),
      Directory(_join(pkg.absPath, 'integration_test')),
    ];
    for (final root in scanRoots) {
      if (!root.existsSync()) continue;
      final isTestDir = root.path != _join(pkg.absPath, 'lib');
      for (final entity in root.listSync(recursive: true, followLinks: false)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final relFile = _relativePosix(repoRoot.path, entity.path);
        final content = entity.readAsStringSync();
        final List<DirectiveReference> references;
        try {
          references = extractDirectiveReferences(content);
        } catch (error) {
          errors.add('$relFile: 无法解析依赖指令：$error');
          continue;
        }
        // 应用与业务界面共享唯一背景滤镜入口，测试仍可检查底层组件。
        if (!isTestDir &&
            (relFile.startsWith('apps/konata/lib/') ||
                relFile.startsWith('packages/features/') ||
                relFile.startsWith(
                  'packages/foundation/konata_design_system/lib/',
                )) &&
            relFile !=
                'packages/foundation/konata_design_system/lib/src/widgets/konata_adaptive_blur.dart' &&
            containsDirectBackdropFilterReference(content)) {
          errors.add('$relFile: 背景滤镜必须经过 KonataAdaptiveBackdropBlur');
        }
        var internalImportCount = 0;
        for (final reference in references) {
          final uri = reference.uri;
          if (!uri.startsWith('dart:') && !uri.startsWith('package:')) {
            internalImportCount++;
          }
          _validateImport(
            pkg: pkg,
            byName: byName,
            relFile: relFile,
            uri: uri,
            isPart: reference.isPart,
            isTestDir: isTestDir,
            errors: errors,
          );
        }

        // 仅对非测试、非算法词表文件输出柔和体量提醒，绝不阻断。
        if (!isTestDir && !_isAlgorithmOrDictionaryExempt(relFile)) {
          final lines = content.split('\n');
          if (lines.length > 800) {
            warnings.add(
              '$relFile: 文件共 ${lines.length} 行（软提醒阈值 800 行，可评估自然拆分）',
            );
          }
          if (internalImportCount > 18) {
            warnings.add('$relFile: 内部导入扇出 $internalImportCount 个（软提醒阈值 18 个）');
          }
        }
      }
    }
  }

  // 工作区声明依赖必须形成无环图。
  final visiting = <String>{};
  final visited = <String>{};
  void visit(_WorkspacePackage pkg) {
    if (visited.contains(pkg.name)) return;
    if (!visiting.add(pkg.name)) {
      errors.add('工作区依赖形成环：${[...visiting, pkg.name].join(' -> ')}');
      return;
    }
    for (final name in pkg.dependencies) {
      final dep = byName[name];
      if (dep != null) visit(dep);
    }
    visiting.remove(pkg.name);
    visited.add(pkg.name);
  }

  for (final pkg in packages) {
    final manifest = parseManifest(
      File(_join(pkg.absPath, 'pubspec.yaml')).readAsStringSync(),
    );
    for (final entry in dependencyDeclarations(
      manifest,
      includeOverrides: true,
    )) {
      final target = byName[entry.key];
      if (target != null && !_allowsDependency(pkg.layer, target.layer)) {
        errors.add(
          '${pkg.relPath}/pubspec.yaml: 非法声明依赖 ${pkg.name} -> ${target.name}',
        );
      }
      final flutterSdk =
          entry.value is Map && (entry.value as Map)['sdk'] == 'flutter';
      if (_isPureDart(pkg.layer) &&
          (flutterSdk || isFlutterFrameworkPackage(entry.key))) {
        errors.add('${pkg.relPath}/pubspec.yaml: 纯 Dart 包禁止声明 ${entry.key}');
      }
      if (isRiverpodPackage(entry.key) && _blocksRiverpod(pkg.layer)) {
        errors.add('${pkg.relPath}/pubspec.yaml: 禁止声明 ${entry.key}');
      }
      if (pkg.layer == _PackageLayer.feature &&
          const {'material_ui', 'cupertino_ui'}.contains(entry.key)) {
        errors.add('${pkg.relPath}/pubspec.yaml: Feature 禁止声明 ${entry.key}');
      }
    }
    visit(pkg);
  }

  // 3. 校验当前 Worktree 车道私有写权限白名单（`<git-dir>/konata-lane.json`）。
  await _validateLaneWhitelist(repoRoot, errors);

  stopwatch.stop();
  for (final warning in warnings) {
    stdout.writeln('⚠️ 软提醒：$warning');
  }
  if (errors.isNotEmpty) {
    stderr.writeln('❌ [边界守门 (guard)] 发现 ${errors.length} 项违规：');
    for (final error in errors) {
      stderr.writeln('  - $error');
    }
    return 1;
  }

  stdout.writeln(
    '✅ [边界守门 (guard)] 通过（已扫描 ${packages.length} 个工作区包，耗时 ${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(2)} 秒）。',
  );
  return 0;
}

/// 根据分层矩阵逐条校验单条 `import` / `export` 指令。
void _validateImport({
  required _WorkspacePackage pkg,
  required Map<String, _WorkspacePackage> byName,
  required String relFile,
  required String uri,
  required bool isPart,
  required bool isTestDir,
  required List<String> errors,
}) {
  final parsed = Uri.tryParse(uri);
  if (parsed == null ||
      parsed.hasQuery ||
      parsed.hasFragment ||
      parsed.hasAuthority ||
      uri.contains('\\') ||
      uri.contains('%') ||
      (parsed.hasScheme &&
          parsed.scheme != 'package' &&
          parsed.scheme != 'dart')) {
    errors.add('$relFile: 无效或越界依赖 URI $uri');
    return;
  }
  // 包和 SDK 路径只接受规范拼写，防止 URI 归一化掩盖点目录、空段和编码分隔符。
  if ((parsed.scheme == 'package' || parsed.scheme == 'dart') &&
      (!uri.startsWith('${parsed.scheme}:') ||
          uri
              .substring(parsed.scheme.length + 1)
              .split('/')
              .any(
                (segment) =>
                    segment.isEmpty || segment == '.' || segment == '..',
              ))) {
    errors.add('$relFile: 非规范依赖 URI $uri');
    return;
  }
  final segments = parsed.pathSegments;
  final packageName = parsed.scheme == 'package' && segments.length > 1
      ? segments.first
      : null;
  if (parsed.scheme == 'package' && packageName == null) {
    errors.add('$relFile: 无效 package URI $uri');
    return;
  }
  if (_isPureDart(pkg.layer) &&
      ((parsed.scheme == 'dart' && parsed.path == 'ui') ||
          (packageName != null && isFlutterFrameworkPackage(packageName)))) {
    errors.add('$relFile: 纯 Dart 包 ${pkg.name} 禁止导入 $uri');
    return;
  }
  if (packageName != null && isRiverpodPackage(packageName)) {
    if (_blocksRiverpod(pkg.layer) ||
        (pkg.layer == _PackageLayer.feature &&
            !isTestDir &&
            isRestrictedFeaturePath(relFile))) {
      errors.add('$relFile: 禁止依赖 Riverpod（$uri）');
      return;
    }
  }
  if (pkg.layer == _PackageLayer.feature &&
      ((packageName == 'flutter' &&
              (const {
                    'material.dart',
                    'cupertino.dart',
                  }.contains(segments.last) ||
                  (segments.length > 2 &&
                      segments[1] == 'src' &&
                      const {
                        'material',
                        'cupertino',
                      }.contains(segments[2])))) ||
          const {'material_ui', 'cupertino_ui'}.contains(packageName))) {
    errors.add('$relFile: Feature 包禁止直接导入 $uri，请通过 konata_design_system 复用组件');
    return;
  }
  if (isPart) {
    String? target;
    if (parsed.scheme == 'package' && packageName == pkg.name) {
      target = Uri.parse(
        '${pkg.relPath}/lib/',
      ).resolve(segments.skip(1).join('/')).normalizePath().path;
    } else if (!parsed.hasScheme) {
      target = Uri.parse(relFile).resolveUri(parsed).normalizePath().path;
    }
    if (target == null || !target.startsWith('${pkg.relPath}/')) {
      errors.add('$relFile: part/part of 不得跨包引用 $uri');
    } else if (pkg.layer == _PackageLayer.feature &&
        isRestrictedFeaturePath(relFile) != isRestrictedFeaturePath(target)) {
      errors.add('$relFile: part 不得跨越 Feature 框架隔离边界 $uri');
    }
    return;
  }
  if (!parsed.hasScheme) {
    final target = Uri.parse(relFile).resolveUri(parsed).normalizePath().path;
    if (!target.startsWith('${pkg.relPath}/')) {
      errors.add('$relFile: 禁止通过相对路径跨包引用 $uri');
    }
    return;
  }
  if (packageName == null || packageName == pkg.name) return;
  final targetPkg = byName[packageName];
  if (targetPkg == null) return;
  final targetSubPath = segments.skip(1).join('/');
  if (targetSubPath != '$packageName.dart') {
    errors.add(
      '$relFile: 严禁跨包导入内部路径 $uri，请仅导入 package:$packageName/$packageName.dart',
    );
    return;
  }
  if (!_allowsDependency(pkg.layer, targetPkg.layer)) {
    errors.add(
      '$relFile: 非法跨包依赖 ${pkg.name} (${pkg.layer.name}) -> ${targetPkg.name} (${targetPkg.layer.name})',
    );
  } else if (!(isTestDir ? pkg.dependencies : pkg.productionDependencies)
      .contains(packageName)) {
    errors.add('$relFile: 未声明直接工作区依赖 $packageName');
  }
}

bool _isPureDart(_PackageLayer layer) => const {
  _PackageLayer.contracts,
  _PackageLayer.storage,
  _PackageLayer.engine,
}.contains(layer);
bool _blocksRiverpod(_PackageLayer layer) =>
    _isPureDart(layer) || layer == _PackageLayer.designSystem;
bool _allowsDependency(_PackageLayer layer, _PackageLayer target) =>
    switch (layer) {
      _PackageLayer.contracts => false,
      _PackageLayer.storage ||
      _PackageLayer.designSystem => target == _PackageLayer.contracts,
      _PackageLayer.engine => const {
        _PackageLayer.contracts,
        _PackageLayer.storage,
        _PackageLayer.engine,
      }.contains(target),
      _PackageLayer.feature => const {
        _PackageLayer.contracts,
        _PackageLayer.storage,
        _PackageLayer.designSystem,
        _PackageLayer.engine,
      }.contains(target),
      _PackageLayer.app || _PackageLayer.other => true,
    };

/// 校验当前工作树私有白名单配置 `<git-dir>/konata-lane.json` 是否存在越界改动。
Future<void> _validateLaneWhitelist(
  Directory repoRoot,
  List<String> errors,
) async {
  final gitDirRes = await Process.run(
    'git',
    ['rev-parse', '--git-dir'],
    workingDirectory: repoRoot.path,
    stdoutEncoding: utf8,
  );
  if (gitDirRes.exitCode != 0) {
    if (FileSystemEntity.typeSync(_join(repoRoot.path, '.git')) !=
        FileSystemEntityType.notFound) {
      errors.add('无法定位当前 Git 工作树，拒绝跳过车道校验');
    }
    return;
  }

  final rawGitDir = (gitDirRes.stdout as String).trim();
  final gitDir = Directory(rawGitDir).isAbsolute
      ? Directory(rawGitDir)
      : Directory(_join(repoRoot.path, rawGitDir));
  final laneFile = File(_join(gitDir.path, 'konata-lane.json'));
  if (!laneFile.existsSync()) return;

  try {
    final decoded = jsonDecode(laneFile.readAsStringSync());
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('白名单必须是映射');
    }
    final rawAllow = decoded['allow'];
    if (rawAllow is! List ||
        rawAllow.isEmpty ||
        rawAllow.any((item) => item is! String)) {
      throw const FormatException('白名单必须是非空路径字符串列表');
    }
    final allowList = <String>[];
    for (final item in rawAllow.cast<String>()) {
      final normalized = item
          .replaceAll('\\', '/')
          .replaceFirst(RegExp(r'/$'), '');
      if (normalized.isEmpty ||
          normalized.contains(':') ||
          normalized
              .split('/')
              .any(
                (segment) =>
                    segment.isEmpty || segment == '.' || segment == '..',
              )) {
        throw const FormatException('白名单包含非法相对路径');
      }
      allowList.add(normalized);
    }
    final baseRef = decoded['base'];
    if (baseRef is! String || baseRef.trim().isEmpty) {
      throw const FormatException('白名单缺少有效基准引用');
    }
    final changedFiles = await _collectChangedPaths(repoRoot, baseRef: baseRef);
    for (final path in changedFiles.paths) {
      if (!allowList.any(
        (prefix) => path == prefix || path.startsWith('$prefix/'),
      )) {
        errors.add('车道白名单越界修改：$path（当前车道仅授权：${allowList.join(', ')}）');
      }
    }
  } catch (error) {
    errors.add('无法验证车道白名单：$error');
  }
}

typedef ChangedVerificationPlan = ({
  List<String> analyze,
  List<String> tests,
  List<String> scripts,
  List<String> specialties,
  Map<String, String> reasons,
  Map<String, String> packageReasons,
});

/// 从实际工作区清单推导选测范围；无法证明独立时扩大回归。
ChangedVerificationPlan planChangedVerification(
  Directory repoRoot,
  Set<String> changedFiles,
) {
  final packages = _discoverWorkspacePackages(repoRoot);
  final seeds = <String, String>{};
  final exactTests = <String>{};
  final analyze = <String>{};
  final scripts = <String>{};
  final specialties = <String>{};
  final reasons = <String, String>{};
  var allPackages = false;
  var verifyTools = false;

  bool isExisting(String path) =>
      FileSystemEntity.typeSync(
        _join(repoRoot.path, path),
        followLinks: false,
      ) ==
      FileSystemEntityType.file;
  final independentTests = {
    for (final pkg in packages)
      for (final path in changedFiles)
        if (path.startsWith('${pkg.relPath}/test/') &&
            path.endsWith('_test.dart') &&
            isExisting(path))
          path,
  };
  if (independentTests.isNotEmpty) {
    final names = {
      for (final path in independentTests) path: path.split('/').last,
    };
    // 一次扫描所有相关 Dart 源码，发现其他入口引用或无法判定时回退包级。
    try {
      final roots = [
        for (final pkg in packages)
          for (final directory in ['lib', 'test', 'integration_test'])
            Directory(_join(pkg.absPath, directory)),
        Directory(_join(repoRoot.path, 'tool')),
        Directory(_join(repoRoot.path, 'scripts')),
      ];
      for (final root in roots) {
        if (!root.existsSync() || independentTests.isEmpty) continue;
        for (final entity in root.listSync(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is Link) {
            independentTests.clear();
            break;
          }
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final relative = _relativePosix(repoRoot.path, entity.path);
          final source = entity.readAsStringSync();
          final escapedReferences =
              (source.contains(r'\') || source.contains('%'))
              ? extractDirectiveReferences(source)
                    .map((ref) => Uri.parse(ref.uri).pathSegments.lastOrNull)
                    .toSet()
              : const <String?>{};
          independentTests.removeWhere(
            (path) =>
                path != relative &&
                (source.contains(names[path]!) ||
                    escapedReferences.contains(names[path])),
          );
          if (independentTests.isEmpty) break;
        }
      }
    } catch (_) {
      independentTests.clear();
    }
  }

  String integrationSpecialty(String path) {
    final name = path.split('/').last;
    return switch (name) {
      'windows_bangumi_cover_runtime_test.dart' => 'WindowsBangumiCoverRuntime',
      'windows_settings_runtime_test.dart' => 'WindowsSettingsRuntime',
      'windows_detail_management_runtime_test.dart' =>
        'WindowsDetailManagementRuntime',
      'scan_banner_runtime_test.dart' =>
        'AndroidScanBannerInstrumented / WindowsScanBannerRuntime',
      'history_runtime_test.dart' =>
        'AndroidHistoryInstrumented / WindowsHistoryRuntime',
      'library_runtime_test.dart' =>
        'AndroidLibraryInstrumented / WindowsLibraryRuntime',
      'audio_title_runtime_test.dart' =>
        'AndroidAudioTitleInstrumented / WindowsAudioTitleRuntime',
      'windows_local_cue_resume_test.dart' => 'WindowsLocalCueResumeRuntime',
      'android_picture_runtime_test.dart' => 'AndroidPictureInstrumented',
      'android_settings_ime_runtime_test.dart' =>
        'AndroidSettingsImeInstrumented',
      'android_document_tree_runtime_test.dart' => 'AndroidSafInstrumented',
      'android_detail_runtime_test.dart' =>
        'AndroidRuntime / AndroidDetailEntryInstrumented',
      'runtime_workload_android_test.dart' => 'AndroidProfileWorkload',
      'runtime_workload_test.dart' => 'WorkloadWindows',
      'detail_runtime_test.dart' => 'Playback（KONATA_DETAIL_AUDIT）',
      'multitrack_runtime_test.dart' => 'Playback（KONATA_MULTITRACK_AUDIT）',
      'playback_runtime_test.dart' => 'Playback',
      'windows_real_local_lifecycle_test.dart' =>
        'Playback / AndroidRuntime（真实本地或WebDAV生命周期）',
      'playback_real_source_benchmark_test.dart' =>
        'Playback / AndroidRuntime（真实WebDAV功能或独立基准）',
      'android_credential_process_test.dart' ||
      'android_dual_wal_crash_test.dart' ||
      'android_storage_runtime_test.dart' ||
      'android_notification_artwork_test.dart' ||
      'android_multitrack_runtime_test.dart' ||
      'android_playback_runtime_test.dart' => 'AndroidRuntime（按文件选择专项参数）',
      _ when name.startsWith('android_') => 'Android 独立集成（核对文件所需设备及参数）',
      _ => 'Windows / Android 集成（按文件和平台选择）',
    };
  }

  for (final rel in changedFiles.toList()..sort()) {
    final pkg = packages
        .where((p) => rel == p.relPath || rel.startsWith('${p.relPath}/'))
        .firstOrNull;
    if (const {
      'pubspec.yaml',
      'pubspec.lock',
      'pubspec_overrides.yaml',
      'analysis_options.yaml',
    }.contains(rel)) {
      allPackages = verifyTools = true;
      reasons[rel] = '全局依赖或分析配置';
      specialties.add('核对全局配置涉及的原生构建及设备专项：$rel');
    } else if (rel.endsWith('.ps1')) {
      if (isExisting(rel)) scripts.add(rel);
      specialties.add('脚本行为及失败路径：$rel');
      reasons[rel] = '脚本语法与独立行为验收';
      verifyTools = true;
      if (pkg != null) seeds.putIfAbsent(pkg.name, () => '直接改动：$rel');
    } else if (rel.startsWith('scripts/')) {
      verifyTools = true;
      if (rel.endsWith('.dart') && isExisting(rel)) analyze.add(rel);
      specialties.add('脚本行为及失败路径：$rel');
      reasons[rel] = '脚本调用与专项验收';
    } else if (rel.startsWith('tool/')) {
      verifyTools = true;
      if (!const {
        'tool/verify.dart',
        'tool/verify_guard_test.dart',
        'tool/architecture_guard.dart',
      }.contains(rel)) {
        specialties.add('工具调用方及产物：$rel');
      }
      reasons[rel] = '工具静态分析及守卫回归';
    } else if (rel == 'AGENTS.md' ||
        rel == 'README.md' ||
        (pkg != null && rel == '${pkg.relPath}/PACKAGE.md')) {
      reasons[rel] = '已知说明文档，执行架构守卫';
    } else if (pkg != null &&
        rel.startsWith('${pkg.relPath}/integration_test/')) {
      if (isExisting(rel) && rel.endsWith('.dart')) analyze.add(rel);
      specialties.add('${integrationSpecialty(rel)}：$rel');
      reasons[rel] = '集成测试需独立宿主或设备验收';
    } else if (pkg != null &&
        rel.startsWith('${pkg.relPath}/test/') &&
        independentTests.contains(rel)) {
      exactTests.add(rel);
      analyze.add(rel);
      reasons[rel] = '现存测试入口，未发现其他工作区 Dart 源码直接引用';
    } else if (pkg != null) {
      seeds.putIfAbsent(pkg.name, () => '直接改动：$rel');
      reasons[rel] = '业务、共享夹具或删除路径，回归本包与传递消费者';
      if (pkg.layer == _PackageLayer.app &&
          (rel.startsWith('${pkg.relPath}/android/') ||
              rel.startsWith('${pkg.relPath}/windows/'))) {
        specialties.add('对应平台原生构建与专项：$rel');
      }
      if (rel.startsWith('${pkg.relPath}/test/')) {
        specialties.add('核对共享夹具的集成测试消费者：$rel');
      }
      if (const {
        'pubspec.yaml',
        'pubspec_overrides.yaml',
        'analysis_options.yaml',
      }.contains(rel.split('/').last)) {
        // 清单变化可能移除旧依赖边，不能仅依据新图证明影响已闭合。
        allPackages = verifyTools = true;
      }
    } else if (rel.startsWith('packages/native_plugins/')) {
      final plugin = rel.split('/')[2];
      final consumers = packages.where((p) => p.dependencies.contains(plugin));
      for (final consumer in consumers) {
        seeds.putIfAbsent(consumer.name, () => '原生插件依赖：$plugin');
      }
      if (consumers.isEmpty) allPackages = true;
      specialties.add('原生插件独立测试、对应平台构建与宿主验收：$rel');
      reasons[rel] = '非工作区原生插件，追踪声明消费者';
    } else {
      allPackages = verifyTools = true;
      specialties.add('核对非工作区路径的实际调用方与专项：$rel');
      reasons[rel] = '影响无法可靠归属，扩大至全工作区';
    }
  }

  if (allPackages) {
    for (final pkg in packages) {
      seeds.putIfAbsent(pkg.name, () => '全局配置或无法可靠归属');
    }
  }
  // 固定点闭包覆盖间接依赖，避免只查一层遗漏下游业务。
  var previous = -1;
  while (previous != seeds.length) {
    previous = seeds.length;
    for (final pkg in packages) {
      final dependency = pkg.dependencies.where(seeds.containsKey).firstOrNull;
      if (dependency != null) {
        seeds.putIfAbsent(pkg.name, () => '传递依赖：$dependency');
      }
    }
  }
  final affected = packages
      .where((pkg) => seeds.containsKey(pkg.name))
      .toList();
  bool inAffected(String path) =>
      affected.any((pkg) => path.startsWith('${pkg.relPath}/'));
  return (
    analyze: [
      ...affected.map((pkg) => pkg.relPath),
      ...analyze.where((path) => !inAffected(path)),
      if (verifyTools) 'tool',
    ],
    tests: [
      ...affected.map((pkg) => pkg.relPath),
      ...exactTests.where((path) => !inAffected(path)),
      if (verifyTools) 'tool/verify_guard_test.dart',
    ],
    scripts: scripts.toList(),
    specialties: specialties.toList(),
    reasons: reasons,
    packageReasons: seeds,
  );
}

/// 计划模式只读输出范围；普通增量验证仍先运行架构守卫。
Future<int> _runChanged(Directory repoRoot, List<String> args) async {
  var baseRef = 'main';
  var planOnly = false;
  var explicitBase = false;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--plan' && !planOnly) {
      planOnly = true;
    } else if (args[i] == '--base' &&
        !explicitBase &&
        i + 1 < args.length &&
        !args[i + 1].startsWith('-')) {
      explicitBase = true;
      baseRef = args[++i];
    } else {
      stderr.writeln('错误：changed 参数无效，使用 changed [--plan] [--base 提交]。');
      return 64;
    }
  }
  if (!planOnly) {
    final guardCode = await runArchitectureGuard(repoRoot);
    if (guardCode != 0) return guardCode;
  }
  final ChangedVerificationPlan plan;
  final String resolvedBase;
  try {
    final changes = await _collectChangedPaths(repoRoot, baseRef: baseRef);
    resolvedBase = changes.base;
    plan = planChangedVerification(repoRoot, changes.paths);
  } catch (error) {
    stderr.writeln('无法确定增量验证范围：$error');
    return 1;
  }
  if (planOnly) stdout.encoding = utf8;
  stdout.writeln(
    const JsonEncoder.withIndent('  ').convert({
      'base': baseRef,
      'resolvedBase': resolvedBase,
      'packageReasons': plan.packageReasons,
      'planOnly': planOnly,
      'reasons': plan.reasons,
      'analyze': plan.analyze,
      'tests': plan.tests,
      'scripts': plan.scripts,
      'requiredSpecialties': plan.specialties,
    }),
  );
  if (planOnly) return 0;
  if (plan.reasons.isEmpty) {
    stdout.writeln('未检测到待验证改动；不代表此前提交已验收。');
    return 0;
  }
  if (plan.scripts.isNotEmpty) {
    final code = await runProcessStep(
      executable: 'pwsh',
      arguments: [
        '-NoProfile',
        '-NonInteractive',
        '-File',
        'scripts/check_script_syntax.ps1',
        ...plan.scripts.map((path) => './$path'),
      ],
      workingDirectory: repoRoot.path,
      label: '改动脚本语法检查',
      timeout: const Duration(seconds: 90),
    );
    if (code != 0) return code;
  }
  if (plan.analyze.isNotEmpty) {
    final code = await _runAnalyze(repoRoot, plan.analyze);
    if (code != 0) return code;
  }
  if (plan.tests.isNotEmpty) {
    final code = await _runTest(repoRoot, plan.tests);
    if (code != 0) return code;
  }
  stdout.writeln(
    plan.specialties.isEmpty
        ? '增量验证所选自动检查通过。'
        : '增量自动检查通过；上述必需专项尚未执行，不能作为完整验收。',
  );
  return 0;
}

/// 执行静态分析（统一使用同 SDK 下 `dart analyze`，90 秒超时）。
Future<int> _runAnalyze(Directory repoRoot, List<String> targets) async {
  final dartBin = Platform.resolvedExecutable;
  final analyzeArgs = [
    'analyze',
    '--fatal-infos',
    '--fatal-warnings',
    ...targets,
  ];
  return runProcessStep(
    executable: dartBin,
    arguments: analyzeArgs,
    workingDirectory: repoRoot.path,
    label: '静态代码分析 (analyze)',
    timeout: const Duration(seconds: 90),
  );
}

/// 合并兼容的包内普通测试目标，原生集成等其他入口保留独立进程。
List<List<String>> groupTestArguments(
  Set<String> paths, {
  required bool wholePackage,
}) {
  bool isUnit(String path) => path == 'test' || path.startsWith('test/');
  final units = paths.where(isUnit).toList();
  return [
    if (wholePackage)
      <String>[]
    else if (units.isNotEmpty)
      units
          .where(
            (path) => !units.any(
              (parent) => path != parent && path.startsWith('$parent/'),
            ),
          )
          .toList(),
    for (final path in paths.where((path) => !isUnit(path))) [path],
  ];
}

/// 按包属性自动分流纯 Dart 包 (`dart test`) 与 Flutter 包 (`flutter test`)。
Future<int> _runTest(Directory repoRoot, List<String> targets) async {
  final packages = _discoverWorkspacePackages(repoRoot);
  final dartBin = Platform.resolvedExecutable;
  final normalizedTargets = targets
      .map(
        (target) =>
            target.replaceAll('\\', '/').replaceFirst(RegExp(r'^\./'), ''),
      )
      .toList();
  bool isGuardTarget(String path) =>
      path == 'tool' || path == 'tool/verify_guard_test.dart';
  final runGuardTests = targets.isEmpty || normalizedTargets.any(isGuardTarget);
  if (runGuardTests) {
    final guardTestCode = await runProcessStep(
      executable: dartBin,
      arguments: ['test', 'tool/verify_guard_test.dart'],
      workingDirectory: repoRoot.path,
      label: '架构守卫回归测试',
      timeout: const Duration(seconds: 90),
    );
    if (guardTestCode != 0) return guardTestCode;
  }

  final grouped = <_WorkspacePackage, Set<String>>{};
  final wholePackages = <_WorkspacePackage>{};
  void selectWhole(_WorkspacePackage pkg) {
    if (Directory(_join(pkg.absPath, 'test')).existsSync()) {
      wholePackages.add(pkg);
      grouped.putIfAbsent(pkg, () => <String>{});
    }
  }

  if (targets.isEmpty) {
    for (final pkg in packages) {
      selectWhole(pkg);
    }
  } else {
    for (final normalized in normalizedTargets) {
      if (isGuardTarget(normalized)) continue;
      final matched = _matchPackageForTarget(packages, normalized);
      if (matched == null) {
        stderr.writeln('错误：无法将测试目标 `$normalized` 归属到任何工作区包。');
        return 64;
      }
      if (normalized == matched.relPath ||
          normalized == matched.name ||
          (normalized == '${matched.relPath}/test' &&
              Directory(_join(matched.absPath, 'test')).existsSync())) {
        selectWhole(matched);
      } else {
        final subPath = normalized.startsWith('${matched.relPath}/')
            ? normalized.substring(matched.relPath.length + 1)
            : normalized;
        if (FileSystemEntity.typeSync(_join(matched.absPath, subPath)) ==
            FileSystemEntityType.notFound) {
          stderr.writeln('测试目标不存在：$normalized');
          return 64;
        }
        grouped.putIfAbsent(matched, () => <String>{}).add(subPath);
      }
    }
  }

  final invocations = [
    for (final entry in grouped.entries)
      for (final args in groupTestArguments(
        entry.value,
        wholePackage: wholePackages.contains(entry.key),
      ))
        (pkg: entry.key, extraArgs: args),
  ];

  if (invocations.isEmpty) {
    if (!runGuardTests) {
      stdout.writeln('提示：当前工作区尚无包含 `test/` 目录的目标包，跳过测试执行。');
    }
    return 0;
  }

  final flutterBin = _resolveFlutterExecutable();
  if (flutterBin == null && invocations.any((item) => item.pkg.usesFlutter)) {
    stderr.writeln('错误：无法定位与当前 Dart 运行时同源的 flutter 可执行文件。');
    return 1;
  }
  for (final item in invocations) {
    final useFlutter = item.pkg.usesFlutter;
    final bin = useFlutter ? flutterBin! : dartBin;
    final label = useFlutter
        ? 'Flutter 测试 [${item.pkg.name}]'
        : '纯 Dart 测试 [${item.pkg.name}]';
    final coldAppCi =
        useFlutter &&
        usesWindowsAppCiTestBudget(
          isWindows: Platform.isWindows,
          githubActions: Platform.environment['GITHUB_ACTIONS'],
          packagePath: item.pkg.relPath,
          wholePackage: wholePackages.contains(item.pkg),
          extraArguments: item.extraArgs,
        );
    final code = await runProcessStep(
      executable: bin,
      arguments: [
        'test',
        if (coldAppCi) ...['--reporter', 'json'],
        ...item.extraArgs,
      ],
      workingDirectory: item.pkg.absPath,
      label: label,
      timeout: const Duration(seconds: 180),
      appTestBudget: coldAppCi ? WindowsAppTestBudget() : null,
    );
    if (code != 0) return code;
  }
  return 0;
}

/// 在 `apps/konata` 下执行 Windows Debug 构建校验，存在本地密钥定义文件时自动注入。
Future<int> _runBuild(Directory repoRoot) async {
  final flutterBin = _resolveFlutterExecutable();
  if (flutterBin == null) {
    stderr.writeln('错误：无法定位与当前 Dart 运行时同源的 flutter 可执行文件。');
    return 1;
  }

  final appDir = Directory(_join(repoRoot.path, 'apps/konata'));
  if (!appDir.existsSync()) {
    stderr.writeln('错误：找不到应用壳目录：${appDir.path}');
    return 1;
  }

  final args = <String>['build', 'windows', '--debug'];
  final rootDefines = File(_join(repoRoot.path, 'dart_defines.dev.json'));
  final appDefines = File(_join(appDir.path, 'dart_defines.dev.json'));
  if (appDefines.existsSync()) {
    args.add('--dart-define-from-file=dart_defines.dev.json');
  } else if (rootDefines.existsSync()) {
    args.add('--dart-define-from-file=../../dart_defines.dev.json');
  }

  return runProcessStep(
    executable: flutterBin,
    arguments: args,
    workingDirectory: appDir.path,
    label: 'Windows Debug 构建 (build)',
    timeout: const Duration(seconds: 240),
  );
}

/// 解析根 `pubspec.yaml` 的 `workspace:` 成员列表并加载各包元信息。
List<_WorkspacePackage> _discoverWorkspacePackages(Directory repoRoot) {
  final rootPubspec = File(_join(repoRoot.path, 'pubspec.yaml'));
  if (!rootPubspec.existsSync()) {
    return const [];
  }

  final workspace = parseManifest(rootPubspec.readAsStringSync())['workspace'];
  if (workspace is! List || workspace.any((member) => member is! String)) {
    throw const FormatException('workspace 必须是路径字符串列表');
  }
  final memberPaths = workspace.cast<String>();
  for (final member in memberPaths) {
    final uri = Uri.tryParse(member);
    if (uri == null ||
        uri.hasScheme ||
        uri.hasAuthority ||
        uri.hasFragment ||
        uri.hasQuery ||
        uri.path.startsWith('/') ||
        uri.pathSegments.any(
          (segment) =>
              segment.isEmpty ||
              segment == '.' ||
              segment == '..' ||
              segment.contains('/') ||
              segment.contains('\\'),
        )) {
      throw FormatException('工作区成员必须是规范相对路径：$member');
    }
  }

  final result = <_WorkspacePackage>[];
  for (final relPath in memberPaths) {
    final absPath = _join(repoRoot.path, relPath);
    final pubspecFile = File(_join(absPath, 'pubspec.yaml'));
    if (!pubspecFile.existsSync()) {
      throw FormatException('工作区包缺少 pubspec.yaml：$relPath');
    }
    final manifest = parseManifest(pubspecFile.readAsStringSync());
    final name = manifest['name'];
    if (name is! String || name.isEmpty) {
      throw FormatException('工作区包缺少有效名称：$relPath');
    }
    final declared = declaredDependencies(manifest);
    final deps = declared.keys.toSet();
    final usesFlutter = dependencyDeclarations(manifest).any(
      (entry) => entry.value is Map && (entry.value as Map)['sdk'] == 'flutter',
    );
    result.add(
      _WorkspacePackage(
        name: name,
        relPath: relPath,
        absPath: absPath,
        layer: _classifyLayer(relPath),
        usesFlutter: usesFlutter,
        dependencies: deps,
        productionDependencies: declaredDependencies(
          manifest,
          includeDevDependencies: false,
        ).keys.toSet(),
      ),
    );
  }
  return result;
}

/// 按目录路径将工作区成员包映射到分层枚举。
_PackageLayer _classifyLayer(String relPath) {
  if (relPath == 'apps/konata' || relPath.startsWith('apps/')) {
    return _PackageLayer.app;
  }
  if (relPath == 'packages/foundation/konata_contracts') {
    return _PackageLayer.contracts;
  }
  if (relPath == 'packages/foundation/konata_storage') {
    return _PackageLayer.storage;
  }
  if (relPath == 'packages/foundation/konata_design_system') {
    return _PackageLayer.designSystem;
  }
  if (relPath.startsWith('packages/engines/')) {
    return _PackageLayer.engine;
  }
  if (relPath.startsWith('packages/features/')) {
    return _PackageLayer.feature;
  }
  return _PackageLayer.other;
}

/// 判断文件是否属于刮削算法或大词表豁免清单（免于行数与扇出软提醒）。
bool _isAlgorithmOrDictionaryExempt(String relFile) {
  return relFile.startsWith('packages/engines/engine_scraping/') ||
      relFile.contains('dictionary') ||
      relFile.contains('vocab') ||
      relFile.contains('_table.dart');
}

/// 收集工作区未提交变动与相对基准分支已提交变动的相对路径集合。
Future<({String base, Set<String> paths})> _collectChangedPaths(
  Directory repoRoot, {
  required String baseRef,
}) async {
  final changed = <String>{};

  Future<String> git(List<String> args, String failure) async {
    final result = await Process.run(
      'git',
      args,
      workingDirectory: repoRoot.path,
      stdoutEncoding: utf8,
    );
    if (result.exitCode != 0) {
      throw StateError('$failure（Git 退出码 ${result.exitCode}）');
    }
    return result.stdout as String;
  }

  // 禁用重命名折叠，将旧路径删除与新路径新增分别纳入授权检查。
  // NUL 分隔保留中文、空格及原始路径边界，不解析面向用户的引号或箭头。
  final status = await git([
    'status',
    '--porcelain=v1',
    '-z',
    '--no-renames',
    '-uall',
  ], '无法读取工作树改动');
  for (final record in status.split('\x00')) {
    if (record.isEmpty) continue;
    if (record.length < 4 || record[2] != ' ') {
      throw StateError('Git 工作树状态格式无效');
    }
    changed.add(record.substring(3));
  }

  // 显式解析基准提交并始终比较 HEAD，覆盖分离 HEAD 与无效基准引用。
  final base = (await git([
    'rev-parse',
    '--verify',
    '--end-of-options',
    '$baseRef^{commit}',
  ], '无法解析车道基准提交')).trim();
  if (!RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$').hasMatch(base)) {
    throw StateError('Git 基准提交标识无效');
  }
  final committed = await git([
    'diff',
    '--name-only',
    '-z',
    '--no-renames',
    '$base...HEAD',
    '--',
  ], '无法读取已提交的车道改动');
  changed.addAll(committed.split('\x00').where((path) => path.isNotEmpty));
  return (base: base, paths: changed);
}

/// 按最长前缀优先将命令行目标匹配至所属工作区包。
_WorkspacePackage? _matchPackageForTarget(
  List<_WorkspacePackage> packages,
  String normalizedTarget,
) {
  _WorkspacePackage? best;
  for (final pkg in packages) {
    if (normalizedTarget == pkg.name ||
        normalizedTarget == pkg.relPath ||
        normalizedTarget.startsWith('${pkg.relPath}/')) {
      if (best == null || pkg.relPath.length > best.relPath.length) {
        best = pkg;
      }
    }
  }
  return best;
}

/// 冷启动双段截止只用于 Windows 上的 GitHub Actions 应用壳整包。
bool usesWindowsAppCiTestBudget({
  required bool isWindows,
  required String? githubActions,
  required String packagePath,
  required bool wholePackage,
  required List<String> extraArguments,
}) =>
    isWindows &&
    githubActions == 'true' &&
    packagePath == 'apps/konata' &&
    wholePackage &&
    extraArguments.isEmpty;

/// 在父进程单调时钟上观测实际接收的测试事件，不使用子进程的时间戳。
final class WindowsAppTestBudget {
  WindowsAppTestBudget({
    this.bootstrap = const Duration(seconds: 240),
    this.execution = const Duration(seconds: 180),
  });

  final Duration bootstrap;
  final Duration execution;
  static const _maxLineBytes = 128 * 1024;
  static const _maxIds = 4096;
  final _line = <int>[];
  final _suites = <int>{};
  final _groups = <int, int>{};
  final _seenTests = <int>{};
  final _pending = <int, Duration>{};
  bool _discardLine = false;
  bool _hasProtocol = false;
  bool _hasTerminal = false;
  bool _terminalSuccess = false;
  bool _failedTest = false;
  bool _expired = false;
  Duration? _confirmed;
  Duration? firstStdout;
  Duration? firstStderr;

  Duration? get firstBusinessTest {
    var first = _confirmed;
    for (final start in _pending.values) {
      if (first == null || start < first) first = start;
    }
    return first;
  }

  Duration get hardDeadline => bootstrap + execution;

  Duration get deadline {
    final first = firstBusinessTest;
    if (first == null) return bootstrap;
    final end = first + execution;
    return end < hardDeadline ? end : hardDeadline;
  }

  bool expireIfDue(Duration now) => _expired = _expired || now >= deadline;

  bool get acceptsSuccess =>
      !_expired &&
      _pending.isEmpty &&
      _confirmed != null &&
      _terminalSuccess &&
      !_failedTest;

  void addStdout(List<int> bytes, Duration received) {
    if (bytes.isEmpty) return;
    firstStdout ??= received;
    if (expireIfDue(received)) return;
    for (final byte in bytes) {
      if (byte == 10) {
        if (!_discardLine) _readLine(received);
        _line.clear();
        _discardLine = false;
        if (_expired) return;
      } else if (!_discardLine) {
        if (_line.length == _maxLineBytes) {
          _line.clear();
          _discardLine = true;
        } else {
          _line.add(byte);
        }
      }
    }
  }

  void _readLine(Duration received) {
    if (_line.isEmpty || _line.first != 123) return;
    final Object? value;
    try {
      value = jsonDecode(utf8.decode(_line));
    } on FormatException {
      return;
    }
    if (value is! Map<String, Object?> || value['time'] is! int) return;
    if (!_hasProtocol) {
      // 新小版只为完成事件增加重试标记，不改变结束判据。
      _hasProtocol = switch (value) {
        {
          'type': 'start',
          'protocolVersion': '0.1.1' || '0.1.2',
          'pid': final int processId,
        }
            when processId > 0 =>
          true,
        _ => false,
      };
      return;
    }
    if (value['type'] == 'done') {
      _terminalSuccess = !_hasTerminal && value['success'] == true;
      _hasTerminal = true;
      return;
    }
    if (_hasTerminal) return;
    if (value case {
      'type': 'suite',
      'suite': {'id': final int id, 'path': final String path},
    } when id >= 0 && path.isNotEmpty && _suites.length < _maxIds) {
      _suites.add(id);
    } else if (value case {
      'type': 'group',
      'group': {'id': final int id, 'suiteID': final int suite},
    } when id >= 0 && _suites.contains(suite) && _groups.length < _maxIds) {
      _groups.putIfAbsent(id, () => suite);
    } else if (value
        case {
          'type': 'testStart',
          'test': {
            'id': final int id,
            'suiteID': final int suite,
            'name': final String name,
            'groupIDs': final List<Object?> groups,
          },
        }
        when id >= 0 &&
            received < bootstrap &&
            _seenTests.length < _maxIds &&
            name.isNotEmpty &&
            !name.endsWith('(setUpAll)') &&
            !name.endsWith('(tearDownAll)') &&
            groups.isNotEmpty &&
            groups.every((group) => group is int && _groups[group] == suite)) {
      // 跳过或隐藏只由完成事件确认；挂住的真正用例仍从开始时计时。
      if (_seenTests.add(id)) _pending[id] = received;
    } else if (value case {
      'type': 'testDone',
      'testID': final int id,
      'hidden': final bool hidden,
      'skipped': final bool skipped,
      'result': final String result,
    }) {
      final start = _pending.remove(id);
      if (start != null && !hidden && !skipped) {
        if (_confirmed == null || start < _confirmed!) _confirmed = start;
        if (result != 'success') _failedTest = true;
      }
    }
    // 撤回伪开始后若期限已经过去，后续事件不再恢复预算。
    expireIfDue(received);
  }
}

/// 启动子进程并透传输出；退出、输出排空与清理分别记录真实结果。
Future<int> runProcessStep({
  required String executable,
  required List<String> arguments,
  required String workingDirectory,
  required String label,
  required Duration timeout,
  bool beepOnTimeout = true,
  WindowsAppTestBudget? appTestBudget,
}) async {
  String durationText(Duration duration) => duration.inMilliseconds % 1000 == 0
      ? '${duration.inSeconds} 秒'
      : '${duration.inMilliseconds} 毫秒';
  final budgetLabel = appTestBudget == null
      ? '超时上限 ${durationText(timeout)}'
      : '首测试 ${durationText(appTestBudget.bootstrap)}，执行 ${durationText(appTestBudget.execution)}，绝对上限 ${durationText(appTestBudget.hardDeadline)}';
  stdout.writeln(
    '==> [$label] (${appTestBudget == null ? workingDirectory : 'apps/konata'}) 执行：${arguments.join(' ')}（$budgetLabel）',
  );
  final stopwatch = Stopwatch()..start();
  final Process process;
  try {
    process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      runInShell:
          Platform.isWindows && executable.toLowerCase().endsWith('.bat'),
    );
  } on ProcessException catch (error) {
    stderr.writeln('[$label] 子进程启动失败：$error');
    return 1;
  }
  final stdoutDone = Completer<void>();
  final stderrDone = Completer<void>();
  var stdoutEof = false;
  var stderrEof = false;
  var streamFailed = false;
  final appDeadline = appTestBudget == null ? null : Completer<void>();
  Timer? timer;
  Duration? scheduled;

  void armAppDeadline() {
    final budget = appTestBudget;
    if (budget == null || appDeadline!.isCompleted) return;
    final now = stopwatch.elapsed;
    if (budget.expireIfDue(now)) {
      timer?.cancel();
      appDeadline.complete();
      return;
    }
    final deadline = budget.deadline;
    if (scheduled == deadline && (timer?.isActive ?? false)) return;
    timer?.cancel();
    scheduled = deadline;
    timer = Timer(deadline - now, armAppDeadline);
  }

  if (appTestBudget != null) {
    stdout.writeln(
      '[$label] 云端应用测试子进程 PID=${process.pid}，启动耗时 ${stopwatch.elapsedMilliseconds} 毫秒。',
    );
    armAppDeadline();
  }

  void finish(Completer<void> done) {
    if (!done.isCompleted) done.complete();
  }

  void streamFailure(Completer<void> done, Object error) {
    streamFailed = true;
    stderr.writeln('[$label] 输出流读取失败：$error');
    finish(done);
  }

  final output = process.stdout.listen(
    (bytes) {
      final budget = appTestBudget;
      if (budget != null) budget.addStdout(bytes, stopwatch.elapsed);
      stdout.add(bytes);
      if (budget != null) armAppDeadline();
    },
    onDone: () {
      stdoutEof = true;
      finish(stdoutDone);
    },
    onError: (Object error) => streamFailure(stdoutDone, error),
  );
  final errors = process.stderr.listen(
    (bytes) {
      final budget = appTestBudget;
      if (budget != null && bytes.isNotEmpty) {
        budget.firstStderr ??= stopwatch.elapsed;
      }
      stderr.add(bytes);
    },
    onDone: () {
      stderrEof = true;
      finish(stderrDone);
    },
    onError: (Object error) => streamFailure(stderrDone, error),
  );
  int? rootExit;
  final exit = process.exitCode.then((code) {
    rootExit = code;
    return code;
  });
  void reportApp(String outcome, {Stdout? target}) {
    final budget = appTestBudget;
    if (budget == null) return;
    String ms(Duration? value) => value?.inMilliseconds.toString() ?? '未观测';
    (target ?? stdout).writeln(
      '[$label] $outcome：标准输出首字节=${ms(budget.firstStdout)}，诊断首字节=${ms(budget.firstStderr)}，'
      '首业务测试=${ms(budget.firstBusinessTest)}，截止=${ms(budget.deadline)} 毫秒，'
      '根进程实际退出=${rootExit ?? '未观测'}，双流结束=$stdoutEof/$stderrEof。',
    );
  }

  // 截止后进程退出和管道 EOF 仍可回调。不能让迟到的 flush 占用诊断正在写入的同一条流。
  var closing = false;
  ({Stdout sink, Future<void> done})? flushing;
  final completed = exit.then((code) async {
    await Future.wait([stdoutDone.future, stderrDone.future]);
    for (final sink in [stdout, stderr]) {
      if (closing) return code;
      final done = sink.flush().then<void>((_) {});
      flushing = (sink: sink, done: done);
      try {
        await done;
      } finally {
        flushing = null;
      }
    }
    if (appTestBudget?.expireIfDue(stopwatch.elapsed) ?? false) {
      throw TimeoutException('应用测试已过截止');
    }
    return code;
  });
  try {
    // 父进程退出不等于管道已关闭；后代可能仍持有输出句柄。
    final remaining = timeout - stopwatch.elapsed;
    final code = appDeadline == null
        ? await completed.timeout(
            remaining.isNegative ? Duration.zero : remaining,
          )
        : await Future.any([
            completed,
            appDeadline.future.then<int>(
              (_) => throw TimeoutException('应用测试已过截止'),
            ),
          ]);
    if (streamFailed) {
      stderr.writeln('[$label] 输出不完整，不能判定为成功（根进程退出：$code）。');
      reportApp('输出失败');
      return code == 0 ? 1 : code;
    }
    if (code == 0 && !(appTestBudget?.acceptsSuccess ?? true)) {
      stderr.writeln('[$label] 没有已完成的业务用例或有效成功终态，不能判定为通过。');
      reportApp('协议证据不足');
      return 1;
    }
    reportApp(code == 0 ? '完成' : '子进程失败');
    if (code == 0) {
      stdout.writeln(
        '✅ [$label] 通过，耗时 ${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(1)} 秒。',
      );
    } else {
      stderr.writeln('❌ [$label] 失败，退出码：$code。');
    }
    return code;
  } on TimeoutException {
    closing = true;
    final pending = flushing;
    if (pending != null) {
      // 子进程与两条管道已结束，超时结论已确定。等待占用中的 sink 释放再报告。
      try {
        await pending.done.timeout(const Duration(seconds: 3));
      } catch (error) {
        void reportFailure(Stdout available) {
          available.writeln('❌ [$label] 已超时，日志刷新未确认：$error');
          reportApp('截止，输出刷新失败', target: available);
        }

        reportFailure(identical(pending.sink, stdout) ? stderr : stdout);
        return 124;
      }
    }
    final limit = appTestBudget?.deadline ?? timeout;
    final limitText = durationText(limit);
    final phase = appTestBudget == null
        ? ''
        : appTestBudget.firstBusinessTest == null
        ? '，等待首个业务测试'
        : '，业务测试与输出收尾';
    stderr.writeln(
      '❌ [$label] 超过 $limitText上限$phase（PID=${process.pid}，根进程退出：${rootExit ?? '未观测'}）。',
    );
    if (rootExit == null) {
      await _terminateProcessTree(process, exit, () => rootExit);
    } else if (!stdoutEof || !stderrEof) {
      stderr.writeln('根进程已退出但输出未排空，无法确认所有后代已终止。');
    }
    try {
      await Future.wait([
        output.cancel(),
        errors.cancel(),
      ]).timeout(const Duration(seconds: 3));
    } catch (error) {
      stderr.writeln('[$label] 输出订阅取消未确认：$error');
    }
    finish(stdoutDone);
    finish(stderrDone);
    reportApp('截止$phase');
    if (beepOnTimeout) await _playBeep();
    return 124;
  } catch (error) {
    closing = true;
    stderr.writeln('[$label] 进程或日志收尾失败：$error');
    if (rootExit == null) {
      await _terminateProcessTree(process, exit, () => rootExit);
    }
    try {
      await Future.wait([
        output.cancel(),
        errors.cancel(),
      ]).timeout(const Duration(seconds: 3));
    } catch (error) {
      stderr.writeln('[$label] 输出订阅取消未确认：$error');
    }
    finish(stdoutDone);
    finish(stderrDone);
    reportApp('进程或输出收尾失败');
    return rootExit == null || rootExit == 0 ? 1 : rootExit!;
  } finally {
    timer?.cancel();
  }
}

/// 基于当前脚本位置反推仓库根目录，避免调用目录偏移导致路径错乱。
Directory _resolveRepoRoot() {
  final scriptFile = File.fromUri(Platform.script);
  if (scriptFile.existsSync()) {
    return scriptFile.parent.parent.absolute;
  }
  return Directory.current.absolute;
}

/// 基于当前 Dart 可执行文件路径查找同源 Flutter SDK 的可执行文件。
String? _resolveFlutterExecutable() {
  final targetName = Platform.isWindows ? 'flutter.bat' : 'flutter';
  var current = File(Platform.resolvedExecutable).parent;

  for (var depth = 0; depth < 6; depth++) {
    final direct = File(_join(current.path, targetName));
    if (direct.existsSync()) return direct.path;
    final nestedBin = File(_join(current.path, 'bin/$targetName'));
    if (nestedBin.existsSync()) return nestedBin.path;
    final parent = current.parent;
    if (parent.path == current.path) break;
    current = parent;
  }
  return null;
}

/// 仅对本次启动且尚未观测退出的根进程尝试终止；不能把发送命令当作清理证据。
Future<void> _terminateProcessTree(
  Process process,
  Future<int> exit,
  int? Function() observedExit,
) async {
  if (observedExit() != null) return;
  var treeCommandSucceeded = false;
  if (Platform.isWindows) {
    Process? killer;
    try {
      killer = await Process.start('taskkill', [
        '/F',
        '/T',
        '/PID',
        '${process.pid}',
      ], mode: ProcessStartMode.inheritStdio);
      final code = await killer.exitCode.timeout(const Duration(seconds: 5));
      treeCommandSucceeded = code == 0;
      stderr.writeln('进程树终止命令实际退出：$code。');
    } catch (error) {
      killer?.kill();
      stderr.writeln('进程树终止命令未完成：$error');
    }
  }
  if (!treeCommandSucceeded && observedExit() == null) {
    final sent = process.kill(ProcessSignal.sigkill);
    stderr.writeln('根进程终止请求：$sent；未确认所有后代已终止。');
  }
  try {
    final code = await exit.timeout(const Duration(seconds: 3));
    stderr.writeln('根进程实际退出：$code。');
  } on TimeoutException {
    stderr.writeln('根进程退出未确认。');
  }
}

/// 在全量门禁结束或超时熔断时触发轻量提示音。
Future<void> _playBeep() async {
  if (Platform.isWindows) {
    try {
      await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        '[console]::beep(880,300)',
      ]);
      return;
    } catch (_) {}
  }
  stdout.write('\x07');
}

/// 跨平台拼接路径片段。
String _join(String base, String rel) {
  final cleanBase = base.replaceAll(RegExp(r'[\\/]+$'), '');
  final cleanRel = rel.replaceAll('/', Platform.pathSeparator);
  return '$cleanBase${Platform.pathSeparator}$cleanRel';
}

/// 计算相对仓库根的统一正斜杠路径。
String _relativePosix(String rootPath, String absPath) {
  final normRoot = rootPath
      .replaceAll('\\', '/')
      .replaceAll(RegExp(r'/+$'), '');
  final normAbs = absPath.replaceAll('\\', '/');
  if (normAbs.startsWith('$normRoot/')) {
    return normAbs.substring(normRoot.length + 1);
  }
  return normAbs;
}

/// 输出命令行使用说明。
void _printUsage() {
  stdout.writeln(
    '用法：dart run tool/verify.dart <guard|changed|analyze|test|build|all> [目标]\n'
    '  guard                  检查跨包单向边界、内部路径禁令、禁用依赖与车道白名单\n'
    '  changed [--plan] [--base 提交]  输出或执行按业务回归计划\n'
    '  analyze [包路径...]    静态分析全仓或指定包（90 秒超时）\n'
    '  test [包或测试路径...] 自动分流 dart test / flutter test（180 秒超时）\n'
    '  build                  在 apps/konata 下执行 Windows Debug 构建（240 秒超时）\n'
    '  all                    串行执行 guard -> analyze -> test -> build（完成提示音）',
  );
}
