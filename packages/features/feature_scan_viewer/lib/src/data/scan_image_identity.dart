import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';

/// 图片的路径和实际读取位置。显示名称、凭据更新时间等不会改变画面。
typedef ScanImageIdentity = ({
  String id,
  String sourceId,
  SourceId? resolvedSourceId,
  MediaSourceKind? kind,
  String? root,
  String? user,
  String relativePath,
  int fileSize,
  String? remoteFileId,
});

/// 判断重扫后的图片是否仍能复用旧卡片与宽高比。
ScanImageIdentity scanImageIdentity(
  MediaVariant page,
  MediaSourceView? source,
) => (
  id: page.id,
  sourceId: page.sourceId,
  resolvedSourceId: source?.id,
  kind: source?.kind,
  root: source?.location,
  user: source?.username,
  relativePath: page.relativePath,
  fileSize: page.fileSize,
  remoteFileId: page.remoteFileId,
);

/// 限制长期浏览时的比例索引。不同路径的在途请求即使逆序返回也不会互相覆盖。
final class ScanAspectRatios {
  static const _limit = 8192;
  final _values = <(String, ScanImageIdentity?), double>{};
  final _latest = <String, ScanImageIdentity?>{};

  /// 未指定物理文件时仅供按编号查询最近测得的比例。
  double? lookup(String id, [ScanImageIdentity? image]) =>
      _values[(id, image ?? _latest[id])];

  /// 记录有效比例，仅在画面需要变化时返回真。
  bool store(String id, ScanImageIdentity? image, double value) {
    if (!value.isFinite || value <= 0) return false;
    final ratio = value.clamp(
      ImageHeaderParser.minAspectRatio,
      ImageHeaderParser.maxAspectRatio,
    );
    final key = (id, image);
    final previous = _values.remove(key);
    _values[key] = ratio;
    _latest[id] = image;
    if (_values.length > _limit) {
      final oldest = _values.keys.first;
      _values.remove(oldest);
      if (_latest[oldest.$1] == oldest.$2) _latest.remove(oldest.$1);
    }
    return previous == null || (previous - ratio).abs() >= 0.002;
  }

  /// 释放索引中持有的路径与比例。
  void clear() {
    _values.clear();
    _latest.clear();
  }
}
