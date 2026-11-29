package com.anime.konata

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Rect
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.view.PixelCopy
import android.view.ScrollCaptureCallback
import android.view.ScrollCaptureSession
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterSurfaceView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.function.Consumer
import kotlin.math.max
import kotlin.math.min

/// 原生长截屏桥：协调系统滚动捕获、Flutter 路由及表面分段像素复制。
internal class AndroidScrollCaptureHost(
    private val activity: Activity,
    private val mainHandler: Handler
) : AutoCloseable {
    private var scrollCaptureChannel: MethodChannel? = null
    var captureFlutterSurface: FlutterSurfaceView? = null
    private var scrollHasTarget = false
    private var scrollTargetRect = Rect()

    fun bind(messenger: BinaryMessenger) {
        scrollCaptureChannel = MethodChannel(messenger, "konata/scroll_capture").also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "updateScrollTarget" -> {
                        val args = call.arguments as? Map<*, *>
                        val hasTarget = args?.get("hasTarget") == true
                        val left = (args?.get("leftPx") as? Number)?.toInt() ?: 0
                        val top = (args?.get("topPx") as? Number)?.toInt() ?: 0
                        val right = (args?.get("rightPx") as? Number)?.toInt() ?: 0
                        val bottom = (args?.get("bottomPx") as? Number)?.toInt() ?: 0
                        scrollHasTarget = hasTarget && right > left && bottom > top
                        if (scrollHasTarget) {
                            scrollTargetRect.set(left, top, right, bottom)
                        } else {
                            scrollTargetRect.setEmpty()
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            installScrollCaptureCallback()
        }
    }

    override fun close() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                activity.window.decorView.setScrollCaptureCallback(null)
            } catch (_: Exception) {}
        }
        scrollCaptureChannel?.setMethodCallHandler(null)
        scrollCaptureChannel = null
        captureFlutterSurface = null
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private fun installScrollCaptureCallback() {
        // 始终让系统询问当前路由，不依赖异步缓存是否已更新。
        activity.window.decorView.scrollCaptureHint = android.view.View.SCROLL_CAPTURE_HINT_INCLUDE
        activity.window.decorView.setScrollCaptureCallback(object : ScrollCaptureCallback {
            private var captureWindowRect = Rect()

            override fun onScrollCaptureSearch(
                signal: CancellationSignal,
                onReady: Consumer<Rect>
            ) {
                if (signal.isCanceled) {
                    onReady.accept(Rect())
                    return
                }
                val channel = scrollCaptureChannel
                if (channel == null) {
                    onReady.accept(Rect())
                    return
                }
                var delivered = false
                fun finish(rect: Rect) {
                    if (delivered) return
                    delivered = true
                    onReady.accept(if (signal.isCanceled) Rect() else rect)
                }
                val timeout = Runnable { finish(Rect()) }
                mainHandler.postDelayed(timeout, 500)
                channel.invokeMethod("queryScrollTarget", null, object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        mainHandler.removeCallbacks(timeout)
                        val map = result as? Map<*, *>
                        val rect = Rect(
                            (map?.get("leftPx") as? Number)?.toInt() ?: 0,
                            (map?.get("topPx") as? Number)?.toInt() ?: 0,
                            (map?.get("rightPx") as? Number)?.toInt() ?: 0,
                            (map?.get("bottomPx") as? Number)?.toInt() ?: 0
                        )
                        finish(if (map?.get("ready") == true && !rect.isEmpty) rect else Rect())
                    }

                    override fun error(code: String, msg: String?, details: Any?) {
                        mainHandler.removeCallbacks(timeout)
                        finish(Rect())
                    }

                    override fun notImplemented() {
                        mainHandler.removeCallbacks(timeout)
                        finish(Rect())
                    }
                })
            }

            override fun onScrollCaptureStart(
                session: ScrollCaptureSession,
                signal: CancellationSignal,
                onReady: Runnable
            ) {
                if (signal.isCanceled) return
                activity.runOnUiThread {
                    val channel = scrollCaptureChannel
                    if (channel == null) {
                        onReady.run()
                        return@runOnUiThread
                    }
                    channel.invokeMethod("beginCapture", null, object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            val map = result as? Map<*, *>
                            val left = (map?.get("leftPx") as? Number)?.toInt() ?: scrollTargetRect.left
                            val top = (map?.get("topPx") as? Number)?.toInt() ?: scrollTargetRect.top
                            val right = (map?.get("rightPx") as? Number)?.toInt() ?: scrollTargetRect.right
                            val bottom = (map?.get("bottomPx") as? Number)?.toInt() ?: scrollTargetRect.bottom
                            captureWindowRect = if (map?.get("ready") == true &&
                                right > left && bottom > top && !signal.isCanceled) {
                                Rect(left, top, right, bottom)
                            } else {
                                Rect()
                            }
                            onReady.run()
                        }

                        override fun error(code: String, msg: String?, details: Any?) {
                            captureWindowRect = Rect()
                            onReady.run()
                        }

                        override fun notImplemented() {
                            captureWindowRect = Rect()
                            onReady.run()
                        }
                    })
                }
            }

            override fun onScrollCaptureImageRequest(
                session: ScrollCaptureSession,
                signal: CancellationSignal,
                captureArea: Rect,
                onComplete: Consumer<Rect>
            ) {
                if (signal.isCanceled) {
                    onComplete.accept(Rect())
                    return
                }
                activity.runOnUiThread {
                    val channel = scrollCaptureChannel
                    if (channel == null || captureWindowRect.isEmpty) {
                        onComplete.accept(Rect())
                        return@runOnUiThread
                    }
                    val args = mapOf("requestedTopPx" to captureArea.top.toDouble())
                    channel.invokeMethod("scrollToCaptureArea", args, object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            if (signal.isCanceled) {
                                onComplete.accept(Rect())
                                return
                            }
                            val map = result as? Map<*, *>
                            if (map?.get("ok") != true) {
                                onComplete.accept(Rect())
                                return
                            }
                            val actualDelta = (map["actualDeltaPx"] as? Number)?.toInt() ?: 0
                            val viewLeft = (map["leftPx"] as? Number)?.toInt() ?: captureWindowRect.left
                            val viewTop = (map["topPx"] as? Number)?.toInt() ?: captureWindowRect.top
                            val viewRight = (map["rightPx"] as? Number)?.toInt() ?: captureWindowRect.right
                            val viewBottom = (map["bottomPx"] as? Number)?.toInt() ?: captureWindowRect.bottom
                            val winHeight = max(0, viewBottom - viewTop)
                            val winWidth = max(0, viewRight - viewLeft)
                            if (winWidth <= 0 || winHeight <= 0) {
                                onComplete.accept(Rect())
                                return
                            }

                            // 将逻辑请求区与当前视口偏移对齐，计算可见裁剪矩形
                            val reqStart = captureArea.top
                            val reqEnd = captureArea.bottom
                            val visStart = max(reqStart, actualDelta)
                            val visEnd = min(reqEnd, actualDelta + winHeight)
                            if (visEnd <= visStart) {
                                onComplete.accept(Rect())
                                return
                            }

                            val localTop = visStart - actualDelta
                            val stripHeight = visEnd - visStart
                            val copyLeft = viewLeft + max(0, captureArea.left)
                            val copyRight = min(viewRight, viewLeft + captureArea.right)
                            val copyWidth = copyRight - copyLeft
                            if (copyWidth <= 0 || stripHeight <= 0) {
                                onComplete.accept(Rect())
                                return
                            }

                            val srcRect = Rect(copyLeft, viewTop + localTop, copyRight, viewTop + localTop + stripHeight)
                            // Flutter 使用独立 SurfaceView。Window 的缓冲区不包含其实际画面。
                            val surface = captureFlutterSurface
                            if (surface == null || !surface.holder.surface.isValid) {
                                onComplete.accept(Rect())
                                return
                            }
                            val location = IntArray(2)
                            surface.getLocationInWindow(location)
                            val surfaceRect = Rect(srcRect).apply {
                                offset(-location[0], -location[1])
                            }
                            if (!Rect(0, 0, surface.width, surface.height).contains(surfaceRect)) {
                                onComplete.accept(Rect())
                                return
                            }
                            val bitmap = Bitmap.createBitmap(copyWidth, stripHeight, Bitmap.Config.ARGB_8888)
                            try {
                                PixelCopy.request(surface, surfaceRect, bitmap, { copyResult ->
                                    try {
                                        if (copyResult == PixelCopy.SUCCESS && !signal.isCanceled) {
                                            val resultRect = Rect(
                                                copyLeft - viewLeft,
                                                visStart,
                                                copyRight - viewLeft,
                                                visEnd
                                            )
                                            val canvas: Canvas? = try {
                                                session.surface.lockCanvas(null)
                                            } catch (_: Exception) {
                                                try {
                                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                                        session.surface.lockHardwareCanvas()
                                                    } else {
                                                        null
                                                    }
                                                } catch (_: Exception) {
                                                    null
                                                }
                                            }
                                            if (canvas != null) {
                                                try {
                                                    canvas.drawBitmap(bitmap, 0f, 0f, null)
                                                } finally {
                                                    try {
                                                        session.surface.unlockCanvasAndPost(canvas)
                                                    } catch (_: Exception) {}
                                                }
                                                onComplete.accept(resultRect)
                                            } else {
                                                onComplete.accept(Rect())
                                            }
                                        } else {
                                            onComplete.accept(Rect())
                                        }
                                    } finally {
                                        bitmap.recycle()
                                    }
                                }, mainHandler)
                            } catch (_: Exception) {
                                bitmap.recycle()
                                onComplete.accept(Rect())
                            }
                        }

                        override fun error(code: String, msg: String?, details: Any?) {
                            onComplete.accept(Rect())
                        }

                        override fun notImplemented() {
                            onComplete.accept(Rect())
                        }
                    })
                }
            }

            override fun onScrollCaptureEnd(onReady: Runnable) {
                activity.runOnUiThread {
                    val channel = scrollCaptureChannel
                    if (channel == null) {
                        onReady.run()
                        return@runOnUiThread
                    }
                    channel.invokeMethod("endCapture", null, object : MethodChannel.Result {
                        override fun success(result: Any?) = onReady.run()
                        override fun error(code: String, msg: String?, details: Any?) = onReady.run()
                        override fun notImplemented() = onReady.run()
                    })
                }
            }
        })
    }
}
