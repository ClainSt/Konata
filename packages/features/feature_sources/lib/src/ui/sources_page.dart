import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../providers.dart';
import '../state/scrape_task_phase.dart';
import '../state/sources_controller.dart';
import 'delete_source_dialog.dart';
import 'scan_progress_dialog.dart';
import 'scrape_progress_banner.dart';
import 'source_card.dart';
import 'source_editor_dialog.dart';
import 'source_folder_picker_dialog.dart';
import 'tmdb_scrape_guard.dart';

/// 媒体源管理与扫库触发主页面（三端自适应、零 `material.dart` 依赖）。
class SourcesPage extends ConsumerStatefulWidget {
  /// 构造媒体源主页面。
  const SourcesPage({super.key});

  @override
  ConsumerState<SourcesPage> createState() => _SourcesPageState();
}

class _SourcesPageState extends ConsumerState<SourcesPage> {
  final ScrollController _scrollController = ScrollController();
  String? _testingSourceId;
  bool _bannerDismissed = false;
  SourcesController? _statsOwner;
  Map<String, SourceLibraryStats> _lastStats = const {};

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _openAddSource() async {
    final saved = await showSourceEditorDialog(context);
    if (!mounted || saved == null) return;
    showKonataToast(context, '已添加媒体源「${saved.label}」');
  }

  Future<void> _openEditSource(MediaSource source) async {
    final saved = await showSourceEditorDialog(context, existingSource: source);
    if (!mounted || saved == null) return;
    showKonataToast(context, '已保存媒体源「${saved.label}」');
  }

  Future<void> _pickSourceFolders(MediaSource source) async {
    await showSourceFolderPickerDialog(
      context,
      sourceId: source.id,
      kind: source.kind,
      location: source.location,
      username: source.username,
      sourceLabel: source.label,
      onScanSelected: (selectedPaths) async {
        if (!mounted || selectedPaths.isEmpty) return;
        await _scanSingleSource(
          source,
          scanRootsOverride: selectedPaths,
          openProgressDialog: true,
        );
      },
    );
  }

  Future<void> _testSource(MediaSource source) async {
    if (_testingSourceId != null) return;
    setState(() => _testingSourceId = source.id);
    final res = await ref
        .read(sourcesControllerProvider)
        .testConnection(
          sourceId: source.id,
          kind: source.kind,
          location: source.location,
          username: source.username,
        );
    if (!mounted) return;
    setState(() {
      _testingSourceId = null;
    });
    showKonataToast(
      context,
      res.success ? '「${source.label}」${res.message}' : res.message,
      isError: !res.success,
    );
  }

  Future<void> _scanSingleSource(
    MediaSource source, {
    required List<String> scanRootsOverride,
    bool openProgressDialog = false,
  }) async {
    final scrapeController = ref.read(sourceScrapeControllerProvider);
    if (scrapeController.isBusy) {
      await showScanProgressDialog(context, focusSourceId: source.id);
      return;
    }

    final deps = ref.read(featureSourcesDependenciesProvider);
    final proceed = await confirmScrapeWithoutTmdbIfNeeded(
      context,
      isTmdbConfigured:
          deps.httpClient.config.credentialKind != TmdbCredentialKind.none,
      onOpenNetworkSettings: () =>
          deps.navigator.openSettings(sectionId: 'network'),
    );
    if (!mounted || !proceed) return;

    setState(() => _bannerDismissed = false);
    if (openProgressDialog) {
      // 不阻塞等待弹窗关闭，后台扫库状态机与进度弹窗实时联动。
      unawaited(showScanProgressDialog(context, focusSourceId: source.id));
    }

    final phase = await scrapeController.scanSource(
      source,
      scanRootsOverride: scanRootsOverride,
    );
    if (!mounted) return;
    if (phase is ScrapeFailedPhase) {
      showKonataToast(context, '扫描失败，请查看详情', isError: true);
    }
  }

