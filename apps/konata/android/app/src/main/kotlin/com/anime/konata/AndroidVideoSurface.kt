package com.anime.konata

import android.app.Activity
import android.content.Context
import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.graphics.Outline
import android.graphics.PixelFormat
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.Gravity
import android.view.PixelCopy
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import kotlin.math.abs
import kotlin.math.max

/// Android 根窗口底层（Underlay）原画视频表面宿主。
///
/// 将原生 `SurfaceView` 直接挂载于 `Activity` 根容器最底层（位于透明 `FlutterSurfaceView` 之下），
/// 彻底消除 `PlatformView` 跨线程同步掉帧与 Z-Order 竞态，使全部 Flutter 弹窗、侧栏与下拉菜单物理天然覆盖在实时视频小窗之上。
class AndroidUnderlaySurfaceHost(
    private val activity: Activity,
    messenger: BinaryMessenger
) : SurfaceHolder.Callback {
    companion object {
        const val CHANNEL_NAME = "konata/android_underlay_surface"
    }

    private val rgb10A2Supported by lazy { supportsRgb10A2() }

    // EGL 按最小位数筛选，播放内核还要求四个通道位数完全一致。
    private fun supportsRgb10A2(): Boolean {
        val display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        if (display == EGL14.EGL_NO_DISPLAY ||
            !EGL14.eglInitialize(display, null, 0, null, 0)) return false
        try {
            val attributes = intArrayOf(
                EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT,
                EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                EGL14.EGL_RED_SIZE, 10, EGL14.EGL_GREEN_SIZE, 10,
                EGL14.EGL_BLUE_SIZE, 10, EGL14.EGL_ALPHA_SIZE, 2,
                EGL14.EGL_NONE
            )
            val count = IntArray(1)
            if (!EGL14.eglChooseConfig(display, attributes, 0, null, 0, 0, count, 0) ||
                count[0] == 0) return false
            val configs = arrayOfNulls<EGLConfig>(count[0])
            if (!EGL14.eglChooseConfig(display, attributes, 0, configs, 0, configs.size, count, 0)) {
                return false
            }
            val value = IntArray(1)
            return configs.any { config ->
                config != null && (4..10 step 2).all { index ->
                    EGL14.eglGetConfigAttrib(display, config, attributes[index], value, 0) &&
                        value[0] == attributes[index + 1]
                }
            }
        } finally {
            EGL14.eglTerminate(display)
        }
    }

    private var surfaceView: SurfaceView? = null
    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val main = Handler(Looper.getMainLooper())
    private val references = mutableListOf<Long>()
    private val pendingRetiredReferences = mutableSetOf<Long>()
    private var current = 0L
    private var width = 0
    private var height = 0
    private var format = PixelFormat.UNKNOWN
    private var copying = false
    private var attachedToRoot = false
    private var displayListenerRegistered = false
    private var disposed = false
    private var lastLeft = Int.MIN_VALUE
    private var lastTop = Int.MIN_VALUE
    private var lastWidth = -1
    private var lastHeight = -1
    private var lastRadiusPx = -1f
    // 同一圆角提供者跟随最新尺寸，缩放时不重复分配对象或追加布局后的任务。
    private val roundedOutline = object : ViewOutlineProvider() {
        override fun getOutline(target: View, outline: Outline) {
            val w = if (target.width > 0) target.width else lastWidth
            val h = if (target.height > 0) target.height else lastHeight
            if (w > 0 && h > 0 && lastRadiusPx > 0.5f) {
                outline.setRoundRect(0, 0, w, h, lastRadiusPx)
            }
        }
    }
    private var systemPip = false
    private var displays: DisplayManager? = null
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) = Unit
        override fun onDisplayRemoved(id: Int) = refreshDisplay()
        override fun onDisplayChanged(id: Int) = refreshDisplay()
    }
    private var lastHdrPeak = -1
    private val helperClass by lazy {
        Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper")
    }
    private val retain by lazy {
        helperClass.getDeclaredMethod("newGlobalObjectRef", Any::class.java).apply {
            isAccessible = true
        }
    }
    private val release by lazy {
        helperClass.getDeclaredMethod("deleteGlobalObjectRef", Long::class.javaPrimitiveType).apply {
            isAccessible = true
        }
    }

    init {
        // 严格惰性初始化：空载浏览期不创建 SurfaceView、不加载 mediakitandroidhelper 原生库、不注册显示监听。
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "supportsRgb10A2" -> result.success(rgb10A2Supported)
                "show" -> {
                    val v = ensureAttachedToRoot()
                    val args = call.arguments as? Map<*, *>
                    if (v != null && args != null) {
                        applyRectFromArgs(v, args)
                    }
                    if (v != null && v.visibility != View.VISIBLE) {
                        v.visibility = View.VISIBLE
                    }
                    val retained = ensureValidSurfaceRetained()
                    if (retained) {
                        channel.invokeMethod("changed", state())
                    }
                    result.success(if (current == 0L) null else state())
                }
                "setRect" -> {
                    val v = ensureAttachedToRoot()
                    val args = call.arguments as? Map<*, *>
                    if (v != null && args != null) {
                        applyRectFromArgs(v, args)
                        if (v.visibility != View.VISIBLE) {
                            v.visibility = View.VISIBLE
                        }
                    }
                    result.success(null)
                }
                "hide" -> {
                    hideView()
                    result.success(null)
                }
                "current" -> {
                    ensureValidSurfaceRetained()
                    result.success(if (current == 0L) null else state())
                }
                "capturePrecision" -> capture(
                    result,
                    false,
                    call.argument<Boolean>("pq") == true,
                    call.argument<Boolean>("packed10") == true
                )
                "captureFrame" -> capture(
                    result,
                    true,
                    call.argument<Boolean>("pq") == true,
                    call.argument<Boolean>("packed10") == true
                )
                "release" -> {
                    val reference = (call.arguments as? Number)?.toLong()
                    if (reference != null) {
                        if (reference != current && references.contains(reference)) {
                            scheduleRetiredRelease(reference)
                        }
                    } else {
                        retireAllReferencesDeferred()
                    }
                    result.success(null)
                }
                "releaseAll" -> {
                    hideView()
                    retireAllReferencesDeferred()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun ensureAttachedToRoot(): SurfaceView? {
        if (disposed) return null
        val existing = surfaceView
        if (existing != null && attachedToRoot) return existing
        val contentRoot = activity.findViewById<ViewGroup>(android.R.id.content) ?: return null
        val created = existing ?: SurfaceView(activity).also { sv ->
            // 严格保持默认窗口底层 Z 序，位于 `BackgroundMode.transparent` 的上层 Flutter 画布之后。
            sv.setZOrderOnTop(false)
            sv.setZOrderMediaOverlay(false)
            sv.visibility = View.GONE
            sv.holder.addCallback(this)
            sv.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ ->
                if (lastRadiusPx > 0.5f) {
                    v.invalidateOutline()
                }
            }
            surfaceView = sv
        }
        if (!displayListenerRegistered) {
            val dm = displays ?: (activity.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager).also {
                displays = it
            }
            dm.registerDisplayListener(displayListener, main)
            displayListenerRegistered = true
        }
        if (!attachedToRoot) {
            val lp = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
                Gravity.TOP or Gravity.START
            )
            contentRoot.addView(created, 0, lp)
            attachedToRoot = true
        }
        return created
    }

    /// 进入系统画中画后由原生父容器直接驱动尺寸，避免 Flutter 往返布局延迟。
    fun setSystemPip(active: Boolean) {
        if (systemPip == active) return
        systemPip = active
        val view = surfaceView ?: return
        lastLeft = Int.MIN_VALUE
        lastTop = Int.MIN_VALUE
        lastWidth = -1
        lastHeight = -1
        lastRadiusPx = -1f
        if (active) fillPipViewport(view)
    }

    fun visibleVideoRect(): Rect? {
        val view = surfaceView ?: return null
        val rect = Rect()
        return if (view.visibility == View.VISIBLE && view.getGlobalVisibleRect(rect)
            && rect.width() > 0 && rect.height() > 0) rect else null
    }

    private fun fillPipViewport(view: SurfaceView) {
        val lp = view.layoutParams as? FrameLayout.LayoutParams ?: return
        if (lp.width != ViewGroup.LayoutParams.MATCH_PARENT ||
            lp.height != ViewGroup.LayoutParams.MATCH_PARENT ||
            lp.leftMargin != 0 || lp.topMargin != 0) {
            lp.width = ViewGroup.LayoutParams.MATCH_PARENT
            lp.height = ViewGroup.LayoutParams.MATCH_PARENT
            lp.leftMargin = 0
            lp.topMargin = 0
            view.layoutParams = lp
        }
        view.clipToOutline = false
        view.outlineProvider = ViewOutlineProvider.BACKGROUND
    }

    private fun applyRectFromArgs(view: SurfaceView, args: Map<*, *>) {
        if (systemPip) {
            fillPipViewport(view)
            return
        }
        val leftPx = (args["leftPx"] as? Number)?.toInt() ?: 0
        val topPx = (args["topPx"] as? Number)?.toInt() ?: 0
        val rightPx = (args["rightPx"] as? Number)?.toInt() ?: 0
        val bottomPx = (args["bottomPx"] as? Number)?.toInt() ?: 0
        val radiusPx = ((args["radiusPx"] as? Number)?.toFloat() ?: 0f).coerceAtLeast(0f)

        val targetW = max(1, rightPx - leftPx)
        val targetH = max(1, bottomPx - topPx)
        val sizeChanged = targetW != lastWidth || targetH != lastHeight
        if (leftPx != lastLeft || topPx != lastTop || sizeChanged) {
            lastLeft = leftPx
            lastTop = topPx
            lastWidth = targetW
            lastHeight = targetH
            val lp = (view.layoutParams as? FrameLayout.LayoutParams)
                ?: FrameLayout.LayoutParams(targetW, targetH, Gravity.TOP or Gravity.START)
            lp.width = targetW
            lp.height = targetH
            lp.leftMargin = leftPx
            lp.topMargin = topPx
            lp.gravity = Gravity.TOP or Gravity.START
            view.layoutParams = lp
        }

        val radiusChanged = abs(radiusPx - lastRadiusPx) > 0.25f
        if (radiusChanged) {
            lastRadiusPx = radiusPx
            val rounded = radiusPx > 0.5f
            val provider = if (rounded) roundedOutline else ViewOutlineProvider.BACKGROUND
            if (view.outlineProvider !== provider) view.outlineProvider = provider
            if (view.clipToOutline != rounded) view.clipToOutline = rounded
            view.invalidateOutline()
        }
        // 尺寸变化由 ensureAttachedToRoot 的布局监听统一更新轮廓。
    }

    private fun hideView() {
        val view = surfaceView
        if (view != null) {
            if (view.visibility != View.GONE) {
                view.visibility = View.GONE
            }
            view.clipToOutline = false
        }
        lastLeft = Int.MIN_VALUE
        lastTop = Int.MIN_VALUE
        lastWidth = -1
        lastHeight = -1
        lastRadiusPx = -1f
    }

    /// 延迟 500ms 释放已退役的 JNI 全局引用，确保 libmpv 后台渲染线程完成解绑后再回收，杜绝跨线程悬垂崩溃。
    private fun scheduleRetiredRelease(reference: Long) {
        references.remove(reference)
        if (!pendingRetiredReferences.add(reference)) return
        main.postDelayed({
            if (pendingRetiredReferences.remove(reference)) {
                release.invoke(null, reference)
            }
        }, 500L)
    }

    private fun retireAllReferencesDeferred() {
        current = 0L
        if (references.isNotEmpty()) {
            val snapshot = references.toList()
            references.clear()
            snapshot.forEach { scheduleRetiredRelease(it) }
        }
    }

    private fun releaseAllReferences() {
        if (references.isNotEmpty()) {
            references.forEach { release.invoke(null, it) }
            references.clear()
        }
        if (pendingRetiredReferences.isNotEmpty()) {
            pendingRetiredReferences.forEach { release.invoke(null, it) }
            pendingRetiredReferences.clear()
        }
        current = 0L
    }

    /// 处理极速关闭后立即重开视频时的竞态：若底层 `SurfaceView` 在 GONE->VISIBLE 间尚未销毁，
    /// 直接复取有效 `Surface` 全局引用，避免 `surfaceCreated` 不再重复回调导致黑屏或 `wid=0`。
    private fun ensureValidSurfaceRetained(): Boolean {
        if (disposed || current != 0L) return false
        val v = surfaceView ?: return false
        if (v.visibility != View.VISIBLE) return false
        val holder = v.holder
        val surface = holder.surface ?: return false
        if (!surface.isValid) return false
        val frame = holder.surfaceFrame
        val w = if (frame.width() > 0) frame.width() else v.width
        val h = if (frame.height() > 0) frame.height() else v.height
        if (w <= 0 || h <= 0) return false
        current = retain.invoke(null, surface) as Long
        references.add(current)
        this.width = w
        this.height = h
        return true
    }

    private fun hdrPeak(): Int {
        val display = surfaceView?.display ?: activity.window?.decorView?.display
        val caps = display?.hdrCapabilities ?: return 0
        if (!caps.supportedHdrTypes.contains(Display.HdrCapabilities.HDR_TYPE_HDR10)) return 0
        val peak = caps.desiredMaxLuminance
        // 未识别或无效峰值数据时回落至标准 SDR 渲染路径。
        return if (peak.isFinite() && peak in 100f..10000f) peak.toInt() else 0
    }

    private fun refreshDisplay() {
        if (disposed || current == 0L) return
        val peak = hdrPeak()
        if (peak != lastHdrPeak) {
            channel.invokeMethod("changed", state())
        }
    }

    private fun state(): Map<String, Any> {
        lastHdrPeak = hdrPeak()
        val displayId = surfaceView?.display?.displayId ?: activity.window?.decorView?.display?.displayId ?: -1
        return mapOf(
            "wid" to current,
            "width" to width,
            "height" to height,
            "holderFormat" to format,
            "references" to references.size,
            "hdrPeak" to lastHdrPeak,
            "displayId" to displayId
        )
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        if (disposed) return
        if (current == 0L) {
            current = retain.invoke(null, holder.surface) as Long
            references.add(current)
        }
        val frame = holder.surfaceFrame
        if (frame.width() > 0 && frame.height() > 0) {
            this.width = frame.width()
            this.height = frame.height()
            channel.invokeMethod("changed", state())
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        if (disposed) return
        this.format = format
        this.width = width
        this.height = height
        if (current == 0L) {
            current = retain.invoke(null, holder.surface) as Long
            references.add(current)
        }
        channel.invokeMethod("changed", state())
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        current = 0L
        channel.invokeMethod("lost", null)
    }

    /// 随宿主引擎清理同步拆卸底层表面、注销回调并释放残留 JNI 引用。
    fun destroy() {
        if (disposed) return
        disposed = true
        if (displayListenerRegistered) {
            displays?.unregisterDisplayListener(displayListener)
            displayListenerRegistered = false
        }
        val view = surfaceView
        if (view != null) {
            view.holder.removeCallback(this)
            hideView()
            (view.parent as? ViewGroup)?.removeView(view)
            surfaceView = null
        }
        attachedToRoot = false
        releaseAllReferences()
        channel.setMethodCallHandler(null)
    }

    private fun capture(result: MethodChannel.Result, fullFrame: Boolean, pq: Boolean, packed10: Boolean) {
        val view = surfaceView
        if (disposed || copying || view == null || current == 0L || width !in 1..8192 || height <= 0 ||
            width.toLong() * height > 16777216
        ) {
            result.error("surface_unavailable", "Native surface is unavailable", null)
            return
        }
        if (pq && Build.VERSION.SDK_INT < 34) {
            result.error("capture_unsupported", "PQ diagnostic readback requires Android 14", null)
            return
        }
        if (packed10 && Build.VERSION.SDK_INT < 33) {
            result.error("capture_unsupported", "RGB10 diagnostic readback requires Android 13", null)
            return
        }
        copying = true
        // 默认仅截取单行扫描样本；全帧回读仅用于显式诊断请求，且缓冲不落盘、不逐帧运行。
        val space = if (pq) {
            ColorSpace.get(ColorSpace.Named.BT2020_PQ)
        } else {
            ColorSpace.get(ColorSpace.Named.SRGB)
        }
        val bitmap = Bitmap.createBitmap(
            width,
            if (fullFrame) height else 1,
            if (packed10) Bitmap.Config.RGBA_1010102 else Bitmap.Config.RGBA_F16,
            true,
            space
        )
        val region = if (fullFrame) {
            Rect(0, 0, width, height)
        } else {
            Rect(0, height / 2, width, height / 2 + 1)
        }
        PixelCopy.request(view, region, bitmap, { status ->
            try {
                if (status != PixelCopy.SUCCESS) {
                    result.error("surface_copy_failed", "PixelCopy status $status", null)
                } else {
                    val bytes = ByteBuffer.allocate(bitmap.byteCount).order(ByteOrder.LITTLE_ENDIAN)
                    bitmap.copyPixelsToBuffer(bytes)
                    bytes.rewind()
                    val levels = List(3) { mutableSetOf<Int>() }
                    repeat(bitmap.width) {
                        if (packed10) {
                            val pixel = bytes.int
                            repeat(3) { component ->
                                levels[component].add((pixel ushr (component * 10)) and 1023)
                            }
                        } else {
                            repeat(3) { component -> levels[component].add(bytes.short.toInt()) }
                            bytes.short
                        }
                    }
                    val hash = MessageDigest.getInstance("SHA-256").digest(bytes.array())
                        .joinToString("") { "%02x".format(it.toInt() and 255) }
                    result.success(
                        state() + mapOf(
                            "readback" to (if (packed10) "RGBA_1010102" else "RGBA_F16"),
                            "colorSpace" to space.name,
                            "rowSha256" to hash,
                            "redLevels" to levels[0].size,
                            "greenLevels" to levels[1].size,
                            "blueLevels" to levels[2].size
                        ) + if (fullFrame) {
                            mapOf("pixels" to bytes.array(), "rowBytes" to bitmap.rowBytes)
                        } else {
                            emptyMap<String, Any>()
                        }
                    )
                }
            } finally {
                bitmap.recycle()
                copying = false
            }
        }, main)
    }
}
