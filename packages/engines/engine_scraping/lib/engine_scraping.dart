/// Konata v3 番剧解析、合集拆簇与多源刮削引擎唯一公开出口。
///
/// 严禁跨包导入本包内部路径；所有调用方统一导入本文件。
library;

export 'package:engine_sources/engine_sources.dart'
    show ConnectivityReport, DomainCooldownRegistry, KonataHttpClient, PriorityHttpScheduler, TmdbHttpClient;
export 'package:konata_contracts/konata_contracts.dart'
    show
        ArtworkRef,
        ArtworkSlot,
        ArtworkSource,
        AssetKind,
        EpisodeCategory,
        ExtraKind,
        KonataHttpClientPort,
        KonataHttpResponse,
        KonataNetworkConfig,
        LocalCustomArtworkRef,
        MediaSourceKind,
        ParsedSeasonTitle,
        ProxyMode,
        RateLimitedHttpException,
        RemoteArtworkRef,
        RequestPriority,
        ScrapeStatus,
        SeasonNumberParser,
        SupplementaryAssetScope,
        SystemProxyResolver,
        TmdbCredentialKind,
        TmdbMediaType,
        TmdbNetworkConfig;

export 'src/formatting/image_header_parser.dart';
export 'src/formatting/video_frame_selector.dart';
export 'src/matching/directory_grouper.dart';
export 'src/matching/episode_remapper.dart';
export 'src/matching/season_zero_main_matcher.dart';
export 'src/matching/supplementary_subclassifier.dart';
export 'src/matching/work_matcher.dart';
export 'src/matching/work_matcher_scoring.dart';
export 'src/models/artwork_ref_codec.dart';
export 'src/models/artwork_storage.dart';
export 'src/models/bangumi_music_track.dart';
export 'src/models/episode.dart';
export 'src/models/fanart_models.dart';
export 'src/models/managed_artwork.dart';
export 'src/models/media_source.dart';
export 'src/models/media_variant.dart';
export 'src/models/playback_record.dart';
export 'src/models/series_group.dart';
export 'src/models/tmdb_models.dart';
export 'src/models/work.dart';
export 'src/network/artwork_byte_loader.dart';
export 'src/network/bangumi_service.dart';
export 'src/network/fanart_service.dart';
export 'src/network/tmdb_service.dart';
export 'src/parsing/bdrip_folder_cleaner.dart';
export 'src/parsing/bdrip_parser.dart';
export 'src/parsing/cloud_media_classifier.dart';
export 'src/parsing/episode_number_extractor.dart';
export 'src/parsing/media_tech_parser.dart';
export 'src/parsing/release_groups.dart';
export 'src/parsing/title_normalizer.dart';
export 'src/parsing/title_normalizer_tables.dart';
export 'src/pipeline/clear_logo_resolver.dart';
export 'src/pipeline/hard_work_rescue_engine.dart';
export 'src/pipeline/library_repository.dart';
export 'src/pipeline/library_scan_batch.dart';
export 'src/pipeline/manual_work_binding.dart';
export 'src/pipeline/manual_work_transfer.dart';
export 'src/pipeline/ongoing_work_auto_sync.dart';
export 'src/pipeline/release_group_work_merger.dart';
export 'src/pipeline/scrape_artwork_enricher.dart';
export 'src/pipeline/scrape_candidate_fetcher.dart';
export 'src/pipeline/scrape_compute_worker.dart';
export 'src/pipeline/scrape_match_resolver.dart';
export 'src/pipeline/scrape_performance.dart' show ScrapePerformance, ScrapeTiming, SlowWork;
export 'src/pipeline/scrape_pipeline.dart';
export 'src/pipeline/scrape_progress.dart';
export 'src/pipeline/scrape_progress_tracker.dart';
export 'src/pipeline/scrape_source_scanner.dart';
export 'src/pipeline/scrape_work_persister.dart';
export 'src/pipeline/season_zero_work_splitter.dart';
export 'src/pipeline/series_auto_linker.dart';
export 'src/pipeline/storage_scrape_repository.dart';
export 'src/pipeline/work_artwork_storage.dart';
export 'src/pipeline/work_auto_reset.dart' show WorkResetField;
export 'src/pipeline/work_directory_sync_service.dart';
export 'src/pipeline/work_removal_service.dart';
export 'src/pipeline/work_transfer_completion.dart';
export 'src/scraping/artwork_ranker.dart';
export 'src/scraping/bangumi_models.dart';
export 'src/scraping/bangumi_tmdb_index.dart';
export 'src/scraping/bangumi_tmdb_map_updater.dart';
export 'src/scraping/cloud_media_asset_presentation.dart';
export 'src/scraping/cloud_media_file_classifier.dart';
export 'src/scraping/collection_asset_router.dart';
export 'src/scraping/directory_analyzer.dart';
export 'src/scraping/match_difficulty_classifier.dart';
export 'src/scraping/multi_work_splitter.dart';
export 'src/scraping/personal_filename_parser.dart';
export 'src/scraping/scrape_rules.dart';
export 'src/scraping/search_query_sanitizer.dart';
export 'src/scraping/work_season.dart';
export 'src/scraping/work_wall_eligibility.dart';
