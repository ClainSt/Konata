import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'architecture_guard.dart';

/// Konata v3 多包工作区统一门禁与增量验证运行器（语法树与 YAML 解析仅用于开发门禁）。
///
/// 支持子命令：
/// - `guard`：校验跨包单向 DAG、内部路径禁令、禁用依赖与车道写权限白名单
/// - `changed`：仅对当前改动及受影响包执行 `guard + analyze + test`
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
      exitCode = await _runChanged(repoRoot);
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
    for (final path in changedFiles) {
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

/// 仅对当前改动及直接下游受影响包执行 `guard -> analyze -> test`。
Future<int> _runChanged(Directory repoRoot) async {
  final guardCode = await runArchitectureGuard(repoRoot);
  if (guardCode != 0) return guardCode;

  final packages = _discoverWorkspacePackages(repoRoot);
  final Set<String> changedFiles;
  try {
    changedFiles = await _collectChangedPaths(repoRoot, baseRef: 'main');
  } catch (error) {
    stderr.writeln('无法确定增量验证范围：$error');
    return 1;
  }
  if (changedFiles.isEmpty) {
    stdout.writeln('✅ [增量验证 (changed)] 未检测到待验证改动文件。');
    return 0;
  }

  final affected = <String>{};
  var rootConfigTouched = false;
  var toolTouched = false;
  for (final rel in changedFiles) {
    if (const {
      'pubspec.yaml',
      'pubspec.lock',
      'pubspec_overrides.yaml',
      'analysis_options.yaml',
    }.contains(rel)) {
      rootConfigTouched = true;
    }
    if (rel.startsWith('tool/')) toolTouched = true;
    for (final pkg in packages) {
      if (rel == pkg.relPath || rel.startsWith('${pkg.relPath}/')) {
        affected.add(pkg.name);
      }
    }
  }

  if (rootConfigTouched) {
    affected.addAll(packages.map((p) => p.name));
  } else {
    // 若底座或引擎变动，连带将直接依赖它的包纳入回归范围。
    final directSeeds = Set<String>.from(affected);
    for (final pkg in packages) {
      if (pkg.dependencies.any(directSeeds.contains)) {
        affected.add(pkg.name);
      }
    }
  }

  final verifyTools = rootConfigTouched || toolTouched;
  if (affected.isEmpty && !verifyTools) {
    stdout.writeln('✅ [增量验证 (changed)] 仅改动非工作区包文件，边界守门已通过。');
    return 0;
  }

  final targetPackages = packages
      .where((p) => affected.contains(p.name))
      .toList();
  stdout.writeln(
    '==> [增量验证 (changed)] 受影响包：${targetPackages.map((p) => p.name).join(', ')}',
  );

  final analyzeCode = await _runAnalyze(repoRoot, [
    ...targetPackages.map((p) => p.relPath),
    if (verifyTools) 'tool',
  ]);
  if (analyzeCode != 0) return analyzeCode;

  return _runTest(repoRoot, [
    ...targetPackages.map((p) => p.relPath),
    if (verifyTools) 'tool/verify_guard_test.dart',
  ]);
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
  return _runProcessStep(
    executable: dartBin,
    arguments: analyzeArgs,
    workingDirectory: repoRoot.path,
    label: '静态代码分析 (analyze)',
    timeout: const Duration(seconds: 90),
  );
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
    final guardTestCode = await _runProcessStep(
      executable: dartBin,
      arguments: ['test', 'tool/verify_guard_test.dart'],
      workingDirectory: repoRoot.path,
      label: '架构守卫回归测试',
      timeout: const Duration(seconds: 90),
    );
    if (guardTestCode != 0) return guardTestCode;
  }

  final invocations = <({_WorkspacePackage pkg, List<String> extraArgs})>[];

  if (targets.isEmpty) {
    for (final pkg in packages) {
      if (Directory(_join(pkg.absPath, 'test')).existsSync()) {
        invocations.add((pkg: pkg, extraArgs: const []));
      }
    }
  } else {
    for (final normalized in normalizedTargets) {
      if (isGuardTarget(normalized)) continue;
      final matched = _matchPackageForTarget(packages, normalized);
      if (matched == null) {
        stderr.writeln('错误：无法将测试目标 `$normalized` 归属到任何工作区包。');
        return 64;
      }
      if (normalized == matched.relPath || normalized == matched.name) {
        if (Directory(_join(matched.absPath, 'test')).existsSync()) {
          invocations.add((pkg: matched, extraArgs: const []));
        }
      } else {
        final subPath = normalized.startsWith('${matched.relPath}/')
            ? normalized.substring(matched.relPath.length + 1)
            : normalized;
        invocations.add((pkg: matched, extraArgs: [subPath]));
      }
    }
  }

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
    final code = await _runProcessStep(
      executable: bin,
      arguments: ['test', ...item.extraArgs],
      workingDirectory: item.pkg.absPath,
      label: label,
      timeout: const Duration(seconds: 180),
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

  return _runProcessStep(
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
Future<Set<String>> _collectChangedPaths(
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
  return changed;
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

/// 启动子进程并实时透传输出，超时后强制终止整棵子进程树防止锁文件残留。
Future<int> _runProcessStep({
  required String executable,
  required List<String> arguments,
  required String workingDirectory,
  required String label,
  required Duration timeout,
}) async {
  stdout.writeln(
    '==> [$label] ($workingDirectory) 执行：${arguments.join(' ')}（超时上限 ${timeout.inSeconds} 秒）',
  );
  final stopwatch = Stopwatch()..start();

  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    runInShell: Platform.isWindows && executable.toLowerCase().endsWith('.bat'),
  );

  final stdoutDone = Completer<void>();
  final stderrDone = Completer<void>();

  process.stdout.listen(
    stdout.add,
    onDone: () {
      if (!stdoutDone.isCompleted) stdoutDone.complete();
    },
    onError: (_) {
      if (!stdoutDone.isCompleted) stdoutDone.complete();
    },
  );
  process.stderr.listen(
    stderr.add,
    onDone: () {
      if (!stderrDone.isCompleted) stderrDone.complete();
    },
    onError: (_) {
      if (!stderrDone.isCompleted) stderrDone.complete();
    },
  );

  var timedOut = false;
  final timer = Timer(timeout, () {
    timedOut = true;
    unawaited(_terminateProcessTree(process));
  });

  final code = await process.exitCode;
  timer.cancel();
  await Future.wait([stdoutDone.future, stderrDone.future]);
  await stdout.flush();
  await stderr.flush();
  stopwatch.stop();

  if (timedOut) {
    stderr.writeln(
      '❌ [$label] 超过 ${timeout.inSeconds} 秒上限，已强杀子进程树 (PID=${process.pid})。',
    );
    await _playBeep();
    return 124;
  }

  if (code == 0) {
    stdout.writeln(
      '✅ [$label] 通过，耗时 ${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(1)} 秒。',
    );
  } else {
    stderr.writeln('❌ [$label] 失败，退出码：$code。');
  }
  return code;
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

/// 在 Windows 下使用 `taskkill /F /T` 彻底结束整棵子进程树。
Future<void> _terminateProcessTree(Process process) async {
  if (Platform.isWindows) {
    try {
      await Process.run('taskkill', ['/F', '/T', '/PID', '${process.pid}']);
      return;
    } catch (_) {
      // 兜底交由原生信号终止。
    }
  }
  process.kill(ProcessSignal.sigkill);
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
    '  changed                仅对改动及受影响包执行 guard -> analyze -> test\n'
    '  analyze [包路径...]    静态分析全仓或指定包（90 秒超时）\n'
    '  test [包或测试路径...] 自动分流 dart test / flutter test（180 秒超时）\n'
    '  build                  在 apps/konata 下执行 Windows Debug 构建（240 秒超时）\n'
    '  all                    串行执行 guard -> analyze -> test -> build（完成提示音）',
  );
}
