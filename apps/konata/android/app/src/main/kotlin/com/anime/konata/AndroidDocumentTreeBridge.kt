package com.anime.konata

import android.content.ContentResolver
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.Os
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.FileNotFoundException

/// 系统目录授权的读取服务；所有 IO 在串行后台队列执行，描述符随会话释放。
internal class AndroidDocumentTreeBridge(
    private val resolver: ContentResolver,
    messenger: BinaryMessenger,
) : AutoCloseable {
    private data class Entry(val id: String, val name: String, val directory: Boolean,
        val size: Long?, val modified: Long?) {
        fun row() = mapOf("name" to name, "directory" to directory, "size" to size, "modified" to modified)
    }

    private class Session(val tree: Uri, val rootId: String) {
        val paths = LinkedHashMap<String, Entry>(64, 0.75f, true)
        val handles = mutableMapOf<Long, ParcelFileDescriptor>()

        fun remember(path: String, entry: Entry) {
            paths[path] = entry
            while (paths.size > 4096) paths.remove(paths.keys.first())
        }

        fun close() {
            handles.values.forEach { fd -> runCatching { fd.close() } }
            handles.clear()
            paths.clear()
        }
    }

    private val channel = MethodChannel(messenger, "konata/document_tree",
        StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue())
    private val sessions = mutableMapOf<Long, Session>()
    private var nextId = 1L
    private var closed = false

    init { channel.setMethodCallHandler(::handle) }

    private fun hasGrant(tree: Uri) = resolver.persistedUriPermissions.any {
        it.isReadPermission && it.uri == tree
    }

    private fun requireGrant(tree: Uri) {
        if (!hasGrant(tree)) throw SecurityException("Read grant unavailable")
    }

    private fun normalize(raw: String): String {
        val parts = raw.split('/')
        require(parts.none { it == "." || it == ".." || it.contains('\\') || it.contains('\u0000') })
        return parts.filter { it.isNotEmpty() }.joinToString("/")
    }

    private val projection = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
        Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED)

    private fun entries(uri: Uri): List<Entry> {
        val result = ArrayList<Entry>()
        val cursor = resolver.query(uri, projection, null, null, null)
            ?: throw FileNotFoundException()
        cursor.use { c ->
            while (c.moveToNext()) {
                val name = c.getString(1) ?: continue
                if (name.isEmpty() || name == "." || name == ".." ||
                    name.contains('/') || name.contains('\\')) continue
                result.add(Entry(c.getString(0), name,
                    c.getString(2) == Document.MIME_TYPE_DIR,
                    if (c.isNull(3)) null else c.getLong(3),
                    if (c.isNull(4)) null else c.getLong(4)))
            }
        }
        return result
    }

    private fun children(s: Session, parentId: String, path: String): List<Entry> {
        val uri = DocumentsContract.buildChildDocumentsUriUsingTree(s.tree, parentId)
        val result = entries(uri)
        result.forEach { item ->
            s.remember(if (path.isEmpty()) item.name else "$path/${item.name}", item)
        }
        return result
    }

    private fun resolve(s: Session, path: String): Entry? {
        if (path.isEmpty()) return Entry(s.rootId, "", true, null, null)
        s.paths[path]?.let { return it }
        val parent = path.substringBeforeLast('/', "")
        val folder = resolve(s, parent) ?: return null
        if (!folder.directory) return null
        return children(s, folder.id, parent).firstOrNull { it.name == path.substringAfterLast('/') }
    }

    private fun document(s: Session, entry: Entry) =
        DocumentsContract.buildDocumentUriUsingTree(s.tree, entry.id)

    @Synchronized
    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            check(!closed)
            if (call.method == "openRoot") {
                val tree = Uri.parse(call.argument<String>("tree") ?: throw IllegalArgumentException())
                require(tree.scheme == "content" && DocumentsContract.isTreeUri(tree))
                requireGrant(tree)
                val id = nextId++
                sessions[id] = Session(tree, DocumentsContract.getTreeDocumentId(tree))
                result.success(id)
                return
            }
            val id = call.argument<Number>("session")?.toLong() ?: throw IllegalArgumentException()
            if (call.method == "closeRoot") {
                sessions.remove(id)?.close()
                result.success(null)
                return
            }
            val s = sessions[id] ?: throw IllegalStateException()
            if (call.method == "closeFile") {
                s.handles.remove(call.argument<Number>("handle")?.toLong())?.close()
                result.success(null)
                return
            }
            requireGrant(s.tree)
            when (call.method) {
                "list" -> {
                    val path = normalize(call.argument<String>("path") ?: "")
                    val parent = resolve(s, path) ?: throw FileNotFoundException()
                    require(parent.directory)
                    result.success(children(s, parent.id, path).map(Entry::row))
                }
                "stat" -> {
                    val path = normalize(call.argument<String>("path") ?: "")
                    val entry = resolve(s, path)
                    result.success(if (entry == null) null else entries(document(s, entry)).firstOrNull()?.row())
                }
                "openFile" -> {
                    val path = normalize(call.argument<String>("path") ?: "")
                    val entry = resolve(s, path) ?: throw FileNotFoundException()
                    require(!entry.directory)
                    val fd = resolver.openFileDescriptor(document(s, entry), "r") ?: throw FileNotFoundException()
                    val size = fd.statSize.takeIf { it >= 0 } ?: entry.size
                    if (size == null || size < 0) {
                        fd.close()
                        throw FileNotFoundException()
                    }
                    val handle = nextId++
                    s.handles[handle] = fd
                    result.success(mapOf("handle" to handle, "size" to size))
                }
                "readFile" -> {
                    val fd = s.handles[call.argument<Number>("handle")?.toLong()]
                        ?: throw IllegalStateException()
                    val offset = call.argument<Number>("offset")?.toLong() ?: throw IllegalArgumentException()
                    val count = call.argument<Number>("count")?.toInt() ?: throw IllegalArgumentException()
                    require(offset >= 0 && count in 1..(512 * 1024))
                    val bytes = ByteArray(count)
                    val n = Os.pread(fd.fileDescriptor, bytes, 0, count, offset)
                    result.success(if (n == count) bytes else bytes.copyOf(n.coerceAtLeast(0)))
                }
                else -> result.notImplemented()
            }
        } catch (_: SecurityException) {
            result.error("permission", "Read grant unavailable", null)
        } catch (_: FileNotFoundException) {
            result.error("path", "Document unavailable", null)
        } catch (_: Exception) {
            result.error("io", "Document access failed", null)
        }
    }

    @Synchronized
    override fun close() {
        if (closed) return
        closed = true
        channel.setMethodCallHandler(null)
        sessions.values.forEach(Session::close)
        sessions.clear()
    }
}
