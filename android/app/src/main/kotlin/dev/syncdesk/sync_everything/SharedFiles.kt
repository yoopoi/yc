package dev.syncdesk.sync_everything

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Process
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID

class ExportProvider : FileProvider()

internal class SharedFiles(private val context: Context) {
    private val resolver get() = context.contentResolver
    private val authority get() = "${context.packageName}.exports"
    private val choices = context.getSharedPreferences("folders", Context.MODE_PRIVATE)

    val home: File by lazy {
        File(context.getExternalFilesDir(null) ?: context.filesDir, "SyncDesk").canonicalFile
    }

    val defaultChatRoot: File by lazy { File(context.filesDir.canonicalFile, "Chats") }
    @Volatile private var activeChatRoot: File? = null
    val chatRoot: File get() = activeChatRoot ?: defaultChatRoot

    // This client needs a native path for Dart random-access IO. Never treat a
    // content URI's path as a filesystem path or guess paths of cloud documents.
    @Suppress("DEPRECATION")
    fun localFolder(uri: Uri): File {
        require(uri.scheme == "content" && uri.authority == "com.android.externalstorage.documents")
        val parts = DocumentsContract.getTreeDocumentId(uri).split(':', limit = 2)
        require(parts.size == 2)
        val base = when {
            parts[0].equals("primary", ignoreCase = true) -> Environment.getExternalStorageDirectory()
            Build.VERSION.SDK_INT >= 30 -> context.getSystemService(StorageManager::class.java)
                .storageVolumes.firstOrNull { it.uuid?.equals(parts[0], true) == true }?.directory
            else -> null
        } ?: throw IllegalArgumentException("Unsupported volume")
        val names = parts[1].split('/')
        require(names.none { it.isBlank() || it == "." || it == ".." || '\\' in it || '\u0000' in it })
        require(!names.first().equals("Android", ignoreCase = true))
        return File(base.canonicalFile, parts[1])
    }

    private fun requireWritable(folder: File) {
        require(folder.isAbsolute && folder == folder.canonicalFile &&
            folder.isDirectory && folder.canRead() && folder.canWrite())
    }

    fun select(folder: File): String {
        requireWritable(folder)
        check(choices.edit().putString("selected", folder.path).commit())
        return folder.path
    }

    // Picking storage must not grant a new shared folder. A document provider
    // may grant URI access without allowing Dart to write the native path.
    fun contentFolder(folder: File): String {
        requireWritable(folder)
        val probe = File.createTempFile(".syncdesk-check-", ".tmp", folder)
        check(probe.delete())
        return folder.path
    }

    fun setContentRoot(path: String): Nothing? {
        val folder = File(path)
        require(folder.path == path && folder.name == "Chats")
        requireWritable(folder)
        activeChatRoot = folder
        return null
    }

    fun checked(path: String): File {
        val file = File(path)
        require(file.isAbsolute && file.canonicalFile == file)
        val selected = choices.getString("selected", null)
        require(listOfNotNull(home.path, selected).any { path == it || path.startsWith("$it/") })
        return file
    }

    // Only the per-request staging folder may accept picker/clipboard writes.
    // The database and its sidecars must never be exported to another app.
    private fun transferPath(path: String, importing: Boolean, chatOnly: Boolean = false): File {
        val root = chatRoot
        if (!path.startsWith(root.path + "/")) {
            require(!chatOnly)
            return checked(path)
        }
        val files = File(root, "Files")
        val file = File(path)
        require(file.isAbsolute && file.canonicalPath == path && path.startsWith(files.path + "/"))
        if (importing) {
            require(file.parentFile == File(files, "Import") && file.name.matches(Regex("[a-fA-F0-9]{64}")))
        }
        return file
    }

    // Screenshots must never be captured into the folder shared with peers.
    fun captureFolder(path: String): File {
        return transferPath(path, importing = true, chatOnly = true).also { require(it.isDirectory) }
    }

    private val forbidden = Regex("""[<>:"/\\|?*\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]""")
    private val reserved = Regex("""^(con|prn|aux|nul|com\d|lpt\d)(\.|$)""", RegexOption.IGNORE_CASE)

    fun validImportName(name: String, maxBytes: Int = 225): Boolean =
        name.isNotBlank() && name.toByteArray().size <= maxBytes &&
        !name.endsWith('.') && !name.endsWith(' ') &&
        !name.startsWith(".syncdesk-", ignoreCase = true) &&
        !reserved.containsMatchIn(name) && !forbidden.containsMatchIn(name)

