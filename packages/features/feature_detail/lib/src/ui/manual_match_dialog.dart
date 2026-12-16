import 'dart:async';
import 'dart:developer' as developer;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart' show TmdbMediaType, WorkId;
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_edit_models.dart';
import '../state/detail_supplementary_view_data.dart';
import '../state/work_detail_controller.dart';
import 'detail_artwork_view.dart';

enum _ManualMatchMode { tmdb, bangumiHybrid, bangumiOnly }

/// 作品手动精确匹配与拆簇建新工作台弹窗（支持 TMDB 搜索/直绑、Bangumi+TMDB 双源混合与纯 Bangumi 锁定）。
class ManualMatchDialog extends StatefulWidget {
  /// 创建手动精确匹配弹窗。
  const ManualMatchDialog({
    super.key,
    required this.controller,
    required this.bundle,
    required this.imageLoader,
    this.onRetired,
    this.splitVariantIds,
  });

  /// 详情页状态控制器。
  final WorkDetailController controller;

  /// 当前作品详情聚合包。
  final WorkDetailBundle bundle;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;

  /// 原作品全部移出时，由所属详情页在当前路由展示目标。
  final ValueChanged<WorkId>? onRetired;

  /// 若非空则进入「拆分选中物理文件为独立新作品」模式。
  final List<String>? splitVariantIds;

  bool get _isSplitMode => splitVariantIds != null && splitVariantIds!.isNotEmpty;

  @override
  State<ManualMatchDialog> createState() => _ManualMatchDialogState();
}

// 普通搜索和母系列搜索使用不同输入框，结果与正在等待的请求也必须各自独立。
final class _MatchSearch<T> {
  Object? pending;
  List<T> items = [];
  bool edited = false;

  bool get loading => pending != null;

  void clear() {
    edited = true;
    pending = null;
    items = [];
  }
}

class _ManualMatchDialogState extends State<ManualMatchDialog> {
  final TextEditingController _tmdbQueryCtrl = TextEditingController();
  final TextEditingController _tmdbIdCtrl = TextEditingController();
  final TextEditingController _bgmQueryCtrl = TextEditingController();
  final TextEditingController _hybridTmdbQueryCtrl = TextEditingController();
  final TextEditingController _startEpCtrl = TextEditingController(text: '1');
  final _idFocus = FocusNode();
  final _startFocus = FocusNode();
  final ScrollController _resultsScrollCtrl = ScrollController();

  _ManualMatchMode _mode = _ManualMatchMode.tmdb;
  TmdbMediaType _directMediaType = TmdbMediaType.tv;
  final _tmdb = _MatchSearch<TmdbSearchResult>();
  final _hybrid = _MatchSearch<TmdbSearchResult>();
  final _bangumi = _MatchSearch<BangumiSubjectCandidate>();
  bool _submitting = false;
  WorkSplitOutcome? _committedSplit;

  BangumiSubjectCandidate? _selectedBgm;
  TmdbWorkDetail? _selectedHybridTmdbDetail;
  int _selectedHybridSeason = 1;
  Object? _hybridDetailRequest;

  @override
  void initState() {
    super.initState();
    final work = widget.bundle.work;
    _tmdbQueryCtrl.text = work.title;
    _bgmQueryCtrl.text = work.title;
    _hybridTmdbQueryCtrl.text = work.title;
    if (work.bangumiId != null && work.tmdbId == null && !widget._isSplitMode) {
      _mode = _ManualMatchMode.bangumiOnly;
    }
    if (work.tmdbMediaType != null) {
      _directMediaType = work.tmdbMediaType!;
    }
  }

  @override
  void dispose() {
    _tmdbQueryCtrl.dispose();
    _tmdbIdCtrl.dispose();
    _bgmQueryCtrl.dispose();
    _hybridTmdbQueryCtrl.dispose();
    _startEpCtrl.dispose();
    _resultsScrollCtrl.dispose();
    _idFocus.dispose();
    _startFocus.dispose();
    super.dispose();
  }

  void _clearHybridSelection() {
    _hybridDetailRequest = null;
    _selectedHybridTmdbDetail = null;
    _selectedHybridSeason = 1;
  }

  void _resetSubject() {
    _selectedBgm = null;
    _hybrid.clear();
    _clearHybridSelection();
    _startEpCtrl.text = '1';
  }

