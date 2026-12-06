import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'detail_owned_composed_material.dart';

/// 是否为本次应用启用宽详情材质实验，常规包默认不启用。
final wideDetailMaterialOptInProvider = Provider<bool>(
  (ref) => const bool.fromEnvironment('KONATA_DETAIL_OWNED_MATERIAL'),
);

/// 由持有详情的应用使用真实资源键加载，测试可替换异步来源。
final wideDetailMaterialLoaderProvider =
    Provider<Future<ui.FragmentProgram?> Function(String)>(
      (ref) => ui.FragmentProgram.fromAsset,
    );

/// 一个应用容器共享一次加载，成功或失败都缓存，不随详情路由销毁。
///
/// 页面只在前台且具备全部条件时订阅。此处没有页面回调或图像句柄。
final wideDetailMaterialProgramProvider = FutureProvider<ui.FragmentProgram?>((
  ref,
) async {
  final load = ref.read(wideDetailMaterialLoaderProvider);
  try {
    return await load(DetailOwnedComposedMaterial.assetKey);
  } on Object {
    // 资源缺失、编译产物或运行时不可用均保留旧按钮，不启动自动重试。
    return null;
  }
});
