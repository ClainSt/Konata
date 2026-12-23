part of 'sync_models.dart';

/// WebDAV 多设备分片同步配置（非敏感参数存 `ScopedPrefsStore`，密码严格存 `SecureStoragePort`）。
final class WebDavSyncConfig {
  /// 默认远端同步子目录名。
  static const String defaultRemoteDir = 'konata-sync';

  /// 可选的后台定时同步间隔预设（分钟；`0` 表示关闭定时轮询）。
  static const List<int> allowedAutoSyncIntervalsMinutes = <int>[0, 3, 5, 10, 15, 30, 60, 120];

  /// 规范化定时同步间隔分钟数。
  static int normalizeIntervalMinutes(int minutes) => minutes <= 0 ? 0 : minutes;

  /// 将定时同步间隔格式化为中文标签。
  static String formatIntervalLabel(int minutes) {
    final normalized = normalizeIntervalMinutes(minutes);
    if (normalized == 0) return '关闭（仅手动或事件触发）';
    if (normalized % 60 == 0) {
      return '每 ${normalized ~/ 60} 小时';
    }
    return '每 $normalized 分钟';
  }

  /// 创建 WebDAV 同步配置实体。
  const WebDavSyncConfig({
    this.enabled = false,
    this.baseUrl = '',
    this.remoteDir = defaultRemoteDir,
    this.username = '',
    this.password = '',
    this.autoSyncOnStartup = false,
    this.autoSyncOnPlaybackStop = false,
    this.autoSyncIntervalMinutes = 0,
    this.selectedSliceIds,
  });

  /// 是否启用 WebDAV 自动或一键同步。
  final bool enabled;

  /// WebDAV 服务基础地址。
  final String baseUrl;

  /// 远端同步工作目录。
  final String remoteDir;

  /// 可选登录用户名。
  final String username;

  /// 仅驻留内存与安全存储的登录密码（严禁落入偏好表与同步文件）。
  final String password;

  /// 是否在启动时自动同步。
  final bool autoSyncOnStartup;

  /// 是否在停播后静默上传进度。
  final bool autoSyncOnPlaybackStop;

  /// 后台定时同步周期（分钟，`0` 表示关闭）。
  final int autoSyncIntervalMinutes;

  /// 勾选参与同步的切片标识集合；为空时表示同步全部已注册切片。
  final Set<String>? selectedSliceIds;

  /// 服务器地址不允许内嵌认证、查询或可能被多次解码的路径。
  Uri? get validatedBaseUri {
    final raw = baseUrl.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.trim().isEmpty ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    if (RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(raw)) return null;
    final pathStart = raw.indexOf('/', raw.indexOf('://') + 3);
    if (pathStart >= 0) {
      // URI 解析会消除点目录，先核验原始路径中的点目录及其转义写法。
      final dotSegment = RegExp(r'^(?:\.|%2e){1,2}$', caseSensitive: false);
      if (raw.substring(pathStart).split('/').any(dotSegment.hasMatch)) {
        return null;
      }
    }
    try {
      return uri.pathSegments.every(isSafePathSegment) ? uri : null;
    } on FormatException {
      return null;
    }
  }

  /// 服务器地址是否合法。
  bool get hasValidServerUrl => validatedBaseUri != null;

  /// 路径片段不得引入上级目录、分隔符、控制字符或歧义转义。
  static bool isSafePathSegment(String segment) =>
      segment != '.' &&
      segment != '..' &&
      !RegExp(r'[\x00-\x1f\x7f/\\]').hasMatch(segment) &&
      !RegExp(r'%[0-9a-fA-F]{2}').hasMatch(segment);

  /// 归一化后的远端同步目录相对路径。
  String get normalizedRemoteDir {
    final trimmed = SyncSanitizer.normalizeRelativePath(remoteDir);
    return trimmed.isEmpty ? defaultRemoteDir : trimmed;
  }

  /// 验证归一化后的同步目录，保存与传输共用此边界。
  List<String>? get validatedRemoteSegments {
    final segments = normalizedRemoteDir.split('/').where((s) => s.isNotEmpty).toList();
    return segments.every(isSafePathSegment) ? segments : null;
  }

  /// 基于 [availableSliceIds] 解析当前生效的勾选切片集合。
  Set<String> resolveActiveSliceIds(Iterable<String> availableSliceIds) {
    final available = availableSliceIds.toSet();
    final configured = selectedSliceIds;
    if (configured == null) return available;
    return configured.where(available.contains).toSet();
  }

  /// 复制并修改指定配置项。
  WebDavSyncConfig copyWith({
    bool? enabled,
    String? baseUrl,
    String? remoteDir,
    String? username,
    String? password,
    bool? autoSyncOnStartup,
    bool? autoSyncOnPlaybackStop,
    int? autoSyncIntervalMinutes,
    Set<String>? selectedSliceIds,
    bool clearSelectedSliceIds = false,
  }) {
    return WebDavSyncConfig(
      enabled: enabled ?? this.enabled,
      baseUrl: baseUrl ?? this.baseUrl,
      remoteDir: remoteDir ?? this.remoteDir,
      username: username ?? this.username,
      password: password ?? this.password,
      autoSyncOnStartup: autoSyncOnStartup ?? this.autoSyncOnStartup,
      autoSyncOnPlaybackStop: autoSyncOnPlaybackStop ?? this.autoSyncOnPlaybackStop,
      autoSyncIntervalMinutes: normalizeIntervalMinutes(autoSyncIntervalMinutes ?? this.autoSyncIntervalMinutes),
      selectedSliceIds: clearSelectedSliceIds ? null : (selectedSliceIds ?? this.selectedSliceIds),
    );
  }
}