  Future<void> _search<T>(
    _MatchSearch<T> state,
    String rawQuery,
    Future<List<T>> Function(String query) load,
    String source,
  ) async {
    final query = rawQuery.trim();
    if (_submitting || state.loading || query.isEmpty) return;
    final request = Object();
    final mode = _mode;
    setState(() {
      if (identical(state, _hybrid)) _clearHybridSelection();
      state.clear();
      state.pending = request;
    });
    try {
      final items = await load(query);
      if (!mounted || state.pending != request) return;
      setState(() {
        state.pending = null;
        state.items = items;
      });
    } catch (_) {
      if (!mounted || state.pending != request) return;
      setState(() => state.pending = null);
      if (_mode == mode && !_submitting) {
        showKonataToast(context, '$source 搜索失败，请稍后重试', isError: true);
      }
    }
  }

  Future<void> _searchTmdb(String query) => _search(
    _mode == _ManualMatchMode.bangumiHybrid ? _hybrid : _tmdb,
    query,
    widget.controller.searchTmdbAnime,
    'TMDB',
  );

  Future<void> _searchBangumi() =>
      _search(_bangumi, _bgmQueryCtrl.text, widget.controller.searchBangumiSubjects, 'Bangumi');

  Future<void> _selectHybridTmdbCandidate(TmdbSearchResult item) async {
    if (_submitting || _selectedBgm == null) return;
    final request = Object();
    setState(() {
      _clearHybridSelection();
      _hybridDetailRequest = request;
    });
    try {
      final detail = await widget.controller.getTmdbWorkDetail(item.tmdbId, item.mediaType);
      if (!mounted || _hybridDetailRequest != request) return;
      if (detail == null) {
        setState(() => _hybridDetailRequest = null);
        if (_mode == _ManualMatchMode.bangumiHybrid) {
          showKonataToast(context, '未找到该 TMDB 条目的详情数据', isError: true);
        }
        return;
      }
      final defaultSeason = detail.seasons.any((s) => s.seasonNumber == 1)
          ? 1
          : (detail.seasons.isNotEmpty ? detail.seasons.first.seasonNumber : 1);
      setState(() {
        _selectedHybridTmdbDetail = detail;
        _selectedHybridSeason = defaultSeason;
        _hybridDetailRequest = null;
      });
    } catch (_) {
      if (!mounted || _hybridDetailRequest != request) return;
      setState(() => _hybridDetailRequest = null);
      if (_mode == _ManualMatchMode.bangumiHybrid) {
        showKonataToast(context, '获取 TMDB 分季信息失败，请稍后重试', isError: true);
      }
    }
  }

  Future<void> _submit({
    ({int tmdbId, TmdbMediaType mediaType})? tmdb,
    BangumiSubjectCandidate? subject,
    HybridMatchRequest? hybrid,
    bool recommended = false,
  }) async {
    if (_submitting) return;
    FocusScope.of(context).unfocus();
    setState(() => _submitting = true);
    final controller = widget.controller;
    try {
      if (widget._isSplitMode) {
        final created = await controller.splitVariantsToIndependentWork(
          expectedWork: widget.bundle.work,
          variantIds: widget.splitVariantIds!,
          tmdbTarget: tmdb,
          bangumiOnlySubject: subject,
          hybridRequest: hybrid,
        );
        if (mounted) await _handleSplitOutcome(created);
        return;
      }

      if (tmdb != null) {
        await controller.rebindWorkToTmdb(
          tmdbId: tmdb.tmdbId,
          mediaType: tmdb.mediaType,
          expectedWork: widget.bundle.work,
          requireReviewCandidate: recommended,
        );
      } else {
        await controller.bindBangumi(
          hybrid ?? BangumiMatchRequest(bangumiSubject: subject!),
          expectedWork: widget.bundle.work,
        );
      }
      if (mounted) completeKonataDialog(context, true);
    } catch (error) {
      if (!mounted) return;
      setState(() => _submitting = false);
      final label = widget._isSplitMode
          ? '拆分'
          : hybrid != null
          ? '双源混合绑定'
          : subject != null
          ? '绑定纯 Bangumi 条目'
          : '绑定 TMDB';
      showKonataToast(
        context,
        error is ScrapeWorkConflict ? '作品或候选已变化，请重新打开后核对' : '$label失败，请核对条目或稍后重试',
        isError: true,
      );
    }
  }

  Future<void> _applyDirectTmdbId() async {
    final parsed = int.tryParse(_tmdbIdCtrl.text.trim(), radix: 10);
    if (parsed == null || parsed <= 0) {
      showKonataToast(context, '请输入有效的正整数 TMDB ID', isError: true);
      return;
    }
    await _submit(tmdb: (tmdbId: parsed, mediaType: _directMediaType));
  }

