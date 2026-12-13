import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'state/source_scope_prefs.dart';
import 'state/source_scrape_controller.dart';
import 'state/sources_controller.dart';

/// `feature_sources` 对宿主及集成测试暴露的显式依赖集合。
final class FeatureSourcesDependencies {
  /// 构造媒体源业务包依赖对象。
  const FeatureSourcesDependencies({
    required this.databases,
    required this.storageRoot,
    required this.secureStorage,
    required this.diagnosticLog,
    required this.scopedPrefs,
    required this.domainEventBus,
    required this.navigator,
    required this.filePicker,
    required this.httpClient,
    required this.gatewayFactory,
    required this.photosStorage,
    required this.platform,
    this.autoStartOngoingWorksSync = true,
    this.listCloudAccountLocations,
    this.removeCloudAccountLocation,
    this.createCloudSignIn,
  });

  /// 三库合一持久化门面（主媒体库 + 用户态 + 缓存）。
  final KonataDatabaseBundle databases;

  /// 应用便携根路径服务。
  final StorageRootPort storageRoot;

  /// 受保护的系统级凭据存储。
  final SecureStoragePort secureStorage;

  /// 结构化诊断日志端口。
  final DiagnosticLogPort diagnosticLog;

  /// 分作用域配置存储。
  final ScopedPrefsStore scopedPrefs;

  /// 低频跨模块领域事件总线。
  final DomainEventBus domainEventBus;

  /// 全局导航动作抽象接口。
  final AppNavigator navigator;

  /// 跨端系统文件与目录选择器端口。
  final FilePickerPort filePicker;

  /// 受控 HTTP 客户端端口（含网络凭据与代理配置）。
  final KonataHttpClientPort httpClient;

  /// 跨协议只读媒体源网关工厂。
  final MediaSourceGatewayFactoryPort gatewayFactory;

  /// 本机艺术图管理存储。
  final PhotosStorage photosStorage;

  /// 当前运行平台类型（桌面 / 手机 / 平板）。
  final KonataPlatform platform;

  /// 是否开启应用生命周期驱动的连载巡检。
  final bool autoStartOngoingWorksSync;

  /// 本机已授权云盘根地址列表，不包含令牌或账号密码。
  final Future<List<({String location, String? maskedPhone})>> Function()?
  listCloudAccountLocations;

  /// 清除指定账号的本机授权，不删除媒体源及索引。
  final Future<void> Function(String location)? removeCloudAccountLocation;

  /// 可选已配置客户端的用户主动授权事务。
  final CloudAccountSignInPort Function(String? expectedLocation)?
  createCloudSignIn;
}

/// 媒体源业务包依赖注入根 `Provider`（必须由宿主 `ProviderScope` 覆盖提供）。
final featureSourcesDependenciesProvider = Provider<FeatureSourcesDependencies>(
  (ref) {
    throw UnimplementedError(
      'featureSourcesDependenciesProvider 必须由宿主 ProviderScope 注入覆盖',
    );
  },
);

/// 媒体源受保护凭据仓储 `Provider`。
final sourceCredentialStoreProvider = Provider<SourceCredentialStore>((ref) {
  final deps = ref.watch(featureSourcesDependenciesProvider);
  return SourceCredentialStore(storage: deps.secureStorage);
});

/// 媒体源管理核心控制器 `Provider`。
final sourcesControllerProvider = Provider<SourcesController>((ref) {
  final deps = ref.watch(featureSourcesDependenciesProvider);
  final credentials = ref.watch(sourceCredentialStoreProvider);
  final controller = SourcesController(
    databases: deps.databases,
    credentialStore: credentials,
    gatewayFactory: deps.gatewayFactory,
    eventBus: deps.domainEventBus,
    scopedPrefs: deps.scopedPrefs,
    diagnosticLog: deps.diagnosticLog,
  );
  ref.onDispose(controller.dispose);
  return controller;
});

/// 扫库与刮削任务编排控制器 `Provider`。
final sourceScrapeControllerProvider = Provider<SourceScrapeController>((ref) {
  final deps = ref.watch(featureSourcesDependenciesProvider);
  final controller = SourceScrapeController(
    databases: deps.databases,
    storageRoot: deps.storageRoot,
    scopedPrefs: deps.scopedPrefs,
    eventBus: deps.domainEventBus,
    httpClient: deps.httpClient,
    gatewayFactory: deps.gatewayFactory,
    photosStorage: deps.photosStorage,
    diagnosticLog: deps.diagnosticLog,
  );
  ref.onDispose(controller.dispose);
  return controller;
});

/// 实时订阅全部未删除媒体源列表的响应式流 `Provider`。
final mediaSourcesStreamProvider = StreamProvider<List<MediaSource>>((ref) {
  final controller = ref.watch(sourcesControllerProvider);
  return controller.watchSources();
});

/// 实时订阅各媒体源关联作品与物理文件统计摘要的响应式流 `Provider`。
final sourceStatsStreamProvider =
    StreamProvider.autoDispose<Map<String, SourceLibraryStats>>((ref) {
      final controller = ref.watch(sourcesControllerProvider);
      return controller.watchSourceStats();
    });

final _sourceMetadataStreamProvider =
    StreamProvider.autoDispose<Map<String, SourceScopeMetadata>>((ref) {
      final store = ref.watch(sourcesControllerProvider).scopedPrefs;
      return store?.watch(SourceScopePrefs.slice) ?? const Stream.empty();
    });

/// 可见卡片共享扫描记录，首帧和休眠转场同步读取一次。
final sourceMetadataProvider = Provider.autoDispose
    .family<Map<String, SourceScopeMetadata>, bool>((ref, active) {
      if (active) {
        final metadata = ref.watch(_sourceMetadataStreamProvider);
        if (!metadata.isLoading && metadata.hasValue) {
          return metadata.requireValue;
        }
      }
      final store = ref.watch(sourcesControllerProvider).scopedPrefs;
      return store?.read(SourceScopePrefs.slice) ?? const {};
    });

/// 可见卡片共用一条通知流，最后一张退出时释放。
final ignoredFolderIndexStreamProvider =
    StreamProvider.autoDispose<IgnoredFolderIndex>((ref) {
      return ref.watch(sourcesControllerProvider).watchIgnoredFolderIndex();
    });

/// 休眠和首帧共享同步读取入口，防止滚回已加载的卡片时标签短暂消失。
final ignoredFolderIndexProvider = Provider.autoDispose
    .family<IgnoredFolderIndex, bool>((ref, active) {
      if (active) {
        final folders = ref.watch(ignoredFolderIndexStreamProvider);
        if (!folders.isLoading && folders.hasValue) return folders.requireValue;
      }
      return ref.watch(sourcesControllerProvider).ignoredFolderIndex();
    });

/// 查询指定媒体源下全部忽略目录列表的响应式流 `Provider`。
final ignoredFoldersStreamProvider = StreamProvider.autoDispose
    .family<List<String>, String>((ref, sourceId) {
      final controller = ref.watch(sourcesControllerProvider);
      return controller.watchIgnoredFolders(sourceId);
    });