    fun grantedName(uri: Uri, mimeHint: String? = null): String {
        require(uri.scheme == "content")
        require(uri.authority == authority || context.checkUriPermission(
            uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION
        ) == PackageManager.PERMISSION_GRANTED)
        val requested = runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        }.getOrNull()
        val valid = requested?.takeIf { validImportName(it) }
        if (valid != null && valid.lastIndexOf('.') > 0) return valid
        val mime = runCatching { resolver.getType(uri) }.getOrNull() ?: mimeHint
        val ext = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
        // Some camera/gallery providers offer a bare name with only a MIME type.
        if (valid != null) {
            if (ext != null && (mime?.startsWith("image/") == true || mime?.startsWith("video/") == true)) {
                val withExtension = "$valid.$ext"
                if (validImportName(withExtension)) return withExtension
            }
            return valid
        }
        return "导入-${UUID.randomUUID()}.${ext ?: "bin"}"
    }

    fun ingest(path: String, uris: List<Uri>, mimeHint: String? = null): Int {
        val dir = transferPath(path, importing = true)
        require(dir.isDirectory)
        var count = 0
        for (uri in uris.distinct()) {
            try {
                val name = grantedName(uri, mimeHint)
                val dot = name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
                resolver.openInputStream(uri)?.use { input ->
                    for (index in 0..9999) {
                        val next = if (index == 0) name
                            else "${name.take(dot)} ($index)${name.drop(dot)}"
                        val target = File(dir, next)
                        require(target.parentFile == dir && target.canonicalFile == target)
                        val fd = try {
                            Os.open(target.path, OsConstants.O_CREAT or OsConstants.O_EXCL or
                                OsConstants.O_NOFOLLOW or OsConstants.O_WRONLY, 0x180)
                        } catch (error: ErrnoException) {
                            if (error.errno == OsConstants.EEXIST) continue
                            throw error
                        }
                        try {
                            FileOutputStream(fd).use { input.copyTo(it, 128 * 1024) }
                            count++
                        } catch (error: Exception) {
                            target.delete()
                            throw error
                        } finally {
                            if (fd.valid()) Os.close(fd)
                        }
                        break
                    }
                }
            } catch (_: Exception) {
                // One expired grant must not prevent importing the other items.
            }
        }
        if (count == 0 && uris.isNotEmpty()) throw IOException("No readable files")
        return count
    }

    fun readable(path: String): File = transferPath(path, importing = false).also {
        require(it.isFile && it.canRead())
    }

    fun pdfSource(path: String): File {
        val file = File(path)
        require(file.isAbsolute && file.canonicalPath == path)
        // Flutter uses codeCacheDir for Directory.systemTemp, falling back to cacheDir.
        // These private staging files must never be eligible for copy/export.
        val staged = listOfNotNull(context.codeCacheDir, context.cacheDir).any {
            path.startsWith(File(it.canonicalFile, "SyncDeskPdf").path + "/")
        }
        if (!staged) return readable(path)
        require(file.extension.equals("pdf", true) && file.isFile && file.canRead())
        return file
    }

    fun cadSource(path: String, session: String): File {
        val file = File(path)
        require(file.isAbsolute && file.canonicalPath == path)
        require(file.extension.lowercase() in setOf("dwg", "dxf"))
        // The only additional files a renderer may read are private staging
        // copies bound to the exact session. Never include this in export().
        val staged = listOfNotNull(context.codeCacheDir, context.cacheDir).any {
            file.parentFile == File(it.canonicalFile, "SyncDeskCad")
        }
        if (!staged) return readable(path)
        require(file.nameWithoutExtension == "syncdesk-$session" && file.isFile && file.canRead())
        return file
    }

    fun cleanExports(all: Boolean = false): Boolean {
        val cache = File(context.cacheDir, "exports")
        if (!cache.exists()) return true
        if (cache.canonicalFile != cache) return false
        val expiry = System.currentTimeMillis() - 24L * 60 * 60 * 1000
        var complete = true
        val entries = cache.listFiles() ?: return false
        for (old in entries) {
            if (!all && old.lastModified() >= expiry) continue
            if (!old.isDirectory || old.canonicalFile != old ||
                runCatching { UUID.fromString(old.name).toString() }.getOrNull() != old.name) continue
            old.listFiles()?.filter { it.isFile && it.canonicalFile == it }?.forEach { it.delete() }
            if (!old.delete() && old.exists()) complete = false
        }
        return complete
    }

    /** Only immutable copies in a narrow private cache are exposed to other apps. */
    fun exportFolder(): File {
        cleanExports()
        val parent = File(File(context.cacheDir, "exports"), UUID.randomUUID().toString())
        check(parent.mkdirs())
        return parent
    }

    fun exportUri(file: File): Uri = FileProvider.getUriForFile(context, authority, file)

    fun export(path: String): Uri {
        val source = readable(path)
        val parent = exportFolder()
        val snapshot = File(parent, source.name)
        try {
            source.copyTo(snapshot, bufferSize = 128 * 1024)
            return exportUri(snapshot)
        } catch (error: Exception) {
            snapshot.delete()
            parent.delete()
            throw error
        }
    }
}

