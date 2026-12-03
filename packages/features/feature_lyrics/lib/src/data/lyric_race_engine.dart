import 'dart:async';

import '../domain/lyric_candidate.dart';
import '../domain/lyric_candidate_scorer.dart';
import '../domain/lyric_merger.dart';
import '../domain/lyric_search_query.dart';
import 'lyric_candidate_sources.dart';

/// 竞速收束结果。
class LyricRaceSettlement {
  /// 创建收束结果。
  const LyricRaceSettlement({
    required this.best,
    required this.anySourceResponded,
    required this.allSourcesFinished,
    required this.cancelled,
    this.plainFallback,
    this.allCandidates = const [],
  });

  /// 全程最优合格同步候选（经跨源验证与借译文或罗马音增强；低于低置信度阈值时为空）。
  final ScoredLyricCandidate? best;

  /// 无同步歌词时的最佳纯文本候选（保留供后续展示或对齐使用）。
  final ScoredLyricCandidate? plainFallback;

  /// 本次竞速收集到的全部合格同步候选。
  final List<ScoredLyricCandidate> allCandidates;

  /// 是否至少一个来源完整正常响应。
  final bool anySourceResponded;

  /// 是否全部来源均已结束（未因预算截止或取消而中断）。
  final bool allSourcesFinished;

  /// 是否被外部取消。
  final bool cancelled;

  /// 能否写入未找到负缓存：全部来源结束、至少一个正常响应且无合格同步候选。
  bool get isConfirmedNotFound =>
      best == null &&
      allCandidates.isEmpty &&
      allSourcesFinished &&
      anySourceResponded &&
      !cancelled;
}

/// 多来源并行歌词竞速器：首个可自动采用候选出现后经短暂宽限期即上屏；
/// 仅有低置信度候选时到达软截止即上屏；其余来源继续收集并在收束时执行跨源一致性验证与借译文和罗马音合并。
class LyricRaceEngine {
  /// 创建竞速器。
  const LyricRaceEngine({
    required this.firstPaintGrace,
    required this.lowConfidencePaintAfter,
    required this.deadline,
    this.onSourceError,
  });

  /// 首个可自动采用候选出现后的宽限期。
  final Duration firstPaintGrace;

  /// 自竞速开始起，仅有低置信度合格候选时的首屏软截止。
  final Duration lowConfidencePaintAfter;

  /// 单次竞速总预算。
  final Duration deadline;

  /// 来源异常回调。
  final void Function(String label, Object error)? onSourceError;

  /// 启动一次竞速会话。
  LyricRaceSession start(
    LyricSearchQuery query,
    List<LyricCandidateSource> sources,
  ) {
    return LyricRaceSession._(this, query, sources).._run();
  }
}

/// 单次歌词竞速会话。
class LyricRaceSession {
  LyricRaceSession._(this._engine, this._query, this._sources);

  final LyricRaceEngine _engine;
  final LyricSearchQuery _query;
  final List<LyricCandidateSource> _sources;

  final Completer<ScoredLyricCandidate?> _firstPaint = Completer();
  final Completer<LyricRaceSettlement> _settled = Completer();
  final List<StreamSubscription<LyricCandidate>> _subs = [];
  final Map<
    String,
    ({
      LyricCandidate candidate,
      double baseScore,
      LyricIdentityEvidence identity,
    })
  >
  _qualifiedByKey = {};
  final LyricCrossSourceCache _crossCache = LyricCrossSourceCache();
  Timer? _graceTimer;
  Timer? _softPaintTimer;
  Timer? _deadlineTimer;
  Timer? _recomputeTimer;
  ScoredLyricCandidate? _best;
  ScoredLyricCandidate? _bestPlain;
  var _finishedSources = 0;
  var _anyResponded = false;
  var _softPaintDue = false;
  var _recomputeDirty = false;

  /// 首屏可显示候选（无合格同步候选时为空）。
  Future<ScoredLyricCandidate?> get firstPaint => _firstPaint.future;

  /// 全部来源结束或预算截止后的最终收束结果。
  Future<LyricRaceSettlement> get settled => _settled.future;

  void _run() {
    if (_sources.isEmpty) {
      _settle();
      return;
    }
    _deadlineTimer = Timer(_engine.deadline, _settle);
    _softPaintTimer = Timer(_engine.lowConfidencePaintAfter, () {
      _softPaintDue = true;
      _completeFirstPaintIfAny();
    });
    for (final source in _sources) {
      var sourceFailed = false;
      _subs.add(
        source
            .candidates(_query)
            .listen(
              _onCandidate,
              onError: (Object error) {
                sourceFailed = true;
                _engine.onSourceError?.call(source.label, error);
              },
              onDone: () {
                if (!sourceFailed) _anyResponded = true;
                _finishedSources++;
                if (_finishedSources >= _sources.length) _settle();
              },
            ),
      );
    }
  }

