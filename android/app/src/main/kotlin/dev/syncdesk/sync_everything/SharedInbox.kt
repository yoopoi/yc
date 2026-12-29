package dev.syncdesk.sync_everything

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Durable, app-private copies of files selected in another app's share sheet. */
internal class SharedInbox(private val context: Context, private val shared: SharedFiles) {
    private companion object {
        // Activity recreation must not interrupt an import or launch a second writer.
        val worker = Executors.newSingleThreadExecutor()
        val pending = AtomicInteger()
        val failures = AtomicInteger()
        val itemId = Regex("[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")
        const val PARTIAL = ".pending-"
        var initialized = false
        var lastTime = 0L
    }

    val root by lazy { File(context.noBackupFilesDir.canonicalFile, "SharedInbox") }

    private fun prepare() = synchronized(worker) {
        if (initialized) return@synchronized
        check((root.isDirectory || root.mkdirs()) && root.canonicalFile == root)
        // Only abandoned, unpublished imports can exist before the first writer.
        root.listFiles()?.forEach { dir ->
            if (dir.name.startsWith(PARTIAL) && itemId.matches(dir.name.removePrefix(PARTIAL)) &&
                dir.isDirectory && dir.canonicalFile == dir) {
                dir.listFiles()?.forEach { it.delete() }
                dir.delete()
            }
        }
        initialized = true
    }

    fun receive(intent: Intent) {
        pending.incrementAndGet()
        worker.execute {
            try {
                val sources = sources(intent)
                require(sources.isNotEmpty())
                prepare()
                for (uri in sources) {
                    try {
                        importFile(uri)
                    } catch (_: Exception) {
                        // A single expired grant must not discard the other selections.
                        failures.incrementAndGet()
                    }
                }
            } catch (_: Exception) {
                failures.incrementAndGet()
            } finally {
                pending.decrementAndGet()
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun sources(intent: Intent): Set<Uri> {
        val result = linkedSetOf<Uri>()
        fun add(value: Any?) {
            if (value is Uri) result.add(Uri.parse(value.toString()))
        }
        // Providers may populate either field, or mirror both in the same intent.
        intent.clipData?.let { clip ->
            for (index in 0 until clip.itemCount) add(clip.getItemAt(index).uri)
        }
        when (val value = intent.extras?.get(Intent.EXTRA_STREAM)) {
            is List<*> -> value.forEach(::add)
            is Array<*> -> value.forEach(::add)
            else -> add(value)
        }
        return result
    }

    private fun importFile(uri: Uri) {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT)
        val authority = requireNotNull(uri.authority).substringAfterLast('@')
        require(authority.isNotBlank() && !authority.startsWith(context.packageName + ".", true))
        // grantedName requires an actual read grant before querying the provider.
        val name = shared.grantedName(uri)
        require(shared.validImportName(name))
        val id = UUID.randomUUID().toString()
        val temp = File(root, PARTIAL + id)
        val item = File(root, id)
        check(temp.mkdir())
        val file = File(temp, name)
        try {
            require(file.parentFile == temp && file.canonicalFile == file)
            val descriptor = context.contentResolver.openAssetFileDescriptor(uri, "r")
            requireNotNull(descriptor).use { source ->
                val length = source.declaredLength
                source.createInputStream().use { input ->
                    FileOutputStream(file).use { output ->
                        val copied = input.copyTo(output, 128 * 1024)
                        check(length < 0 || copied == length)
                        output.fd.sync()
                    }
                }
            }
            // Give same-millisecond files a stable ordering, even after a restart.
            lastTime = maxOf(System.currentTimeMillis(), lastTime + 1)
            file.setLastModified(lastTime)
            check(!item.exists() && temp.renameTo(item))
        } finally {
            file.delete()
            temp.delete()
        }
    }

    fun snapshot(): Map<String, Any> {
        prepare()
        val importing = pending.get() > 0
        val files = root.listFiles().orEmpty().mapNotNull { dir ->
            if (!itemId.matches(dir.name) || !dir.isDirectory || dir.canonicalFile != dir) {
                return@mapNotNull null
            }
            val contents = dir.listFiles() ?: return@mapNotNull null
            if (contents.isEmpty()) dir.delete() // Dart has consumed the copy.
            contents.singleOrNull()?.takeIf { file ->
                file.isFile && file.canRead() && file.canonicalFile == file &&
                    shared.validImportName(file.name)
            }
        }.sortedBy { it.lastModified() }.map { file ->
            mapOf("path" to file.path, "name" to file.name, "size" to file.length(), "dir" to false)
        }
        val result = mutableMapOf<String, Any>("files" to files, "importing" to importing)
        if (!importing && failures.getAndSet(0) > 0) {
            result["error"] = "部分分享文件无法读取，请检查来源应用的文件授权和剩余存储空间后重新分享。"
        }
        return result
    }
}
