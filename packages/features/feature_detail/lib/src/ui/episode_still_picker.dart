import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_frame_commit.dart';
import '../state/work_detail_controller.dart';
import 'video_frame_candidates_grid.dart';

/// 单集只展示当前视频的候选帧。关闭或换批不会写入图库。
class EpisodeStillPicker extends StatefulWidget {
  const EpisodeStillPicker({super.key, required this.controller, required this.item});

  final WorkDetailController controller;
  final DetailFrameSource item;

  @override
  State<EpisodeStillPicker> createState() => _EpisodeStillPickerState();
}

class _EpisodeStillPickerState extends State<EpisodeStillPicker> {
  List<VideoFrameSample> _frames = const [];
  int _selected = 0;
  int _batch = 0;
  bool _extracting = false;
  bool _saving = false;
  ModalRoute<dynamic>? _route;

  bool _cancelled() => !mounted || _route?.isActive == false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    if (_batch == 0) _load();
  }

  Future<void> _load() async {
    if (_saving || _extracting) return;
    setState(() => _extracting = true);
    const phases = VideoFrameSamplePlan.galleryPhaseOffsets;
    final offset = phases[_batch++ % phases.length];
    try {
      final frames = await widget.controller.episodeCandidates(widget.item, offset, _cancelled);
      if (!mounted || _cancelled()) return;
      if (frames.isEmpty) {
        showKonataToast(context, '未取到可用画面，请检查视频后重试。', isError: true);
        return;
      }
      _frames = frames;
      _selected = 0;
    } catch (_) {
      if (mounted && !_cancelled()) showKonataToast(context, '读取视频失败，请重试。', isError: true);
    } finally {
      if (!_cancelled()) setState(() => _extracting = false);
    }
  }

  Future<void> _save() async {
    if (_saving || _extracting || _frames.isEmpty) return;
    setState(() => _saving = true);
    try {
      final saved = await widget.controller.savePickedStill(widget.item, _frames[_selected], _cancelled);
      if (!mounted || _cancelled()) return;
      if (saved) {
        dismissCurrentKonataPopup(context);
      } else {
        showKonataToast(context, '视频或剧照已变更，请重新打开选图。', isError: true);
      }
    } catch (_) {
      if (mounted && !_cancelled()) showKonataToast(context, '保存缩略图失败，请检查本机存储。', isError: true);
    } finally {
      if (!_cancelled()) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _extracting || _saving;
    return KonataGlassDialog(
      width: 940,
      height: 620,
      title: '抽帧补图 · ${widget.item.episode.title ?? widget.item.variant.fileName}',
      actions: [
        KonataPillButton.ghost(
          key: const ValueKey('still_picker_refresh'),
          compact: true,
          label: _extracting
              ? '抽帧中…'
              : _frames.isEmpty
              ? '重试'
              : '换一批',
          onPressed: busy ? null : _load,
        ),
        KonataPillButton.primary(
          key: const ValueKey('still_picker_save'),
          compact: true,
          label: _saving ? '保存中…' : '设为缩略图',
          onPressed: busy || _frames.isEmpty ? null : _save,
        ),
      ],
      child: _frames.isEmpty
          ? Center(child: _extracting ? const CircularProgressIndicator() : const Text('没有可用的画面'))
          : KonataDraggableScrollbar(
              builder: (_, ctrl) => GridView.builder(
                controller: ctrl,
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 320,
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  childAspectRatio: 16 / 9,
                ),
                itemCount: _frames.length,
                itemBuilder: (_, i) => VideoFrameCandidateTile(
                  key: ValueKey('still_frame_$i'),
                  sample: _frames[i],
                  selected: _selected == i,
                  onTap: () {
                    if (!busy) setState(() => _selected = i);
                  },
                ),
              ),
            ),
    );
  }
}