  void _onCandidate(LyricCandidate candidate) {
    if (_settled.isCompleted) return;
    final precleaned = candidate.isSynced
        ? _crossCache.cleanedFor(candidate)
        : null;
    final baseScore = LyricCandidateScorer.score(
      _query,
      candidate,
      precleaned: precleaned,
    );
    if (baseScore == null || baseScore < LyricMatchThresholds.lowConfidence) {
      return;
    }

    final identity = LyricCandidateScorer.identityEvidence(_query, candidate);
    if (!candidate.isSynced) {
      if (identity != LyricIdentityEvidence.confirmed) return;
      final currentPlain = _bestPlain;
      if (currentPlain == null || baseScore > currentPlain.score) {
        _bestPlain = ScoredLyricCandidate(candidate, baseScore);
      }
      return;
    }

    final key = '${candidate.source.name}::${candidate.sourceId}';
    final prev = _qualifiedByKey[key];
    if (prev != null &&
        !_isBetter(
          baseScore,
          candidate,
          ScoredLyricCandidate(prev.candidate, prev.baseScore),
        )) {
      return;
    }
    _qualifiedByKey[key] = (
      candidate: candidate,
      baseScore: baseScore,
      identity: identity,
    );
    _recomputeDirty = true;

    if (identity == LyricIdentityEvidence.confirmed &&
        baseScore >= LyricMatchThresholds.autoAccept &&
        _graceTimer == null &&
        !_firstPaint.isCompleted) {
      _graceTimer = Timer(_engine.firstPaintGrace, _completeFirstPaintIfAny);
    }

    if (_softPaintDue && !_firstPaint.isCompleted) {
      _flushPendingRecompute();
      _completeFirstPaintIfAny();
      return;
    }

    // 同一事件轮次内突发到达的多条候选合并至下一轮统一重算，防止连续微任务阻塞主线程。
    _recomputeTimer ??= Timer(Duration.zero, _flushPendingRecompute);
  }

  void _flushPendingRecompute() {
    _recomputeTimer?.cancel();
    _recomputeTimer = null;
    if (_settled.isCompleted || !_recomputeDirty) return;
    _recomputeDirty = false;
    _recomputeBest();

    final best = _best;
    if (best != null &&
        best.score >= LyricMatchThresholds.autoAccept &&
        _graceTimer == null &&
        !_firstPaint.isCompleted) {
      _graceTimer = Timer(_engine.firstPaintGrace, _completeFirstPaintIfAny);
    }
    if (_softPaintDue) _completeFirstPaintIfAny();
  }

  /// 基于已收集的全部合格同步候选执行跨源验证与借译文或借罗马音合并，并刷新当前最优候选。
  void _recomputeBest() {
    if (_qualifiedByKey.isEmpty) {
      _best = null;
      return;
    }

    // 构造跨源伙伴优先表（富轨与高分在前），确保验证与借轨优先命中并快速短路。
    final possible = _qualifiedByKey.values
        .where((entry) => entry.identity != LyricIdentityEvidence.manualOnly)
        .toList(growable: false);
    final partnerPool =
        possible
            .where(
              (entry) =>
                  entry.identity == LyricIdentityEvidence.confirmed ||
                  possible.any(
                    (peer) => _independentlyCorroborated(
                      entry.candidate,
                      peer.candidate,
                    ),
                  ),
            )
            .toList(growable: false)
          ..sort((a, b) {
            final richA =
                (a.candidate.hasTranslation ? 2 : 0) +
                (a.candidate.hasRomaji ? 1 : 0);
            final richB =
                (b.candidate.hasTranslation ? 2 : 0) +
                (b.candidate.hasRomaji ? 1 : 0);
            if (richA != richB) return richB.compareTo(richA);
            return b.baseScore.compareTo(a.baseScore);
          });

    // 候选按跨源增强后的理论最高上界降序评估，上界已严格低于当前最优时精确剪枝。
    final evalOrder = partnerPool.toList(growable: false)
      ..sort((a, b) {
        final maxA = _maxEnrichedScore(a.candidate, a.baseScore);
        final maxB = _maxEnrichedScore(b.candidate, b.baseScore);
        final cmp = maxB.compareTo(maxA);
        if (cmp != 0) return cmp;
        final capDiff =
            _capabilityRank(b.candidate) - _capabilityRank(a.candidate);
        if (capDiff != 0) return capDiff;
        return _sourceWordPriority(b.candidate) -
            _sourceWordPriority(a.candidate);
      });

    ScoredLyricCandidate? best;
    for (final entry in evalOrder) {
      final raw = entry.candidate;
      if (best != null &&
          _maxEnrichedScore(raw, entry.baseScore) < best.score - 1e-6) {
        break;
      }
      final others = <LyricCandidate>[
        for (final p in partnerPool)
          if (!identical(p.candidate, raw) && p.candidate.source != raw.source)
            p.candidate,
      ];
      final enriched = others.isEmpty
          ? CrossSourceEnrichment(
              candidate: raw,
              crossSourceAgreed: false,
              borrowedTranslation: false,
              borrowedRomaji: false,
            )
          : LyricMerger.enrichWithCrossSource(raw, others, cache: _crossCache);
      final score = LyricCandidateScorer.score(
        _query,
        enriched.candidate,
        crossSourceAgree: enriched.crossSourceAgreed,
        precleaned: _crossCache.cleanedFor(raw),
      );
      if (score == null || score < LyricMatchThresholds.lowConfidence) continue;
      final scored = ScoredLyricCandidate(
        enriched.candidate,
        score,
        crossSourceAgreed: enriched.crossSourceAgreed,
      );
      if (best == null || _isBetter(scored.score, scored.candidate, best)) {
        best = scored;
      }
    }
    _best = best;
  }

