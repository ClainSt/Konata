import 'package:feature_detail/feature_detail.dart';
import 'package:feature_history/feature_history.dart';
import 'package:feature_library/feature_library.dart';
import 'package:feature_lyrics/feature_lyrics.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:feature_sources/feature_sources.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// Konata v3 全仓按字母序显式注册的 11 大业务模块清单。
final List<FeatureManifest> registeredFeatureManifests = <FeatureManifest>[
  featureDetailManifest,
  featureHistoryManifest,
  featureLibraryManifest,
  featureLyricsManifest,
  featurePlayerAudioManifest,
  featurePlayerVideoManifest,
  featureScanViewerManifest,
  featureSettingsManifest,
  featureSourcesManifest,
  featureSyncManifest,
  featureTrackerSyncManifest,
];

/// 按运行期数据库、配置与网络实例构造完整全仓业务模块清单（严格保持字母序）。
List<FeatureManifest> buildRegisteredFeatureManifests({
  required KonataDatabaseBundle databases,
  ScopedPrefsStore? scopedPrefs,
  KonataHttpClientPort? httpClient,
}) {
  return [
    for (final manifest in registeredFeatureManifests)
      if (identical(manifest, featureLyricsManifest))
        createFeatureLyricsManifest(
          databases: databases,
          httpClient: httpClient,
        )
      else if (identical(manifest, featureScanViewerManifest))
        createFeatureScanViewerManifest(databases: databases)
      else if (scopedPrefs != null && identical(manifest, featureSyncManifest))
        createFeatureSyncManifest(
          databases: databases,
          scopedPrefs: scopedPrefs,
        )
      else
        manifest,
  ];
}

/// 声明式扩展点聚合器（统一按当前平台过滤并按权重排序汇总 7 大扩展点）。
final class FeatureRegistry {
  /// 基于显式清单列表构造扩展点聚合器，并校验清单按 `id` 严格字母序且无重名。
  FeatureRegistry(List<FeatureManifest> manifests)
    : manifests = List<FeatureManifest>.unmodifiable(manifests) {
    _assertSortedAndUnique(this.manifests);
  }

  /// 创建默认主应用静态清单聚合器。
  factory FeatureRegistry.defaults() =>
      FeatureRegistry(registeredFeatureManifests);

  /// 创建绑定指定运行期上下文的动态清单聚合器（支撑详情页标签动态显隐与完整同步切片聚合）。
  factory FeatureRegistry.forRuntime({
    required KonataDatabaseBundle databases,
    ScopedPrefsStore? scopedPrefs,
    KonataHttpClientPort? httpClient,
  }) => FeatureRegistry(
    buildRegisteredFeatureManifests(
      databases: databases,
      scopedPrefs: scopedPrefs,
      httpClient: httpClient,
    ),
  );

  /// 仅传数据库实例构造运行期清单聚合器。
  factory FeatureRegistry.forDatabases(KonataDatabaseBundle databases) =>
      FeatureRegistry.forRuntime(databases: databases);

  /// 已注册的全部业务模块清单（严格字母序）。
  final List<FeatureManifest> manifests;

  /// 挂载当前平台已注册的应用生命周期任务。
  Widget wrapRuntime(KonataPlatform platform, Widget child) {
    for (final manifest in manifests.reversed) {
      final wrap = manifest.wrapRuntime;
      if (wrap == null || !manifest.isSupportedOn(platform)) continue;
      final wrapped = wrap(child);
      if (wrapped is! Widget) {
        throw StateError('功能运行时必须返回组件：${manifest.id}');
      }
      child = wrapped;
    }
    return child;
  }

  /// 查询指定标识的模块是否已注册。
  bool containsFeature(String featureId) =>
      manifests.any((manifest) => manifest.id == featureId);

  /// 收集指定运行平台支持的顶层主导航分区（按 `order` 升序）。
  List<NavSectionContribution> navSectionsFor(KonataPlatform platform) {
    final items = <NavSectionContribution>[
      for (final manifest in manifests)
        if (manifest.isSupportedOn(platform))
          for (final section in manifest.navSections)
            if (section.isSupportedOn(platform)) section,
    ]..sort((a, b) => a.order.compareTo(b.order));
    return List<NavSectionContribution>.unmodifiable(items);
  }