  Future<void> _deleteSource(MediaSource source) async {
    final confirmed = await showDeleteSourceDialog(context, source: source);
    if (!mounted || !confirmed) return;
    final SourceDeletionResult result;
    try {
      result = await ref
          .read(sourcesControllerProvider)
          .deleteSource(source.id, expectedSource: source);
    } on SourceEditConflict catch (error) {
      if (mounted) showKonataToast(context, error.message, isError: true);
      return;
    } catch (_) {
      if (mounted) showKonataToast(context, '移除媒体源失败，请刷新后重试', isError: true);
      return;
    }
    if (!mounted) return;
    if (!result.cleanupComplete) {
      showKonataToast(
        context,
        '媒体源已移除，原始媒体文件未受影响。部分独立存储清理未完成，请查看日志。',
        isError: true,
      );
      return;
    }
    showKonataToast(context, '已移除媒体源「${source.label}」（原始媒体文件未受影响）');
  }

  // 非活动标签不保留数据库订阅。转场和重新订阅的首帧沿用同一控制器的上次计数，
  // 避免已入库的媒体源短暂显示为空。
  Map<String, SourceLibraryStats> _watchVisibleStats(BuildContext context) {
    final controller = ref.watch(sourcesControllerProvider);
    if (!identical(_statsOwner, controller)) {
      _statsOwner = controller;
      _lastStats = const {};
    }
    if (TickerMode.valuesOf(context).enabled) {
      final stats = ref.watch(sourceStatsStreamProvider);
      if (!stats.isLoading) _lastStats = stats.value ?? const {};
    }
    return _lastStats;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final scrapeController = ref.watch(sourceScrapeControllerProvider);
    final sourcesAsync = ref.watch(mediaSourcesStreamProvider);
    final statsMap = _watchVisibleStats(context);
    final sources = friendlySourceLabels(
      sourcesAsync.value ?? const <MediaSource>[],
    );
    final isLoading = sourcesAsync.isLoading && !sourcesAsync.hasValue;
    final bottomClearance = KonataBottomClearanceScope.of(context);
    final screenW = MediaQuery.sizeOf(context).width;
    final padH = screenW < 620.0
        ? KonataAdaptiveTokens.horizontalInset
        : KonataTheme.pageHorizontalPadding;

    // 休眠标签保留转场画面，恢复时从控制器读取最新进度。
    final Listenable progress = TickerMode.valuesOf(context).enabled
        ? scrapeController
        : const AlwaysStoppedAnimation(0);
    // 页面依赖更新时会重新进入 build。仅同一次构建内的同源扫描复用列表和滚动区域。
    String? activeId;
    Widget? activePage;
    return ListenableBuilder(
      listenable: progress,
      builder: (context, _) {
        final phase = scrapeController.phase;
        final sourceId = phase.sourceId;
        final cached = activePage;
        if (phase.isActive && cached != null && activeId == sourceId) {
          return cached;
        }
        if (_bannerDismissed && phase.isActive) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _bannerDismissed) {
              setState(() => _bannerDismissed = false);
            }
          });
        }
        final showBanner = phase is! ScrapeIdlePhase && !_bannerDismissed;

        final page = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AdaptiveActionHeader(
              title: '媒体源管理',
              primaryActions: [
                AdaptiveHeaderAction(
                  buttonKey: const Key('sources_add_button'),
                  icon: Icons.add_rounded,
                  label: '添加媒体源',
                  highlighted: true,
                  preserveWideWidgetOnNarrow: true,
                  wideWidget: KonataPillButton.primary(
                    key: const Key('sources_add_button'),
                    label: '添加媒体源',
                    icon: Icons.add_rounded,
                    compact: true,
                    onPressed: _openAddSource,
                  ),
                  onPressed: _openAddSource,
                ),
              ],
            ),
            Expanded(
              child: _buildBody(
                context,
                p: p,
                sources: sources,
                statsMap: statsMap,
                scanning: phase.isActive,
                sourceId: sourceId,
                isLoading: isLoading,
                hasLoadError: sourcesAsync.hasError,
                loadError: sourcesAsync.error,
                padH: padH,
                bottomClearance: bottomClearance,
                banner: showBanner
                    ? ListenableBuilder(
                        listenable: progress,
                        builder: (context, _) => ScrapeProgressBanner(
                          phase: scrapeController.phase,
                          onInspectDetail: () => showScanProgressDialog(
                            context,
                            focusSourceId: sourceId,
                          ),
                          onCancelScan: scrapeController.cancelActiveScan,
                          onDismissTerminal: () {
                            setState(() => _bannerDismissed = true);
                            scrapeController.dismissTerminalBanner();
                          },
                        ),
                      )
                    : null,
              ),
            ),
          ],
        );
        activeId = sourceId;
        activePage = phase.isActive ? page : null;
        return page;
      },
    );
  }

  Widget _buildBody(
    BuildContext context, {
    required KonataPalette p,
    required List<MediaSource> sources,
    required Map<String, SourceLibraryStats> statsMap,
    required bool scanning,
    required String? sourceId,
    required bool isLoading,
    required bool hasLoadError,
    required Object? loadError,
    required double padH,
    required double bottomClearance,
    required Widget? banner,
  }) {
    if (isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (hasLoadError && sources.isEmpty) {
      return Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: padH),
          child: Text('加载媒体源失败: $loadError', style: TextStyle(color: p.danger)),
        ),
      );
    }

    if (sources.isEmpty && banner == null) {
      return _EmptySourcesState(onAddSource: _openAddSource);
    }

    return KonataDraggableScrollbar(
      controller: _scrollController,
      builder: (_, ctrl) => CustomScrollView(
        controller: ctrl,
        slivers: [
          if (banner != null)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(padH, 0, padH, 14),
              sliver: SliverToBoxAdapter(child: RepaintBoundary(child: banner)),
            ),
          if (sources.isEmpty)
            SliverToBoxAdapter(
              child: _EmptySourcesState(onAddSource: _openAddSource),
            )
          else
            SliverPadding(
              padding: EdgeInsets.fromLTRB(padH, 0, padH, 28 + bottomClearance),
              sliver: SliverList.separated(
                itemCount: sources.length,
                separatorBuilder: (_, _) => const SizedBox(height: 12),
                itemBuilder: (_, index) {
                  final source = sources[index];
                  final isScanningThis = scanning && sourceId == source.id;
                  return MediaSourceCard(
                    source: source,
                    stats: statsMap[source.id] ?? const SourceLibraryStats(),
                    testing: _testingSourceId == source.id,
                    scanning: isScanningThis,
                    anyScanning: scanning,
                    onScan: () => showScanProgressDialog(
                      context,
                      focusSourceId: source.id,
                    ),
                    onInspectPendingReview: () => showScanProgressDialog(
                      context,
                      focusSourceId: source.id,
                      initialTabIndex: 1,
                    ),
                    onTest: () => _testSource(source),
                    onPickFolders: () => _pickSourceFolders(source),
                    onEdit: () => _openEditSource(source),
                    onDelete: () => _deleteSource(source),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _EmptySourcesState extends StatelessWidget {
  const _EmptySourcesState({required this.onAddSource});

  final VoidCallback onAddSource;

  @override
  Widget build(BuildContext context) {
    return KonataPageEmptyState(
      icon: Icons.folder_open_rounded,
      title: '尚未配置任何媒体源',
      description:
          '支持添加本地磁盘目录、WebDAV 网盘或局域网 SMB 共享。所有媒体源均严格只读，绝不修改或删除你的原始媒体文件。',
      actions: [
        KonataPillButton.primary(
          label: '立即添加媒体源',
          icon: Icons.add_rounded,
          onPressed: onAddSource,
        ),
      ],
    );
  }
}