  /// 两个歌词服务只有分别取证、歌手不冲突且多行原文时间轴一致时才可支撑缺资料的自动采用。
  bool _independentlyCorroborated(LyricCandidate a, LyricCandidate b) {
    if (a.source == b.source) return false;
    // 网易云与按网易云歌曲编号命中的逐字库共享身份来源，不构成两份歌曲身份依据。
    const sharedLookup = {LyricSource.netease, LyricSource.amll};
    if (sharedLookup.contains(a.source) && sharedLookup.contains(b.source)) {
      return false;
    }
    if (a.artist.trim().isNotEmpty &&
        b.artist.trim().isNotEmpty &&
        LyricTextSimilarity.artistSimilarity(a.artist, b.artist) < 0.8) {
      return false;
    }
    final aligned = _crossCache.align(a, b);
    return aligned.matchedPairs >= 3 &&
        aligned.matchRatio >= LyricMerger.crossVerifyMinMatchRatio &&
        aligned.medianShiftSeconds.abs() <=
            LyricMerger.crossVerifyMaxMedianShiftSeconds;
  }

  /// 跨源增强后可能达到的严格得分上界：最多叠加交叉验证 0.05 与借译文 0.05。
  static double _maxEnrichedScore(LyricCandidate candidate, double baseScore) {
    return baseScore + 0.05 + (candidate.hasTranslation ? 0.0 : 0.05);
  }

  void _completeFirstPaintIfAny() {
    if (_recomputeDirty && !_settled.isCompleted) {
      _recomputeTimer?.cancel();
      _recomputeTimer = null;
      _recomputeDirty = false;
      _recomputeBest();
    }
    final best = _best;
    if (best != null && !_firstPaint.isCompleted) _firstPaint.complete(best);
  }

  /// 得分更高者胜；得分持平时按能力（逐字大于译文大于罗马音）与逐字源优先级择优。
  static bool _isBetter(
    double score,
    LyricCandidate candidate,
    ScoredLyricCandidate current,
  ) {
    const epsilon = 1e-6;
    if (score > current.score + epsilon) return true;
    if (score < current.score - epsilon) return false;
    final capDiff =
        _capabilityRank(candidate) - _capabilityRank(current.candidate);
    if (capDiff != 0) return capDiff > 0;
    return _sourceWordPriority(candidate) >
        _sourceWordPriority(current.candidate);
  }

  static int _capabilityRank(LyricCandidate c) =>
      (c.hasWordTiming ? 4 : 0) +
      (c.hasTranslation ? 2 : 0) +
      (c.hasRomaji ? 1 : 0);

  /// 同能力逐字来源优先级：社区精校 TTML 大于官方逐字大于普通来源。
  static int _sourceWordPriority(LyricCandidate c) {
    if (!c.hasWordTiming) return 0;
    return switch (c.source) {
      LyricSource.amll => 3,
      LyricSource.qq || LyricSource.netease => 2,
      LyricSource.local || LyricSource.lrclib => 1,
    };
  }

  void _settle({bool cancelled = false}) {
    if (_settled.isCompleted) return;
    _graceTimer?.cancel();
    _softPaintTimer?.cancel();
    _deadlineTimer?.cancel();
    _recomputeTimer?.cancel();
    _recomputeTimer = null;
    for (final sub in _subs) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
    if (_recomputeDirty || (_best == null && _qualifiedByKey.isNotEmpty)) {
      _recomputeDirty = false;
      _recomputeBest();
    }
    if (!_firstPaint.isCompleted) _firstPaint.complete(_best);
    final allScored = <ScoredLyricCandidate>[
      for (final entry in _qualifiedByKey.values)
        ScoredLyricCandidate(entry.candidate, entry.baseScore),
    ]..sort((a, b) => b.score.compareTo(a.score));

    _settled.complete(
      LyricRaceSettlement(
        best: _best,
        plainFallback: _bestPlain,
        allCandidates: allScored,
        anySourceResponded: _anyResponded,
        allSourcesFinished: _finishedSources >= _sources.length,
        cancelled: cancelled,
      ),
    );
  }

  /// 立即取消会话（切歌或停止播放），未完成的结果均以当前最优收束并标记为已取消。
  void cancel() => _settle(cancelled: true);
}