  /// 收集指定运行平台支持的设置分区（按 `order` 升序）。
  List<SettingsSectionContribution> settingsSectionsFor(
    KonataPlatform platform,
  ) {
    final items = <SettingsSectionContribution>[
      for (final manifest in manifests)
        if (manifest.isSupportedOn(platform))
          for (final section in manifest.settingsSections)
            if (section.isSupportedOn(platform)) section,
    ]..sort((a, b) => a.order.compareTo(b.order));
    return List<SettingsSectionContribution>.unmodifiable(items);
  }

  /// 收集指定运行平台支持的作品详情页标签页（按 `order` 升序）。
  List<DetailTabContribution> detailTabsFor(KonataPlatform platform) {
    final items = <DetailTabContribution>[
      for (final manifest in manifests)
        if (manifest.isSupportedOn(platform))
          for (final tab in manifest.detailTabs)
            if (tab.isSupportedOn(platform)) tab,
    ]..sort((a, b) => a.order.compareTo(b.order));
    return List<DetailTabContribution>.unmodifiable(items);
  }

  /// 收集指定运行平台支持的作品详情页动作（按 `order` 升序）。
  List<DetailActionContribution> detailActionsFor(KonataPlatform platform) {
    final items = <DetailActionContribution>[
      for (final manifest in manifests)
        if (manifest.isSupportedOn(platform))
          for (final action in manifest.detailActions)
            if (action.isSupportedOn(platform)) action,
    ]..sort((a, b) => a.order.compareTo(b.order));
    return List<DetailActionContribution>.unmodifiable(items);
  }

  /// 收集指定运行平台与媒体模式支持的播放器侧栏面板（按 `order` 升序）。
  List<PlayerSidePanelContribution> playerSidePanelsFor(
    KonataPlatform platform,
    PlayerMediaMode mode,
  ) {
    final items = <PlayerSidePanelContribution>[
      for (final manifest in manifests)
        if (manifest.isSupportedOn(platform))
          for (final panel in manifest.playerSidePanels)
            if (panel.isSupportedOn(platform, mode)) panel,
    ]..sort((a, b) => a.order.compareTo(b.order));
    return List<PlayerSidePanelContribution>.unmodifiable(items);
  }

  /// 收集指定运行平台注册的全部外部数据提供者（按 `priority` 升序）。
  List<DataProviderContribution> dataProvidersFor(KonataPlatform platform) {
    final items = <DataProviderContribution>[
      for (final manifest in manifests)
        if (manifest.isSupportedOn(platform)) ...manifest.dataProviders,
    ]..sort((a, b) => a.priority.compareTo(b.priority));
    return List<DataProviderContribution>.unmodifiable(items);
  }

  /// 收集指定运行平台注册的第三方追番进度同步提供者。
  List<ProgressTrackerProvider> progressTrackersFor(KonataPlatform platform) {
    final providers = dataProvidersFor(platform);
    return List<ProgressTrackerProvider>.unmodifiable(<ProgressTrackerProvider>[
      for (final item in providers)
        if (item is ProgressTrackerProviderContribution) item.provider,
    ]);
  }

  /// 收集指定运行平台注册的同步与备份切片贡献者。
  List<SyncSliceContributor<Object?>> syncSlicesFor(KonataPlatform platform) {
    final items = <SyncSliceContributor<Object?>>[
      for (final manifest in manifests)
        if (manifest.isSupportedOn(platform)) ...manifest.syncSlices,
    ];
    return List<SyncSliceContributor<Object?>>.unmodifiable(items);
  }

  static void _assertSortedAndUnique(List<FeatureManifest> list) {
    String? previousId;
    for (final manifest in list) {
      final currentId = manifest.id.trim();
      if (currentId.isEmpty) {
        throw ArgumentError('FeatureManifest.id 不能为空');
      }
      if (previousId != null) {
        final cmp = previousId.compareTo(currentId);
        if (cmp == 0) {
          throw ArgumentError('存在重复注册的 FeatureManifest.id: `$currentId`');
        }
        if (cmp > 0) {
          throw ArgumentError(
            'FeatureManifest 清单必须按字母序注册：`$previousId` 不得排在 `$currentId` 之前',
          );
        }
      }
      previousId = currentId;
    }
  }
}