/// WebDAV `manifest.json` 中单个设备单切片分片的水位描述条目。
final class WebDavSliceWatermark {
  /// 创建分片水位描述条目。
  const WebDavSliceWatermark({
    required this.sliceId,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.schemaVersion,
    required this.updatedAtMs,
    required this.shardPath,
    required this.sha256,
  });

  /// 切片稳定标识。
  final String sliceId;

  /// 来源设备标识。
  final String deviceId;

  /// 来源设备名称。
  final String deviceName;

  /// 来源平台名称。
  final String platform;

  /// 切片结构版本号。
  final int schemaVersion;

  /// 最近更新时间戳（UTC 毫秒）。
  final int updatedAtMs;

  /// 相对同步根目录的 `.json.gz` 路径（新写入为内容版本路径，兼容读取已有 v2 固定路径）。
  final String shardPath;

  /// 切片主体的确定性 `SHA-256` 校验和。
  final String sha256;

  /// 构造清单索引复合键。
  String get compositeKey => '$sliceId::$deviceId';

  /// 序列化为 JSON 对象。
  Map<String, Object?> toJson() => <String, Object?>{
    'sliceId': sliceId,
    'deviceId': deviceId,
    'deviceName': deviceName,
    'platform': platform,
    'schemaVersion': schemaVersion,
    'updatedAtMs': updatedAtMs,
    'shardPath': shardPath,
    'sha256': sha256,
  };

  /// 从 JSON 字典还原分片水位条目。
  factory WebDavSliceWatermark.fromJson(Map<String, Object?> json) {
    return WebDavSliceWatermark(
      sliceId: (json['sliceId'] ?? '').toString().trim(),
      deviceId: (json['deviceId'] ?? '').toString().trim(),
      deviceName: (json['deviceName'] ?? '').toString(),
      platform: (json['platform'] ?? '').toString(),
      schemaVersion: (json['schemaVersion'] as num?)?.toInt() ?? 1,
      updatedAtMs: (json['updatedAtMs'] as num?)?.toInt() ?? 0,
      shardPath: (json['shardPath'] ?? '').toString().trim(),
      sha256: (json['sha256'] ?? '').toString().trim(),
    );
  }
}

/// WebDAV 远端总清单（`manifest.json`）：按 `(sliceId, deviceId)` 索引切片分片。
final class WebDavSyncManifest {
  /// 当前清单格式版本号。
  static const int currentSchemaVersion = 2;

  /// 创建远端同步清单。
  const WebDavSyncManifest({
    this.schemaVersion = currentSchemaVersion,
    this.slices = const <String, WebDavSliceWatermark>{},
  });

  /// 清单结构版本号。
  final int schemaVersion;

  /// 按 `<sliceId>::<deviceId>` 索引的全部切片分片水位。
  final Map<String, WebDavSliceWatermark> slices;

  /// 按切片与设备精确查找水位条目。
  WebDavSliceWatermark? findEntry(String sliceId, String deviceId) => slices['$sliceId::$deviceId'];

  /// 返回除本机外属于指定切片的全部远端分片水位。
  List<WebDavSliceWatermark> remoteEntriesForSlice({required String sliceId, required String localDeviceId}) {
    final result = <WebDavSliceWatermark>[
      for (final entry in slices.values)
        if (entry.sliceId == sliceId && entry.deviceId != localDeviceId) entry,
    ]..sort((a, b) => a.updatedAtMs.compareTo(b.updatedAtMs));
    return List<WebDavSliceWatermark>.unmodifiable(result);
  }

  /// 更新或追加指定分片水位并返回新清单。
  WebDavSyncManifest withEntry(WebDavSliceWatermark watermark) {
    final next = Map<String, WebDavSliceWatermark>.of(slices)..[watermark.compositeKey] = watermark;
    return WebDavSyncManifest(schemaVersion: schemaVersion, slices: next);
  }

  /// 序列化为 JSON 对象。
  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'slices': <String, Object?>{for (final entry in slices.entries) entry.key: entry.value.toJson()},
  };

  /// 严格解析当前清单，拒绝旧版或损坏数据，避免后续上传覆盖远端记录。
  factory WebDavSyncManifest.fromJson(Map<String, Object?> json) {
    if (json['schemaVersion'] != currentSchemaVersion) {
      throw const FormatException('远端同步清单版本不兼容，请使用独立同步目录');
    }
    final rawSlices = json['slices'];
    if (rawSlices is! Map) {
      throw const FormatException('远端同步清单缺少有效的 slices');
    }
    final map = <String, WebDavSliceWatermark>{};
    for (final entry in rawSlices.entries) {
      final raw = entry.value;
      if (raw is! Map || raw['schemaVersion'] is! int || raw['updatedAtMs'] is! int) {
        throw const FormatException('远端同步清单分片结构无效');
      }
      final wm = WebDavSliceWatermark.fromJson(SyncSanitizer.coerceStringKeyMap(raw));
      if (wm.sliceId.isEmpty ||
          wm.deviceId.isEmpty ||
          wm.shardPath.isEmpty ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(wm.sha256) ||
          entry.key != wm.compositeKey ||
          map.containsKey(wm.compositeKey)) {
        throw const FormatException('远端同步清单分片水位无效');
      }
      map[wm.compositeKey] = wm;
    }
    return WebDavSyncManifest(slices: Map<String, WebDavSliceWatermark>.unmodifiable(map));
  }
}