  Future<void> _applyHybridBinding() async {
    final bgm = _selectedBgm;
    final tmdb = _selectedHybridTmdbDetail;
    if (bgm == null || tmdb == null || _submitting) return;
    final startEp = int.tryParse(_startEpCtrl.text.trim(), radix: 10);
    if (startEp == null || startEp < 1) {
      showKonataToast(context, '起始集号须为正整数', isError: true);
      return;
    }
    final req = HybridMatchRequest(
      bangumiSubject: bgm,
      tmdbDetail: tmdb,
      tmdbSeasonNumber: _selectedHybridSeason,
      startEpisodeNumber: startEp,
    );

    await _submit(hybrid: req);
  }

  Future<void> _handleSplitOutcome(WorkSplitOutcome outcome) async {
    if (!mounted) return;
    setState(() => _committedSplit = outcome);
    if (outcome.followUpComplete) {
      await _finishSplit(outcome);
    }
  }

  Future<void> _finishSplit(WorkSplitOutcome outcome) async {
    if (!mounted) return;
    final controller = widget.controller;
    final target = WorkId.trusted(outcome.targetWork.id);
    final active = ModalRoute.of(context)?.isCurrent ?? true;
    completeKonataDialog(context, true);
    if (outcome.sourceWorkDeleted && widget.onRetired != null) {
      widget.onRetired!(target);
      return;
    }
    if (!active) return;
    try {
      await controller.switchSeriesMember(target);
    } catch (error) {
      developer.log('独立拆包已提交，打开目标作品失败：${error.runtimeType}', name: 'konata.manual_match_dialog');
      if (mounted) {
        showKonataToast(context, '拆包已完成，打开目标作品失败，请从媒体库查看', isError: true);
      }
    }
  }

