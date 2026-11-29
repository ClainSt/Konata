package com.anime.konata

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.ByteArrayOutputStream
import java.io.IOException

/// 授权目录只读桥：独立提供媒体路径解析及外部播放配置读取。
internal class AndroidGrantedFolderHost(
    private val contentResolver: ContentResolver,
    messenger: BinaryMessenger
) : AutoCloseable {
    private val profileChannel = MethodChannel(messenger, "konata/mpv_profile", StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue())
    private val mediaChannel = MethodChannel(messenger, "konata/local_media", StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue())

    init {
        profileChannel.setMethodCallHandler { call, result ->
            if (call.method != "read") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            try {
                val tree = Uri.parse(requireNotNull(call.argument<String>("folder")))
                val limit = requireNotNull(call.argument<Int>("limit"))
                result.success(readProfile(tree, limit))
            } catch (_: Exception) {
                result.error("profile_unavailable", "Cannot read configuration folder", null)
            }
        }
        mediaChannel.setMethodCallHandler { call, result ->
            if (call.method != "list" && call.method != "resolve") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            try {
                val tree = Uri.parse(requireNotNull(call.argument<String>("root")))
                require(contentResolver.persistedUriPermissions.any { it.uri == tree && it.isReadPermission })
                val relative = requireNotNull(call.argument<String>("relative"))
                val parts = if (relative.isEmpty()) emptyList() else relative.split('/')
                require(parts.size <= 64 && parts.all { it.isNotEmpty() && it != "." && it != ".." && !it.contains('\\') })
                var id = DocumentsContract.getTreeDocumentId(tree)
                for (part in parts) {
                    val matches = mediaChildren(tree, id).filter { it["name"] == part }
                    if (matches.size != 1) throw IOException("Media path unavailable")
                    id = matches.single()["id"] as String
                }
                if (call.method == "list") result.success(mediaChildren(tree, id))
                else result.success(DocumentsContract.buildDocumentUriUsingTree(tree, id).toString())
            } catch (_: Exception) {
                result.error("local_media_unavailable", "Cannot read granted media folder", null)
            }
        }
    }

    override fun close() {
        profileChannel.setMethodCallHandler(null)
        mediaChannel.setMethodCallHandler(null)
    }

    private fun mediaChildren(tree: Uri, parent: String): List<Map<String, Any?>> {
        val uri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent)
        val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE)
        return (contentResolver.query(uri, columns, null, null, null)
            ?: throw IOException("Folder unavailable")).use { cursor ->
            val entries = mutableListOf<Map<String, Any?>>()
            while (cursor.moveToNext()) {
                require(entries.size < 100000) { "Directory exceeds listing limit" }
                entries.add(mapOf("id" to cursor.getString(0), "name" to cursor.getString(1),
                    "directory" to (cursor.getString(2) == Document.MIME_TYPE_DIR),
                    "size" to if (cursor.isNull(3)) null else cursor.getLong(3)))
            }
            entries
        }
    }

    private fun readProfile(tree: Uri, limit: Int): Map<String, ByteArray> {
        require(contentResolver.persistedUriPermissions.any { it.uri == tree && it.isReadPermission })
        val root = DocumentsContract.getTreeDocumentId(tree)
        val document = DocumentsContract.buildDocumentUriUsingTree(tree, root)
        val exists = contentResolver.query(document, arrayOf(Document.COLUMN_DOCUMENT_ID),
            null, null, null)?.use { it.moveToFirst() } ?: false
        if (!exists) throw IOException("Folder unavailable")
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, root)
        val files = mutableMapOf<String, ByteArray>()
        val columns = arrayOf(Document.COLUMN_DISPLAY_NAME, Document.COLUMN_DOCUMENT_ID)
        val cursor = contentResolver.query(children, columns, null, null, null)
            ?: throw IOException("Folder unavailable")
        cursor.use {
            while (it.moveToNext()) {
                val name = it.getString(0)
                if (name != "mpv.conf" && name != "input.conf") continue
                require(name !in files)
                val uri = DocumentsContract.buildDocumentUriUsingTree(tree, it.getString(1))
                val input = contentResolver.openInputStream(uri) ?: throw IOException(name)
                files[name] = input.use { stream ->
                    val buffer = ByteArray(8192)
                    val output = ByteArrayOutputStream()
                    while (true) {
                        val count = stream.read(buffer)
                        if (count < 0) break
                        require(output.size() + count <= limit)
                        output.write(buffer, 0, count)
                    }
                    output.toByteArray()
                }
            }
        }
        return files
    }
}
