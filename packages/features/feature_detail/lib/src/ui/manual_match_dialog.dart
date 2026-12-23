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

part 'manual_match_dialog_results.dart';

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

  void _updateIfMounted(VoidCallback update) {
    if (mounted) setState(update);
  }
}
