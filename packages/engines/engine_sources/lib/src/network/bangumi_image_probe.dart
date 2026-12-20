import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';

import 'domain_cooldown_registry.dart';

/// 仅测试封面链路，条目换图时向官方接口索取新路径，不改变正常刮削的缺图处理。
Future<ConnectivityReport> probeBangumiImage(
  KonataHttpClientPort client, {
  required bool Function() isCurrent,
  Duration primaryTimeout = const Duration(seconds: 4),
  Duration backupTimeout = const Duration(seconds: 6),
}) async {
  const official = KonataNetworkConfig.defaultBangumiImageBase;
  final backup = client.config.normalizedBangumiBackupImageBase;
  final uri = Uri.tryParse(backup);
  final hasBackup =
      uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty && backup != official;
  var path = '/r/100/pic/cover/l/c4/ca/1_d2tF2.jpg';
  var refreshed = false;
  final failures = <String>[];
  final watch = Stopwatch()..start();
  for (final base in [official, if (hasBackup) backup]) {
    final viaBackup = base != official;
    final label = viaBackup ? '备用' : '官方';
    final timeout = viaBackup || !hasBackup ? backupTimeout : primaryTimeout;
    while (isCurrent()) {
      final target = Uri.parse('$base$path');
      final timer = Stopwatch()..start();
      String? failure;
      try {
        final response = await client.getWithFallback(
          target,
          headers: const {'Accept': 'image/*,*/*'},
          priority: RequestPriority.interactive,
          retryOnRateLimit: false,
          timeoutOverride: timeout,
        );
        if (!isCurrent()) break;
        final status = response.statusCode;
        if (status == 404 && !refreshed) {
          refreshed = true;
          final latest = await _currentCoverPath(client, primaryTimeout);
          if (latest != null && latest != path) {
            path = latest;
            continue;
          }
        }
        if (status != 200) {
          failure = 'HTTP $status';
        } else if (response.bodyBytes.isEmpty ||
            !(response.headers['content-type'] ?? '').toLowerCase().startsWith('image/')) {
          failure = '未返回图片';
        }
      } on Exception {
        failure = '请求失败';
      }
      if (!isCurrent()) break;
      if (failure == null) {
        final ms = timer.elapsedMilliseconds;
        return ConnectivityReport(
          reachable: true,
          latencyMs: ms,
          usedBackup: viaBackup,
          resolvedAddress: NetworkErrorSanitizer.redactSecrets(target.toString()),
          statusSummary: viaBackup ? '${failures.first}，备用连通 (${ms}ms)' : '官方直连成功 (${ms}ms)',
        );
      }
      failures.add('$label$failure');
      break;
    }
    if (!isCurrent()) break;
  }
  final message = isCurrent() ? failures.join('，') : '本次测试已取消';
  return ConnectivityReport(
    reachable: false,
    latencyMs: watch.elapsedMilliseconds,
    usedBackup: failures.length > 1,
    errorMessage: message,
    statusSummary: message,
  );
}

Future<String?> _currentCoverPath(KonataHttpClientPort client, Duration timeout) async {
  try {
    final response = await client.getWithFallback(
      Uri.parse('${KonataNetworkConfig.defaultBangumiApiBase}/subjects/1'),
      headers: const {
        'User-Agent': 'ClainSt/Konata (+https://github.com/ClainSt/Konata)',
        'Accept': 'application/json',
      },
      priority: RequestPriority.interactive,
      retryOnRateLimit: false,
      timeoutOverride: timeout,
    );
    if (response.statusCode != 200) return null;
    if (jsonDecode(response.body) case {'images': {'grid': final String grid}}) {
      final image = Uri.tryParse(grid);
      if (image != null &&
          image.scheme == 'https' &&
          image.host.isNotEmpty &&
          image.origin == KonataNetworkConfig.defaultBangumiImageBase &&
          RegExp(r'^/r/\d+/pic/cover/[a-z]/[a-f0-9]{2}/[a-f0-9]{2}/1_[\w-]+\.\w+$').hasMatch(image.path)) {
        return image.path;
      }
    }
  } on Exception {
    // 接口不可用时仍可用原缩略图测试备用服务器。
    return null;
  }
  return null;
}
