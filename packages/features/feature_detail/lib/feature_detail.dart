/// Konata v3 番剧作品详情、剧集与特典编排及元数据精修特性包唯一公开出口。
///
/// 严禁跨包导入本包 `src/` 目录及以下任何文件；所有外部调用方与组装根统一导入本出口。
library;

export 'src/data_exports.dart';
export 'src/dialogs_exports.dart';
export 'src/manifest.dart' show featureDetailManifest;
export 'src/providers.dart'
    show
        FeatureDetailDependencies,
        detailBangumiServiceProvider,
        detailClearLogoResolverProvider,
        detailDisplayPreferencesProvider,
        detailDisplayPreferencesStoreProvider,
        detailExternalVideoProvider,
        detailFanartCacheProvider,
        detailFanartCircuitBreakerProvider,
        detailFanartServiceProvider,
        detailLibraryRepositoryProvider,
        detailManagedImageLoaderProvider,
        detailScrapePipelineProvider,
        detailTmdbServiceProvider,
        detailWorkActionsServiceProvider,
        featureDetailDependenciesProvider,
        mainEpisodeFrameExtractorProvider,
        workArtworkOptionsServiceProvider,
        workDetailControllerProvider;
export 'src/state/detail_supplementary_view_data.dart'
    show DetailMainSeasonGroup, DetailSupplementaryHelper, WorkDetailBundle;
export 'src/state/work_detail_controller.dart' show WorkDetailController;
export 'src/state/work_rescrape_state.dart'
    show WorkRescrapeFailed, WorkRescrapeIdle, WorkRescrapeRunning, WorkRescrapeState, WorkRescrapeSucceeded;
export 'src/views_exports.dart';
