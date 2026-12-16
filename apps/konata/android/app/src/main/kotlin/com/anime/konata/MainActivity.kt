package com.anime.konata

import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.AudioMixerAttributes
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.MediaStore
import android.util.Rational
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs
import io.flutter.embedding.android.FlutterSurfaceView
import io.flutter.embedding.android.RenderMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.math.roundToInt

/// Android 主活动宿主：承载硬件视频表面、音频焦点、窗口亮度/全屏控制及原生画中画生命周期。
class MainActivity : FlutterActivity() {
    companion object {
        private const val ACTION_PIP_CONTROL = "com.anime.konata.ACTION_PIP_CONTROL"
        private const val EXTRA_PIP_COMMAND = "pip_command"
        private const val REQ_PREV = 7101
        private const val REQ_TOGGLE = 7102
        private const val REQ_NEXT = 7103
    }

    private val playbackWindowHost = AndroidPlaybackWindowHost(this)
    private var audioFocusChannel: MethodChannel? = null
    private var audioRouteChannel: MethodChannel? = null
    private var mediaSessionChannel: MethodChannel? = null
    private var pipChannel: MethodChannel? = null
    private var underlaySurfaceHost: AndroidUnderlaySurfaceHost? = null
    private var documentTreeBridge: AndroidDocumentTreeBridge? = null
    private var grantedFolderHost: AndroidGrantedFolderHost? = null
    private var audioFocusRequest: AudioFocusRequest? = null
    private var pipReceiverRegistered = false
    private var noisyReceiverRegistered = false
    private var audioDeviceCallbackRegistered = false
    private val mainHandler = Handler(Looper.getMainLooper())
    private val scrollCaptureHost = AndroidScrollCaptureHost(this, mainHandler)
    private var lazyIoExecutor: ExecutorService? = null

    private fun ioExecutor(): ExecutorService {
        return lazyIoExecutor ?: Executors.newSingleThreadExecutor().also { lazyIoExecutor = it }
    }

    private var pipEligible = false
    private var pipIsPlaying = false
    private var pipCanPrevious = false
    private var pipCanNext = false
    private var pipAspectNumerator = 16
    private var pipAspectDenominator = 9
    private var activePipAspect: Rational? = null
    private var pipSourceRect: Rect? = null
    private var inPipState = false
    private var lastPipExitMillis = 0L

    private val audioManager by lazy { getSystemService(AUDIO_SERVICE) as AudioManager }
    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { change ->
        val eventName = when (change) {
            AudioManager.AUDIOFOCUS_LOSS -> "loss"
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> "lossTransient"
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> "duck"
            AudioManager.AUDIOFOCUS_GAIN -> "gain"
            else -> null
        } ?: return@OnAudioFocusChangeListener
        // 系统音频焦点变更时立即通知播放协调器暂停、压低音量或恢复播放
        runOnUiThread { audioFocusChannel?.invokeMethod("focusChange", eventName) }
    }

