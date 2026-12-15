package com.anime.konata

import android.app.Activity
import android.content.pm.ActivityInfo
import android.os.Build
import android.view.WindowManager
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/// 播放窗口控制器：独立管理系统栏、亮度、方向及恢复原窗口状态。
internal class AndroidPlaybackWindowHost(private val activity: Activity) : AutoCloseable {
    private var channel: MethodChannel? = null
    private var playbackFullscreen = false
    private var addedKeepScreenOn = false
    private var previousBarsBehavior: Int? = null
    private var visibleBars = 0
    private var originalCutoutMode: Int? = null

    fun bind(messenger: BinaryMessenger) {
        val boundChannel = MethodChannel(messenger, "konata/playback_window")
        channel = boundChannel
        boundChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "begin" -> {
                    result.success(null)
                }
                "applyWindowMode" -> {
                    val args = call.arguments as? Map<*, *>
                    val landscape = args?.get("landscape") == true
                    val hideBars = args?.get("hideSystemBars") == true
                    setPlaybackFullscreen(hideBars)
                    activity.requestedOrientation = if (landscape) {
                        ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                    } else {
                        ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                    }
                    result.success(null)
                }
                "orientationLocked" -> {
                    val locked = call.arguments as? Boolean
                    if (locked == null) {
                        result.error("playback_inactive", "Playback window is unavailable", null)
                    } else {
                        // 锁定精确当前朝向（含反向横竖屏），解锁后恢复横屏传感器方向
                        activity.requestedOrientation = if (locked) ActivityInfo.SCREEN_ORIENTATION_LOCKED
                            else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                        result.success(locked)
                    }
                }
                "setLandscape" -> {
                    val landscape = call.arguments == true
                    activity.requestedOrientation = if (landscape) {
                        ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                    } else {
                        ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                    }
                    result.success(null)
                }
                "setBrightness" -> {
                    val v = (call.arguments as? Number)?.toDouble() ?: -1.0
                    setWindowBrightnessOverride(v)
                    result.success(null)
                }
                "setKeepScreenOn" -> {
                    setKeepScreenOn(call.arguments == true)
                    result.success(null)
                }
                "fullscreen" -> {
                    setPlaybackFullscreen(call.arguments == true)
                    result.success(null)
                }
                "isFullscreen" -> result.success(playbackFullscreen)
                "end" -> { endPlaybackWindow(); result.success(null) }
                else -> result.notImplemented()
            }
        }
    }

    fun onWindowFocusChanged(hasFocus: Boolean) {
        if (hasFocus && playbackFullscreen && !activity.isInPictureInPictureMode) {
            setPlaybackFullscreen(true)
        }
    }

    override fun close() {
        endPlaybackWindow()
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun setPlaybackFullscreen(enabled: Boolean) {
        val decor = activity.window.decorView
        val controller = WindowCompat.getInsetsController(activity.window, decor)
        val bars = WindowInsetsCompat.Type.systemBars()
        if (enabled) {
            if (previousBarsBehavior == null) {
                val insets = androidx.core.view.ViewCompat.getRootWindowInsets(decor)
                visibleBars = listOf(WindowInsetsCompat.Type.statusBars(), WindowInsetsCompat.Type.navigationBars())
                    .filter { insets?.isVisible(it) != false }.fold(0, Int::or)
                previousBarsBehavior = controller.systemBarsBehavior
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    val lp = activity.window.attributes
                    if (originalCutoutMode == null) {
                        originalCutoutMode = lp.layoutInDisplayCutoutMode
                    }
                    if (lp.layoutInDisplayCutoutMode != WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES) {
                        lp.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                        activity.window.attributes = lp
                    }
                }
                controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                controller.hide(bars)
                playbackFullscreen = true
            } catch (error: Exception) {
                if (!playbackFullscreen) {
                    try {
                        setPlaybackFullscreen(false)
                    } catch (rollback: Exception) {
                        error.addSuppressed(rollback)
                        android.util.Log.e("KonataPlaybackWindow", "沉浸模式回滚失败", rollback)
                    }
                }
                throw error
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val savedCutout = originalCutoutMode
                if (savedCutout != null) {
                    val lp = activity.window.attributes
                    lp.layoutInDisplayCutoutMode = savedCutout
                    activity.window.attributes = lp
                    originalCutoutMode = null
                }
            }
            val savedBehavior = previousBarsBehavior
            if (savedBehavior != null) {
                controller.systemBarsBehavior = savedBehavior
                controller.show(visibleBars)
                previousBarsBehavior = null
            }
            playbackFullscreen = false
        }
    }

    private fun setWindowBrightnessOverride(value: Double) {
        val lp = activity.window.attributes
        lp.screenBrightness = if (value < 0.0) {
            WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        } else {
            value.toFloat().coerceIn(0.01f, 1.0f)
        }
        activity.window.attributes = lp
    }

    // 只归还播放器自行添加的标志，保留宿主原先已有的常亮请求。
    private fun setKeepScreenOn(enabled: Boolean) {
        val window = activity.window
        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
        if (enabled && (window.attributes.flags and flag) == 0) {
            window.addFlags(flag)
            addedKeepScreenOn = true
        } else if (!enabled && addedKeepScreenOn) {
            window.clearFlags(flag)
            addedKeepScreenOn = false
        }
    }

    private fun endPlaybackWindow() {
        setKeepScreenOn(false)
        setPlaybackFullscreen(false)
        setWindowBrightnessOverride(-1.0)
        activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
    }
}
