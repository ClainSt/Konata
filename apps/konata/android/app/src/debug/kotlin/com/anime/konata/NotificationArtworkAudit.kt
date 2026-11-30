package com.anime.konata

import android.app.Notification
import android.app.NotificationManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.res.Configuration
import android.database.Cursor
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSession
import android.net.Uri
import android.os.FileObserver
import android.os.Handler
import android.os.Looper
import java.io.File
import org.json.JSONObject

/// 仅隔离调试包查询自身真实通知和系统媒体会话，绝不读取其他应用通知。
class NotificationArtworkAuditProvider : ContentProvider() {
    private var observer: FileObserver? = null
    private val handler = Handler(Looper.getMainLooper())
    private val requestName = "request.json"

    override fun onCreate(): Boolean {
        val host = context ?: return false
        if (host.packageName != "com.anime.konata.android_audit.validation") return true
        // 独立目录避免同进程内多个 FileObserver 监听同一路径时共享底层 watch descriptor。
        val directory = File(host.filesDir, "konata-notification-audit")
        check(directory.isDirectory || directory.mkdirs())
        observer = object : FileObserver(directory.path, CLOSE_WRITE) {
            override fun onEvent(event: Int, path: String?) {
                if (path == requestName) handler.post { respond(host, directory) }
            }
        }.also { it.startWatching() }
        return true
    }

    @Suppress("DEPRECATION")
    private fun respond(host: Context, directory: File) {
        val request = JSONObject(File(directory, requestName).readText())
        val seq = request.getInt("seq")
        require(seq in 1..10000)
        val result = JSONObject().put("seq", seq)
        try {
            val manager = host.getSystemService(NotificationManager::class.java)
            val owned = manager.activeNotifications.singleOrNull {
                it.packageName == host.packageName && it.id == KonataMediaPlaybackService.NOTIFICATION_ID
            }?.notification
            val token = owned?.extras?.getParcelable<MediaSession.Token>(Notification.EXTRA_MEDIA_SESSION)
            val controller = token?.let { MediaController(host, it) }
            require(controller == null || controller.packageName == host.packageName)
            val metadata = controller?.metadata
            val largeIcon = owned?.getLargeIcon()
            val art = metadata?.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
            val displayArt = metadata?.getBitmap(MediaMetadata.METADATA_KEY_ART)
            result.put("present", owned != null)
                .put("notificationTitle", owned?.extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: "")
                .put("sessionTitle", metadata?.getString(MediaMetadata.METADATA_KEY_TITLE) ?: "")
                .put("largeIcon", largeIcon != null)
                .put("albumArt", art != null)
                .put("displayArt", displayArt != null)
                .put("artWidth", art?.width ?: 0)
                .put("artHeight", art?.height ?: 0)
                .put("playbackState", controller?.playbackState?.state ?: 0)
                .put("nightMode", host.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK)
            when (request.getString("action")) {
                "state" -> Unit
                "pause" -> requireNotNull(controller).transportControls.pause()
                "play" -> requireNotNull(controller).transportControls.play()
                else -> error("未知验收操作")
            }
        } catch (error: Exception) {
            result.put("error", error.javaClass.simpleName)
        }
        val target = File(directory, "response-$seq.json")
        val temporary = File(host.filesDir, "${target.name}.tmp")
        temporary.writeText(result.toString())
        check(temporary.renameTo(target))
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
        selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}