    private val pipControlReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != ACTION_PIP_CONTROL) return
            val cmd = intent.getStringExtra(EXTRA_PIP_COMMAND) ?: return
            runOnUiThread { pipChannel?.invokeMethod("action", cmd) }
        }
    }

    /// 通道一：监听系统 `ACTION_AUDIO_BECOMING_NOISY` 外设拔出防爆音广播。
    private val becomingNoisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != AudioManager.ACTION_AUDIO_BECOMING_NOISY) return
            runOnUiThread {
                audioRouteChannel?.invokeMethod("outputDeviceRemoved", "becoming_noisy")
            }
        }
    }

    /// 通道二：监听系统 `AudioDeviceCallback` 外接耳机/USB DAC/蓝牙设备插拔事件。
    private val audioDeviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            val removedExternal = removedDevices.any { isExternalAudioOutput(it) }
            if (removedExternal) {
                runOnUiThread {
                    audioRouteChannel?.invokeMethod("outputDeviceRemoved", "device_callback_removed")
                }
            }
        }

        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            val external = addedDevices.firstOrNull { isExternalAudioOutput(it) } ?: return
            val fingerprint = "android_${external.type}_${external.id}"
            runOnUiThread {
                audioRouteChannel?.invokeMethod("outputDeviceAdded", fingerprint)
            }
        }
    }

    private fun isExternalAudioOutput(info: AudioDeviceInfo): Boolean {
        if (!info.isSink) return false
        return when (info.type) {
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLE_HEADSET,
            AudioDeviceInfo.TYPE_HDMI -> true
            else -> false
        }
    }

    override fun getRenderMode(): RenderMode {
        // 显式锁定表面直出模式，消除离屏 TextureView 双拷贝与额外全屏显存占用。
        return RenderMode.surface
    }

    override fun getBackgroundMode(): FlutterActivityLaunchConfigs.BackgroundMode {
        // 开启透明通道以支撑底层 Underlay 原画表面透出与跨页悬浮视频小窗零拷贝直出。
        return FlutterActivityLaunchConfigs.BackgroundMode.transparent
    }

    override fun onFlutterSurfaceViewCreated(flutterSurfaceView: FlutterSurfaceView) {
        super.onFlutterSurfaceViewCreated(flutterSurfaceView)
        scrollCaptureHost.captureFlutterSurface = flutterSurfaceView
        // 显式覆写 Flutter 透明模式默认施加的 setZOrderOnTop(true)：
        // 将 Flutter 表面精确锚定在 MediaOverlay 层（严格位于底层索引 0 视频 SurfaceView 之上，
        // 同时保持在窗口 DecorView 顶层浮层与 PixelCopy.request(window, ...) 体系之内）。
        flutterSurfaceView.setZOrderOnTop(false)
        flutterSurfaceView.setZOrderMediaOverlay(true)
        flutterSurfaceView.holder.setFormat(PixelFormat.TRANSLUCENT)
    }

    private fun shouldDisableImpellerForCurrentDevice(): Boolean {
        val hardware = Build.HARDWARE.orEmpty().lowercase()
        // 转译 ARM64 的模拟器上，Impeller 与视频表面并用可能导致宿主软件渲染器退出。
        // 仅切换 Flutter 界面渲染，保留原生视频表面与硬件解码。
        if (hardware == "ranchu" && Build.SUPPORTED_64_BIT_ABIS.firstOrNull() == "x86_64" &&
            "arm64-v8a" in Build.SUPPORTED_64_BIT_ABIS
        ) return true

        // 联发科设备上 Vulkan 与原生视频渲染并发时可能耗尽缓冲区。
        val board = Build.BOARD.orEmpty().lowercase()
        val socManufacturer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Build.SOC_MANUFACTURER.orEmpty().lowercase()
        } else {
            ""
        }
        val socModel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Build.SOC_MODEL.orEmpty().lowercase()
        } else {
            ""
        }
        return hardware.startsWith("mt") ||
            board.startsWith("mt") ||
            socManufacturer.contains("mediatek") ||
            socModel.startsWith("mt")
    }

    override fun getFlutterEngineFlags(): List<String> {
        val flags = super.getFlutterEngineFlags().toMutableList()
        if (shouldDisableImpellerForCurrentDevice()) {
            if (flags.none { it.startsWith("--enable-impeller") }) {
                flags.add("--enable-impeller=false")
            }
        } else if (flags.none { it.startsWith("--impeller-backend=") }) {
            flags.add("--impeller-backend=opengles")
        }
        if (flags.none { it.startsWith("--enable-hcpp-and-surface-control") }) {
            flags.add("--enable-hcpp-and-surface-control=false")
        }
        return flags
    }

    private fun ensurePipReceiverRegistered() {
        if (pipReceiverRegistered) return
        ContextCompat.registerReceiver(
            this,
            pipControlReceiver,
            IntentFilter(ACTION_PIP_CONTROL),
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
        pipReceiverRegistered = true
    }

    private fun ensureAudioRouteMonitoringRegistered() {
        if (!noisyReceiverRegistered) {
            ContextCompat.registerReceiver(
                this,
                becomingNoisyReceiver,
                IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY),
                ContextCompat.RECEIVER_NOT_EXPORTED
            )
            noisyReceiverRegistered = true
        }
        if (!audioDeviceCallbackRegistered) {
            try {
                audioManager.registerAudioDeviceCallback(audioDeviceCallback, mainHandler)
                audioDeviceCallbackRegistered = true
            } catch (_: Exception) {}
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
    }

    override fun onDestroy() {
        if (pipReceiverRegistered) {
            try {
                unregisterReceiver(pipControlReceiver)
            } catch (_: Exception) {}
            pipReceiverRegistered = false
        }
        if (noisyReceiverRegistered) {
            try {
                unregisterReceiver(becomingNoisyReceiver)
            } catch (_: Exception) {}
            noisyReceiverRegistered = false
        }
        if (audioDeviceCallbackRegistered) {
            try {
                audioManager.unregisterAudioDeviceCallback(audioDeviceCallback)
            } catch (_: Exception) {}
            audioDeviceCallbackRegistered = false
        }
        documentTreeBridge?.close()
        documentTreeBridge = null
        lazyIoExecutor?.shutdownNow()
        lazyIoExecutor = null
        super.onDestroy()
    }

    private fun requestPlaybackAudioFocus(): Boolean {
        val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val request = audioFocusRequest ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                .setAcceptsDelayedFocusGain(false)
                .setWillPauseWhenDucked(false)
                .setOnAudioFocusChangeListener(audioFocusListener).build()
                .also { audioFocusRequest = it }
            audioManager.requestAudioFocus(request)
        } else {
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(
                audioFocusListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN
            )
        }
        return granted == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    private fun abandonPlaybackAudioFocus() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            audioFocusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            audioFocusRequest = null
        } else {
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(audioFocusListener)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        scrollCaptureHost.close()
        playbackWindowHost.close()
        abandonPlaybackAudioFocus()
        KonataMediaSessionDispatcher.onTransportCommand = null
        mediaSessionChannel?.setMethodCallHandler(null)
        mediaSessionChannel = null
        audioFocusChannel?.setMethodCallHandler(null)
        audioFocusChannel = null
        audioRouteChannel?.setMethodCallHandler(null)
        audioRouteChannel = null
        pipChannel?.setMethodCallHandler(null)
        pipChannel = null
        grantedFolderHost?.close()
        grantedFolderHost = null
        underlaySurfaceHost?.destroy()
        underlaySurfaceHost = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun requestedPipAspect(): Rational {
        val rawRatio = if (pipAspectNumerator > 0 && pipAspectDenominator > 0) {
            pipAspectNumerator.toFloat() / pipAspectDenominator.toFloat()
        } else {
            16f / 9f
        }
        // 严格钳制画中画宽高比在 0.42 ~ 2.39 安全区间内
        val safeRatio = rawRatio.coerceIn(0.42f, 2.39f)
        return Rational((safeRatio * 1000f).roundToInt().coerceIn(420, 2390), 1000)
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun buildPipParams(): PictureInPictureParams {
        val rational = activePipAspect ?: requestedPipAspect()
        val actions = ArrayList<RemoteAction>(3)
        actions.add(
            buildPipRemoteAction(
                requestCode = REQ_PREV,
                iconRes = android.R.drawable.ic_media_previous,
                title = "上一话",
                command = "previous",
                enabled = pipCanPrevious
            )
        )
        actions.add(
            buildPipRemoteAction(
                requestCode = REQ_TOGGLE,
                iconRes = if (pipIsPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                title = if (pipIsPlaying) "暂停" else "播放",
                command = "togglePlayPause",
                enabled = true
            )
        )
        actions.add(
            buildPipRemoteAction(
                requestCode = REQ_NEXT,
                iconRes = android.R.drawable.ic_media_next,
                title = "下一话",
                command = "next",
                enabled = pipCanNext
            )
        )

        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(rational)
            .setActions(actions)

        if (!isInPictureInPictureMode) {
            val rect = pipSourceRect ?: underlaySurfaceHost?.visibleVideoRect()
            if (rect != null && rect.width() > 0 && rect.height() > 0) {
                // 动画只取与目标宽高比对应的居中视频区域。
                val ratio = rational.toDouble()
                val width = rect.width()
                val height = rect.height()
                val hint = Rect(rect)
                if (width.toDouble() / height > ratio) {
                    val inset = ((width - height * ratio) / 2).roundToInt()
                    hint.inset(inset, 0)
                } else {
                    val inset = ((height - width / ratio) / 2).roundToInt()
                    hint.inset(0, inset)
                }
                builder.setSourceRectHint(hint)
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(pipEligible)
            builder.setSeamlessResizeEnabled(true)
        }
        return builder.build()
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun buildPipRemoteAction(
        requestCode: Int,
        iconRes: Int,
        title: String,
        command: String,
        enabled: Boolean
    ): RemoteAction {
        val intent = Intent(ACTION_PIP_CONTROL)
            .setPackage(packageName)
            .putExtra(EXTRA_PIP_COMMAND, command)
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val pendingIntent = PendingIntent.getBroadcast(this, requestCode, intent, flags)
        val icon = Icon.createWithResource(this, iconRes)
        return RemoteAction(icon, title, title, pendingIntent).apply {
            isEnabled = enabled
        }
    }

    private fun applyLivePipParamsIfSupported() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S || isInPictureInPictureMode) {
            try {
                setPictureInPictureParams(buildPipParams())
            } catch (_: Exception) {}
        }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // 全版本离开前台时均按实时资格兜底触发系统画中画，兼容三键导航与 HOME 键切后台
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (pipEligible && !isInPictureInPictureMode) {
                try {
                    enterPictureInPictureMode(buildPipParams())
                } catch (_: Exception) {}
            }
        }
    }

    override fun onResume() {
        super.onResume()
        lastPipExitMillis = 0L
    }

    override fun onStop() {
        val exitedPipRecently = inPipState ||
            (lastPipExitMillis > 0L && (System.currentTimeMillis() - lastPipExitMillis) < 1200L)
        if (exitedPipRecently) {
            inPipState = false
            lastPipExitMillis = 0L
            runOnUiThread {
                pipChannel?.invokeMethod("pipDismissed", null)
            }
        }
        super.onStop()
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        inPipState = isInPictureInPictureMode
        activePipAspect = if (isInPictureInPictureMode) requestedPipAspect() else null
        underlaySurfaceHost?.setSystemPip(isInPictureInPictureMode)
        if (!isInPictureInPictureMode) applyLivePipParamsIfSupported()
        lastPipExitMillis = if (isInPictureInPictureMode) 0L else System.currentTimeMillis()
        runOnUiThread {
            pipChannel?.invokeMethod("pipChanged", isInPictureInPictureMode)
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        playbackWindowHost.onWindowFocusChanged(hasFocus)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        documentTreeBridge?.close()
        documentTreeBridge = AndroidDocumentTreeBridge(contentResolver, messenger)
        MethodChannel(messenger, "konata/network").setMethodCallHandler { call, result ->
            if (call.method == "isMeteredNetwork") {
                try {
                    val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager
                    if (cm == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    val active = cm.activeNetwork
                    val caps = if (active != null) cm.getNetworkCapabilities(active) else null
                    val isCellular = caps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) == true
                    val isMetered = cm.isActiveNetworkMetered || isCellular
                    result.success(isMetered)
                } catch (_: Exception) {
                    result.success(false)
                }
                return@setMethodCallHandler
            }
            if (call.method != "proxy") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val rawUrl = call.arguments as? String
            ioExecutor().execute {
                try {
                    val uri = java.net.URI(rawUrl ?: "")
                    require(uri.scheme == "https" || uri.scheme == "http")
                    val routes = java.net.ProxySelector.getDefault()?.select(uri)
                        ?: listOf(java.net.Proxy.NO_PROXY)
                    val value = routes.map { proxy ->
                        when (proxy.type()) {
                            java.net.Proxy.Type.DIRECT -> "DIRECT"
                            java.net.Proxy.Type.HTTP -> {
                                val address = proxy.address() as java.net.InetSocketAddress
                                val host = address.hostString
                                require(!host.contains(';') && !host.any { it.isWhitespace() })
                                val literal = if (host.contains(':')) "[$host]" else host
                                "PROXY $literal:${address.port}"
                            }
                            else -> throw IOException("Unsupported system proxy")
                        }
                    }.joinToString("; ")
                    require(value.isNotEmpty())
                    runOnUiThread { result.success(value) }
                } catch (_: Exception) {
                    runOnUiThread {
                        result.error("proxy_unavailable", "Cannot resolve system proxy", null)
                    }
                }
            }
        }
        audioFocusChannel = MethodChannel(messenger, "konata/audio_focus").also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "request" -> result.success(requestPlaybackAudioFocus())
                    "abandon" -> { abandonPlaybackAudioFocus(); result.success(null) }
                    else -> result.notImplemented()
                }
            }
        }
        audioRouteChannel = MethodChannel(messenger, "konata/audio_route").also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "startMonitoring" -> {
                        ensureAudioRouteMonitoringRegistered()
                        result.success(true)
                    }
                    "negotiateBitPerfectUsb" -> {
                        ensureAudioRouteMonitoringRegistered()
                        val sampleRate = (call.argument<Number>("sampleRateHz"))?.toInt() ?: 48000
                        val enable = call.argument<Boolean>("enable") ?: true
                        result.success(negotiateAndroidBitPerfectUsb(sampleRate, enable))
                    }
                    else -> result.notImplemented()
                }
            }
        }
        mediaSessionChannel = MethodChannel(messenger, "konata/media_session").also { channel ->
            KonataMediaSessionDispatcher.onTransportCommand = { command, positionMs ->
                runOnUiThread {
                    val payload = HashMap<String, Any?>(2)
                    payload["command"] = command
                    if (positionMs != null) {
                        payload["positionMs"] = positionMs
                    }
                    channel.invokeMethod("onMediaAction", payload)
                }
            }
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "update" -> {
                        val args = call.arguments as? Map<*, *>
                        result.success(args != null &&
                            KonataMediaSessionDispatcher.updateFromDart(applicationContext, args))
                    }
                    "stop" -> {
                        KonataMediaSessionDispatcher.stopFromDart(applicationContext)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        pipChannel = MethodChannel(messenger, "konata/pip").also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "syncState" -> {
                        val args = call.arguments as? Map<*, *>
                        if (args != null) {
                            pipEligible = args["eligible"] == true
                            if (pipEligible) {
                                ensurePipReceiverRegistered()
                            }
                            pipIsPlaying = args["isPlaying"] == true
                            pipCanPrevious = args["canPrevious"] == true
                            pipCanNext = args["canNext"] == true
                            pipAspectNumerator = (args["aspectNumerator"] as? Number)?.toInt() ?: 16
                            pipAspectDenominator = (args["aspectDenominator"] as? Number)?.toInt() ?: 9
                            val l = (args["left"] as? Number)?.toInt()
                            val t = (args["top"] as? Number)?.toInt()
                            val r = (args["right"] as? Number)?.toInt()
                            val b = (args["bottom"] as? Number)?.toInt()
                            pipSourceRect = if (l != null && t != null && r != null && b != null && r > l && b > t) {
                                Rect(l, t, r, b)
                            } else {
                                null
                            }
                            applyLivePipParamsIfSupported()
                        }
                        result.success(null)
                    }
                    "enter" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !isInPictureInPictureMode) {
                            val entered = try {
                                enterPictureInPictureMode(buildPipParams())
                            } catch (_: Exception) {
                                false
                            }
                            result.success(entered)
                        } else {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        MethodChannel(messenger, "konata/artwork").setMethodCallHandler { call, result ->
            if (call.method != "openDirectory") {
                result.notImplemented()
            } else try {
                val uri = DocumentsContract.buildDocumentUri("$packageName.artwork", "artwork")
                val intent = Intent(Intent.ACTION_VIEW).setDataAndType(uri, Document.MIME_TYPE_DIR)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                try { startActivity(intent) } catch (_: android.content.ActivityNotFoundException) {
                    startActivity(Intent(Intent.ACTION_OPEN_DOCUMENT).setType("image/*")
                        .addCategory(Intent.CATEGORY_OPENABLE)
                        .putExtra(DocumentsContract.EXTRA_INITIAL_URI, uri))
                }
                result.success(null)
            } catch (_: Exception) {
                result.error("artwork_unavailable", "Cannot open artwork directory", null)
            }
        }
        underlaySurfaceHost?.destroy()
        underlaySurfaceHost = AndroidUnderlaySurfaceHost(this, messenger)
        MethodChannel(messenger, "konata/media_store").setMethodCallHandler { call, result ->
            if (call.method != "saveImageToGallery") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val sourcePath = call.argument<String>("sourcePath").orEmpty()
            val displayName = call.argument<String>("displayName").orEmpty()
            val albumName = call.argument<String>("albumName").orEmpty().ifBlank { "Konata" }
            val mimeType = call.argument<String>("mimeType").orEmpty().ifBlank { "image/png" }
            ioExecutor().execute {
                val sourceFile = File(sourcePath)
                try {
                    require(sourceFile.isFile && sourceFile.length() > 0L) {
                        "Screenshot source file unavailable"
                    }
                    val savedUri = publishImageToMediaStore(
                        sourceFile = sourceFile,
                        displayName = displayName.ifBlank { sourceFile.name },
                        albumName = albumName,
                        mimeType = mimeType
                    )
                    runOnUiThread { result.success(savedUri) }
                } catch (e: Exception) {
                    runOnUiThread {
                        result.error("media_store_failed", e.message ?: "Failed to publish image", null)
                    }
                } finally {
                    try {
                        if (sourceFile.exists()) {
                            sourceFile.delete()
                        }
                    } catch (_: Exception) {}
                }
            }
        }
        playbackWindowHost.bind(messenger)
        scrollCaptureHost.bind(messenger)
        grantedFolderHost?.close()
        grantedFolderHost = AndroidGrantedFolderHost(contentResolver, messenger)
    }

    /// 通过 `MediaStore` `IS_PENDING` 事务机制原子写入系统相册图片目录，异常时自动回滚待定记录。
    private fun publishImageToMediaStore(
        sourceFile: File,
        displayName: String,
        albumName: String,
        mimeType: String
    ): String {
        val safeAlbum = albumName.replace(Regex("""[\\/:*?"<>|]+"""), "_").trim().ifEmpty { "Konata" }
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, displayName)
            put(MediaStore.Images.Media.MIME_TYPE, mimeType)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                put(
                    MediaStore.Images.Media.RELATIVE_PATH,
                    "${Environment.DIRECTORY_PICTURES}/$safeAlbum"
                )
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
        }
        val uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("Cannot create MediaStore gallery entry")
        try {
            val out = contentResolver.openOutputStream(uri)
                ?: throw IOException("Cannot open MediaStore output stream")
            out.use { output ->
                FileInputStream(sourceFile).use { input ->
                    input.copyTo(output, bufferSize = 32768)
                }
                output.flush()
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val completeValues = ContentValues().apply {
                    put(MediaStore.Images.Media.IS_PENDING, 0)
                }
                contentResolver.update(uri, completeValues, null, null)
            }
            return uri.toString()
        } catch (e: Exception) {
            try {
                contentResolver.delete(uri, null, null)
            } catch (_: Exception) {}
            throw e
        }
    }

    /// Android 14+ 原生 `MIXER_BEHAVIOR_BIT_PERFECT` USB DAC 混音器逐位直通协商。
    private fun negotiateAndroidBitPerfectUsb(
        preferredSampleRateHz: Int,
        enable: Boolean
    ): Map<String, Any> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            return mapOf(
                "supported" to false,
                "engaged" to false,
                "operationSucceeded" to !enable,
                "detail" to "需要 Android 14 (API 34) 及以上系统以支持原生 USB 逐位直通"
            )
        }
        val mediaAttrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()
        val usbDevice = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            .firstOrNull {
                it.type == AudioDeviceInfo.TYPE_USB_DEVICE ||
                    it.type == AudioDeviceInfo.TYPE_USB_HEADSET
            }
            ?: return mapOf(
                "supported" to false,
                "engaged" to false,
                "operationSucceeded" to !enable,
                "detail" to "当前未连接外接 USB DAC 音频设备"
            )

        if (!enable) {
            val cleared = try {
                audioManager.getPreferredMixerAttributes(mediaAttrs, usbDevice) == null ||
                    audioManager.clearPreferredMixerAttributes(mediaAttrs, usbDevice)
            } catch (error: Exception) {
                android.util.Log.w("KonataAudioRoute", "撤销 USB 混音属性失败：${error.javaClass.simpleName}")
                false
            }
            return mapOf(
                "supported" to true,
                "engaged" to false,
                "operationSucceeded" to cleared,
                "deviceName" to (usbDevice.productName?.toString() ?: "USB DAC"),
                "detail" to if (cleared) "已恢复系统默认混音路由" else "无法确认 USB 直通属性已撤销"
            )
        }

        val supported = try {
            audioManager.getSupportedMixerAttributes(usbDevice)
        } catch (_: Exception) {
            emptyList()
        }
        val bitPerfectList = supported.filter {
            it.mixerBehavior == AudioMixerAttributes.MIXER_BEHAVIOR_BIT_PERFECT
        }
        if (bitPerfectList.isEmpty()) {
            return mapOf(
                "supported" to false,
                "engaged" to false,
                "deviceName" to (usbDevice.productName?.toString() ?: "USB DAC"),
                "detail" to "该 USB 设备未向系统宣告 MIXER_BEHAVIOR_BIT_PERFECT 能力"
            )
        }
        val chosen = bitPerfectList.firstOrNull {
            it.format.sampleRate == preferredSampleRateHz
        } ?: return mapOf(
            "supported" to true,
            "engaged" to false,
            "operationSucceeded" to false,
            "detail" to "设备没有与请求采样率匹配的逐位混音格式"
        )
        val ok = try {
            audioManager.setPreferredMixerAttributes(mediaAttrs, usbDevice, chosen)
        } catch (_: Exception) {
            false
        }
        return mapOf(
            "supported" to true,
            "engaged" to ok,
            "operationSucceeded" to ok,
            "deviceName" to (usbDevice.productName?.toString() ?: "USB DAC"),
            "sampleRateHz" to chosen.format.sampleRate,
            "detail" to if (ok) "已协商 Android 14+ 原生 USB 逐位直通" else "系统拒绝设置逐位混音器属性"
        )
    }
}