  Widget _buildCommittedSplit(BuildContext context, WorkSplitOutcome outcome) {
    final p = context.palette;
    final steps = outcome.followUpFailures.map(
      (step) => switch (step) {
        WorkSplitFollowUp.binding => '元数据精确绑定',
        WorkSplitFollowUp.targetResolution => '目标归属复核',
        WorkSplitFollowUp.playbackHistory => '播放记录迁移',
        WorkSplitFollowUp.scrapeCandidates => '刮削候选清理',
        WorkSplitFollowUp.series => '系列编组更新',
        WorkSplitFollowUp.notification => '作品更新通知',
      },
    );
    return KonataGlassDialog(
      title: '作品归属已提交',
      width: 480,
      actions: [KonataPillButton.primary(label: '完成并查看新作品', onPressed: () => _finishSplit(outcome))],
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '已拆出 ${outcome.movedVariantCount} 个文件，目标作品为「${outcome.targetWork.title}」。',
              style: KonataTheme.bodyLabelStyle(p),
            ),
            if (outcome.targetWorkIds.length > 1)
              Text('在线绑定后共有 ${outcome.targetWorkIds.length} 部归属作品。', style: KonataTheme.bodyLabelStyle(p)),
            const SizedBox(height: 12),
            Text('以下独立处理未完成：', style: KonataTheme.bodyLabelStyle(p, color: p.textSecondary)),
            for (final step in steps)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(step, style: KonataTheme.bodyLabelStyle(p)),
              ),
            const SizedBox(height: 12),
            Text('原始媒体文件未受影响，请勿重复拆分。', style: KonataTheme.bodyLabelStyle(p)),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final committed = _committedSplit;
    return PopScope<bool>(
      canPop: !_submitting && committed == null,
      child: committed == null ? _buildSelection(context) : _buildCommittedSplit(context, committed),
    );
  }

  Widget _buildSelection(BuildContext context) {
    final p = context.palette;
    final title = widget._isSplitMode
        ? '拆分为独立作品 (${widget.splitVariantIds!.length} 个文件)'
        : '手动精确匹配 · ${widget.bundle.work.title}';

    return KonataGlassDialog(
      width: 680,
      height: 580,
      title: title,
      onClose: _submitting ? null : () => Navigator.of(context).pop(false),
      actions: [
        KonataPillButton.ghost(
          label: '取消',
          compact: true,
          onPressed: _submitting ? null : () => Navigator.of(context).pop(false),
        ),
        if (_mode == _ManualMatchMode.bangumiHybrid)
          KonataPillButton.primary(
            label: _submitting ? '正在绑定...' : '确认双源混合绑定',
            compact: true,
            onPressed: (_submitting || _selectedBgm == null || _selectedHybridTmdbDetail == null)
                ? null
                : _applyHybridBinding,
          ),
      ],
      child: Builder(
        builder: (dialogContext) {
          final compact = KonataGlassDialog.isLandscapeCompactInputActive(dialogContext);
          return IgnorePointer(
            ignoring: _submitting,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Offstage(
                  offstage: compact,
                  child: KonataSegmentedCapsule<_ManualMatchMode>(
                    expand: true,
                    compact: true,
                    selected: _mode,
                    onChanged: (next) {
                      if (!_submitting) setState(() => _mode = next);
                    },
                    options: const [
                      KonataSegmentOption(value: _ManualMatchMode.tmdb, label: 'TMDB'),
                      KonataSegmentOption(value: _ManualMatchMode.bangumiHybrid, label: '双源混合'),
                      KonataSegmentOption(value: _ManualMatchMode.bangumiOnly, label: 'Bangumi'),
                    ],
                  ),
                ),
                SizedBox(height: compact ? 0 : 12),
                Expanded(
                  child: switch (_mode) {
                    _ManualMatchMode.tmdb => _buildTmdbTab(p, compact),
                    _ManualMatchMode.bangumiHybrid => _buildHybridTab(p, compact),
                    _ManualMatchMode.bangumiOnly => _buildBangumiOnlyTab(p),
                  },
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _searchBox({
    required TextEditingController controller,
    required String hint,
    required String label,
    required bool loading,
    required VoidCallback clear,
    required VoidCallback search,
    Widget? trailing,
  }) {
    return Row(
      children: [
        Expanded(
          child: KonataSoftTextField(
            controller: controller,
            dense: true,
            prefixIcon: Icons.search_rounded,
            hintText: hint,
            onChanged: (_) => setState(clear),
            onSubmitted: (_) => search(),
          ),
        ),
        const SizedBox(width: 8),
        KonataPillButton.primary(
          label: loading ? '搜索中...' : label,
          compact: true,
          onPressed: loading || _submitting ? null : search,
        ),
        if (trailing != null) ...[const SizedBox(width: 6), trailing],
      ],
    );
  }

  Widget _bangumiBox({required bool hybrid}) => _searchBox(
    controller: _bgmQueryCtrl,
    hint: hybrid ? '第一步：搜索 Bangumi 独立条目...' : '搜索 Bangumi 动画条目...',
    label: hybrid ? '搜 Bangumi' : '搜索 Bangumi',
    loading: _bangumi.loading,
    search: _searchBangumi,
    clear: () {
      _bangumi.clear();
      _resetSubject();
    },
  );

  Widget _buildTmdbTab(KonataPalette p, bool compact) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Offstage(
          offstage: compact && _idFocus.hasFocus,
          child: _searchBox(
            controller: _tmdbQueryCtrl,
            hint: '输入作品中文/日文/英文标题搜索 TMDB...',
            label: '搜索',
            loading: _tmdb.loading,
            clear: _tmdb.clear,
            search: () => _searchTmdb(_tmdbQueryCtrl.text),
          ),
        ),
        SizedBox(height: compact ? 0 : 8),
        Offstage(
          offstage: compact && !_idFocus.hasFocus,
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: 150,
                child: KonataSoftTextField(
                  controller: _tmdbIdCtrl,
                  focusNode: _idFocus,
                  dense: true,
                  hintText: '直接输入 TMDB ID',
                ),
              ),
              KonataSegmentedCapsule<TmdbMediaType>(
                compact: true,
                selected: _directMediaType,
                onChanged: (v) => setState(() => _directMediaType = v),
                options: const [
                  KonataSegmentOption(value: TmdbMediaType.tv, label: '剧集'),
                  KonataSegmentOption(value: TmdbMediaType.movie, label: '电影'),
                ],
              ),
              KonataPillButton.secondary(
                label: '直绑 ID',
                compact: true,
                onPressed: _submitting ? null : _applyDirectTmdbId,
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Expanded(child: _buildTmdbResultList(p)),
      ],
    );
  }

  Widget _buildTmdbResultList(KonataPalette p, {ValueChanged<TmdbSearchResult>? onPickOverride}) {
    final search = onPickOverride == null ? _tmdb : _hybrid;
    if (search.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final recommended = !_tmdb.edited && !widget._isSplitMode && onPickOverride == null
        ? widget.bundle.scrapeCandidates
        : const <ScrapeCandidateSummary>[];
    final items = recommended.isEmpty
        ? search.items
        : [
            for (final candidate in recommended)
              TmdbSearchResult(
                tmdbId: candidate.tmdbId,
                mediaType: candidate.mediaType,
                title: candidate.title,
                originalTitle: candidate.originalTitle,
                year: candidate.year,
                posterPath: candidate.posterPath,
              ),
          ];
    if (items.isEmpty) {
      return Center(
        child: Text('输入标题并点击搜索，或直接填入已知 TMDB ID 绑定', style: KonataTheme.bodyLabelStyle(p, color: p.textMuted)),
      );
    }
    final results = KonataDraggableScrollbar(
      controller: _resultsScrollCtrl,
      builder: (_, ctrl) => ListView.separated(
        controller: ctrl,
        itemCount: items.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (_, index) {
          final item = items[index];
          final candidate = recommended.isEmpty ? null : recommended[index];
          return KonataSurfaceCard(
            enableHover: true,
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                if (item.posterPath?.trim().isNotEmpty == true)
                  ClipRRect(
                    borderRadius: KonataTheme.borderRadiusChip,
                    child: SizedBox(
                      width: 42,
                      height: 60,
                      child: DetailManagedImage(
                        item.posterPath!,
                        loader: widget.imageLoader,
                        owner: widget.bundle.work.id,
                        artwork: ManagedArtwork.poster,
                        decodeWidth: 160,
                      ),
                    ),
                  )
                else
                  Container(
                    width: 42,
                    height: 60,
                    decoration: BoxDecoration(color: p.softFill, borderRadius: KonataTheme.borderRadiusChip),
                  ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: KonataTheme.cardTitleStyle(p, fontSize: KonataTheme.fontSizeBodySm),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          item.mediaType == TmdbMediaType.tv ? 'TV 剧集' : '剧场版/电影',
                          if (item.year != null) '${item.year}',
                          'TMDB #${item.tmdbId}',
                          if (candidate != null)
                            '匹配度 ${(candidate.score <= 1 ? candidate.score * 100 : candidate.score).round()}%',
                        ].join(' · '),
                        style: KonataTheme.captionStyle(p).copyWith(color: p.textMuted),
                      ),
                      if (item.overview?.trim().isNotEmpty == true) ...[
                        const SizedBox(height: 4),
                        Text(
                          item.overview!.trim(),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: KonataTheme.captionStyle(
                            p,
                          ).copyWith(color: p.textSecondary, fontSize: KonataTheme.fontSizeCaptionXs),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                KonataPillButton.secondary(
                  key: ValueKey((item.mediaType, item.tmdbId)),
                  label: onPickOverride != null ? '选择作为底图源' : (candidate != null ? '采纳绑定' : '绑定'),
                  compact: true,
                  onPressed: _submitting
                      ? null
                      : () {
                          if (onPickOverride != null) {
                            onPickOverride(item);
                          } else {
                            _submit(
                              tmdb: (tmdbId: item.tmdbId, mediaType: item.mediaType),
                              recommended: candidate != null,
                            );
                          }
                        },
                ),
              ],
            ),
          );
        },
      ),
    );
    if (recommended.isEmpty) return results;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('自动刮削推荐候选（点击可直接采纳绑定）', style: KonataTheme.captionStyle(p)),
        const SizedBox(height: 8),
        Expanded(child: results),
      ],
    );
  }

  Widget _buildBangumiOnlyTab(KonataPalette p) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _bangumiBox(hybrid: false),
        const SizedBox(height: 10),
        Expanded(
          child: _buildBangumiResultList(
            p,
            buttonLabel: '绑定纯 BGM',
            onSelect: (item) => _submit(subject: item),
          ),
        ),
      ],
    );
  }

  Widget _buildHybridTab(KonataPalette p, bool compact) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Offstage(
          offstage: compact && !_startFocus.hasFocus,
          child: KonataSurfaceCard(
            padding: const EdgeInsets.all(10),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (!compact) ...[
                  Text(
                    '1. Bangumi 独立条目：${_selectedBgm?.displayTitle ?? '未选择'}',
                    style: KonataTheme.captionStyle(
                      p,
                    ).copyWith(color: _selectedBgm != null ? p.accent : p.textSecondary, fontWeight: FontWeight.w600),
                  ),
                  Text(
                    '2. TMDB 母系列：${_selectedHybridTmdbDetail?.title ?? '未选择'}',
                    style: KonataTheme.captionStyle(p).copyWith(
                      color: _selectedHybridTmdbDetail != null ? p.accent : p.textSecondary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
                if (_selectedHybridTmdbDetail != null) ...[
                  Text(
                    '季号：S${_selectedHybridSeason.toString().padLeft(2, '0')}',
                    style: KonataTheme.captionStyle(p).copyWith(color: p.textPrimary),
                  ),
                  SizedBox(
                    width: 96,
                    child: KonataSoftTextField(
                      controller: _startEpCtrl,
                      focusNode: _startFocus,
                      dense: true,
                      hintText: '起始集',
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        SizedBox(height: compact ? 0 : 10),
        if (_selectedBgm == null) ...[
          _bangumiBox(hybrid: true),
          const SizedBox(height: 8),
          Expanded(
            child: _buildBangumiResultList(
              p,
              buttonLabel: '选定 BGM',
              onSelect: (subject) => setState(() => _selectedBgm = subject),
            ),
          ),
        ] else ...[
          Offstage(
            offstage: compact && _startFocus.hasFocus,
            child: _searchBox(
              controller: _hybridTmdbQueryCtrl,
              hint: '第二步：搜索关联 TMDB 系列...',
              label: '搜 TMDB',
              loading: _hybrid.loading,
              search: () => _searchTmdb(_hybridTmdbQueryCtrl.text),
              clear: () {
                _hybrid.clear();
                _clearHybridSelection();
              },
              trailing: KonataPillButton.ghost(
                label: '重选 BGM',
                compact: true,
                onPressed: () => setState(_resetSubject),
              ),
            ),
          ),
          if (!compact && _selectedHybridTmdbDetail != null && _selectedHybridTmdbDetail!.seasons.isNotEmpty) ...[
            const SizedBox(height: 8),
            SizedBox(
              width: 240,
              child: KonataDropdown<int>(
                dense: true,
                value: _selectedHybridSeason,
                options: [
                  for (final season in _selectedHybridTmdbDetail!.seasons)
                    KonataDropdownOption<int>(
                      value: season.seasonNumber,
                      label: '第 ${season.seasonNumber} 季 · ${season.name} (${season.episodeCount} 集)',
                    ),
                ],
                onChanged: (next) => setState(() => _selectedHybridSeason = next),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Expanded(
            child: _hybridDetailRequest != null
                ? const Center(child: CircularProgressIndicator())
                : _buildTmdbResultList(p, onPickOverride: _selectHybridTmdbCandidate),
          ),
        ],
      ],
    );
  }

  Widget _buildBangumiResultList(
    KonataPalette p, {
    required String buttonLabel,
    required ValueChanged<BangumiSubjectCandidate> onSelect,
  }) {
    if (_bangumi.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_bangumi.items.isEmpty) {
      return Center(
        child: Text('点击上方按钮搜索 Bangumi 条目候选', style: KonataTheme.bodyLabelStyle(p, color: p.textMuted)),
      );
    }
    return KonataDraggableScrollbar(
      controller: _resultsScrollCtrl,
      builder: (_, ctrl) => ListView.separated(
        controller: ctrl,
        itemCount: _bangumi.items.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (_, index) {
          final item = _bangumi.items[index];
          return KonataSurfaceCard(
            enableHover: true,
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                if (item.posterUrl?.trim().isNotEmpty == true)
                  ClipRRect(
                    borderRadius: KonataTheme.borderRadiusChip,
                    child: SizedBox(
                      width: 42,
                      height: 60,
                      child: DetailManagedImage(
                        item.posterUrl!,
                        loader: widget.imageLoader,
                        owner: widget.bundle.work.id,
                        artwork: ManagedArtwork.poster,
                        decodeWidth: 160,
                      ),
                    ),
                  )
                else
                  Container(
                    width: 42,
                    height: 60,
                    decoration: BoxDecoration(color: p.softFill, borderRadius: KonataTheme.borderRadiusChip),
                  ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: KonataTheme.cardTitleStyle(p, fontSize: KonataTheme.fontSizeBodySm),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          if (item.year != null) '${item.year}',
                          if (item.score != null) 'BGM ${item.score!.toStringAsFixed(1)}',
                          'ID: ${item.id}',
                        ].join(' · '),
                        style: KonataTheme.captionStyle(p).copyWith(color: p.textMuted),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                KonataPillButton.secondary(
                  key: ValueKey(item.id),
                  label: buttonLabel,
                  compact: true,
                  onPressed: _submitting ? null : () => onSelect(item),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
