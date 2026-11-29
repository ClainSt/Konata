import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:yaml/yaml.dart';

/// 真实语法树中的依赖指令，part 归属与普通引用分别验证。
typedef DirectiveReference = ({String uri, bool isPart});

List<DirectiveReference> extractDirectiveReferences(String source) {
  final unit = parseString(content: source).unit;
  final references = <DirectiveReference>[];
  void add(StringLiteral literal, {bool isPart = false}) {
    final uri = literal.stringValue;
    if (uri == null || uri.isEmpty) {
      throw const FormatException('依赖指令 URI 必须为非空字符串');
    }
    references.add((uri: uri, isPart: isPart));
  }

  for (final directive in unit.directives) {
    if (directive is UriBasedDirective) {
      add(directive.uri, isPart: directive is PartDirective);
    }
    if (directive is ImportDirective) {
      for (final config in directive.configurations) {
        add(config.uri);
      }
    } else if (directive is ExportDirective) {
      for (final config in directive.configurations) {
        add(config.uri);
      }
    } else if (directive is PartOfDirective) {
      final uri = directive.uri;
      if (uri != null) add(uri, isPart: true);
    }
  }
  return references;
}

/// 仅在实际代码记号中识别原生背景滤镜，避免注释与普通字符串误报。
bool containsDirectBackdropFilterReference(String source) {
  if (!source.contains('BackdropFilter')) return false;
  var token = parseString(content: source).unit.beginToken;
  while (!token.isEof) {
    if (token.lexeme == 'BackdropFilter' ||
        token.lexeme == 'RenderBackdropFilter') {
      return true;
    }
    token = token.next!;
  }
  return false;
}

/// 使用 YAML 映射解析声明，覆盖块式与行内语法。
Map<String, Object?> parseManifest(String source) {
  final document = loadYaml(source);
  if (document is! Map) {
    throw const FormatException('pubspec 必须是 YAML 映射');
  }
  return Map<String, Object?>.from(document);
}

/// 分区保留重复声明，避免开发依赖或覆盖项掩盖生产声明中的违规值。
Iterable<MapEntry<String, Object?>> dependencyDeclarations(
  Map<String, Object?> manifest, {
  bool includeDevDependencies = true,
  bool includeOverrides = false,
}) sync* {
  for (final key in [
    'dependencies',
    if (includeDevDependencies) 'dev_dependencies',
    if (includeOverrides) 'dependency_overrides',
  ]) {
    final section = manifest[key];
    if (section == null) continue;
    if (section is! Map) {
      throw FormatException('$key 必须是 YAML 映射');
    }
    yield* Map<String, Object?>.from(section).entries;
  }
}

Map<String, Object?> declaredDependencies(
  Map<String, Object?> manifest, {
  bool includeDevDependencies = true,
  bool includeOverrides = false,
}) => Map.fromEntries(
  dependencyDeclarations(
    manifest,
    includeDevDependencies: includeDevDependencies,
    includeOverrides: includeOverrides,
  ),
);

bool isRiverpodPackage(String name) => const {
  'riverpod',
  'flutter_riverpod',
  'hooks_riverpod',
  'riverpod_annotation',
}.contains(name);

bool isFlutterFrameworkPackage(String name) => const {
  'flutter',
  'flutter_test',
  'flutter_localizations',
  'integration_test',
  'flutter_riverpod',
  'hooks_riverpod',
  'flutter_hooks',
  'material_ui',
  'cupertino_ui',
}.contains(name);

bool isRestrictedFeaturePath(String path) =>
    path.contains('/lib/src/state/') ||
    path.contains('/lib/src/data/') ||
    path.contains('/lib/src/domain/');
