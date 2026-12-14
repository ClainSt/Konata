import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

/// 选择时保留绑定编号，跨关键词选择多部作品后一次提交。
class BangumiWorkPicker extends StatefulWidget {
  const BangumiWorkPicker({
    super.key,
    required this.works,
    required this.onSync,
  });
  final List<({WorkId id, String title, int subject})> works;
  final ValueChanged<Map<WorkId, int>> onSync;

  @override
  State<BangumiWorkPicker> createState() => _BangumiWorkPickerState();
}

class _BangumiWorkPickerState extends State<BangumiWorkPicker> {
  final selected = <WorkId, int>{};
  String query = '';

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<KonataPalette>()!;
    final rows = widget.works
        .where(
          (w) =>
              query.isEmpty ||
              w.title.toLowerCase().contains(query) ||
              w.subject.toString() == query,
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        KonataSoftTextField(
          hintText: '搜索作品名或 Bangumi ID',
          prefixIcon: Icons.search_rounded,
          onChanged: (v) => setState(() => query = v.trim().toLowerCase()),
        ),
        const SizedBox(height: 8),
        if (rows.isEmpty)
          Text(
            '没有匹配的已绑定作品',
            style: TextStyle(color: tokens.textSecondary, fontSize: 13),
          )
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: ListView.builder(
              primary: false,
              shrinkWrap: true,
              itemCount: rows.length,
              itemBuilder: (context, i) {
                final row = rows[i];
                final checked = selected.containsKey(row.id);
                void toggle() => setState(() {
                  if (checked) {
                    selected.remove(row.id);
                  } else {
                    selected[row.id] = row.subject;
                  }
                });
                return Semantics(
                  checked: checked,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: toggle,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: [
                          Icon(
                            checked
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded,
                            size: 20,
                            color: checked
                                ? tokens.accent
                                : tokens.textSecondary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              row.title,
                              style: TextStyle(
                                fontSize: 13,
                                color: tokens.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '#${row.subject}',
                            style: TextStyle(
                              fontSize: 12,
                              color: tokens.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        const SizedBox(height: 8),
        KonataPillButton.primary(
          label: '同步所选 ${selected.length} 部',
          compact: true,
          onPressed: selected.isEmpty
              ? null
              : () => widget.onSync(Map.of(selected)),
        ),
      ],
    );
  }
}
