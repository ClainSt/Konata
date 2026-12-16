/// Konata v3 全屏视频播放舞台与 16:9 悬浮小窗业务包唯一公开出口。
///
/// 严禁跨包导入本包内部路径；所有调用方统一导入本文件。
library;

export 'src/data/mpv_thumbnail_service.dart';
export 'src/data/pip_recovery_store.dart';
export 'src/data/shader_discovery_service.dart';
export 'src/data/video_playback_preferences.dart';
export 'src/data/video_session_models.dart';
export 'src/manifest.dart';
export 'src/providers.dart';
export 'src/state/active_video_session_manager.dart';
export 'src/state/video_playback_controller.dart';
export 'src/state/video_playback_state.dart';
export 'src/ui/embedded_video_overlays.dart';
export 'src/ui/embedded_video_page.dart';
export 'src/ui/settings_external_tools_panel.dart';
export 'src/ui/settings_players_panel.dart';
export 'src/ui/video_cutout_symmetry.dart';
export 'src/ui/video_floating_mini_player.dart';
export 'src/ui/video_playback_capsule.dart';
export 'src/ui/video_probe_overlay.dart';
export 'src/ui/video_side_sheet.dart';
export 'src/ui/video_touch_gesture_layer.dart';
