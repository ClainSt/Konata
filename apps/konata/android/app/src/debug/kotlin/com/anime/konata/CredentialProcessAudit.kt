package com.anime.konata

import android.app.Service
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.FileObserver
import android.os.IBinder
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import java.io.File
import org.json.JSONObject

private const val AUDIT_PACKAGE = "com.anime.konata.android_audit.validation"
private const val REQUEST = "konata-credential-process-request"

/// 只在隔离调试包中监听验收请求；正式包和其他调试包不启动进程。
class CredentialProcessAuditProvider : ContentProvider() {
    private var observer: FileObserver? = null

    override fun onCreate(): Boolean {
        val host = context ?: return false
        if (host.packageName != AUDIT_PACKAGE) return true
        observer = object : FileObserver(host.filesDir.path, CLOSE_WRITE) {
            override fun onEvent(event: Int, path: String?) {
                when (path) {
                    REQUEST -> host.startService(Intent(host, CredentialProcessAuditService::class.java))
                    DUAL_WAL_REQUEST -> host.startService(Intent(host, DualWalCrashAuditService::class.java))
                }
            }
        }.also { it.startWatching() }
        return true
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
        selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?,
        selectionArgs: Array<out String>?): Int = 0
}

/// 私有独立进程运行同一测试入口，不接入正式宿主或媒体资源。
class CredentialProcessAuditService : Service() {
    private var engine: FlutterEngine? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (packageName != AUDIT_PACKAGE) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (engine == null) {
            engine = FlutterEngine(this).also {
                val library = JSONObject(File(filesDir, REQUEST).readText()).getString("library")
                require(library.startsWith("file:") && library.endsWith("/integration_test/android_credential_process_test.dart"))
                val bundle = FlutterInjector.instance().flutterLoader().findAppBundlePath()
                it.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(bundle, library, "credentialProcessAuditWorker")
                )
            }
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        engine?.destroy()
        engine = null
        super.onDestroy()
    }
}

private const val DUAL_WAL_REQUEST = "konata-dual-wal-crash-request"

/// 仅隔离调试包运行独立双库故障进程，不能由外部应用调用。
class DualWalCrashAuditService : Service() {
    private var engine: FlutterEngine? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (packageName != AUDIT_PACKAGE) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (engine == null) {
            engine = FlutterEngine(this).also {
                val library = JSONObject(File(filesDir, DUAL_WAL_REQUEST).readText()).getString("library")
                require(library.startsWith("file:") && library.endsWith("/integration_test/android_dual_wal_crash_test.dart"))
                val bundle = FlutterInjector.instance().flutterLoader().findAppBundlePath()
                it.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(bundle, library, "dualWalCrashAuditWorker")
                )
            }
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        engine?.destroy()
        engine = null
        super.onDestroy()
    }
}
