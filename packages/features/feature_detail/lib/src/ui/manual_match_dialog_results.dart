part of 'manual_match_dialog.dart';

extension _ManualMatchDialogStateResults on _ManualMatchDialogState {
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
                onChanged: (v) => _updateIfMounted(() => _directMediaType = v),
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
              onSelect: (subject) => _updateIfMounted(() => _selectedBgm = subject),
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
                onPressed: () => _updateIfMounted(_resetSubject),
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
                onChanged: (next) => _updateIfMounted(() => _selectedHybridSeason = next),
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
