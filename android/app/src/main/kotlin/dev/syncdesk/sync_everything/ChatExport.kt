package dev.syncdesk.sync_everything

import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File

/** Publishes complete copies only. The private chat tree is never a provider root. */
internal class ChatExport(context: Context, private val shared: SharedFiles) {
    private val resolver = context.contentResolver
    private val id = Regex("[a-f0-9]{64}")

    fun attachment(path: String): File {
        val file = shared.readable(path)
        val token = requireNotNull(file.parentFile)
        val owner = requireNotNull(token.parentFile)
        require(owner.parentFile == File(shared.chatRoot, "Files") &&
                id.matches(token.name) && id.matches(owner.name))
        return file
    }

    fun mime(file: File, kind: String?): String {
        val extension = file.extension.lowercase()
        val system = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
        return when (kind) {
            "image" -> system?.takeIf { it.startsWith("image/") } ?: when (extension) {
                "heic", "hif" -> "image/heic"
                "heif" -> "image/heif"
                "avif" -> "image/avif"
                "dng" -> "image/x-adobe-dng"
                else -> "image/x-raw"
            }
            "video" -> system?.takeIf { it.startsWith("video/") } ?: "video/x-msvideo"
            else -> system ?: "application/octet-stream"
        }
    }

    // On Android 7–9 the caller provides a URI from ACTION_CREATE_DOCUMENT.
    // On newer releases IS_PENDING keeps incomplete downloads out of the gallery.
    fun save(path: String, album: Boolean, kind: String?, document: Uri? = null): String {
        val file = attachment(path)
        require(!album || kind == "image" || kind == "video")
        val size = file.length()
        val time = file.lastModified()
        val scoped = Build.VERSION.SDK_INT >= 29
        val uri = if (Build.VERSION.SDK_INT >= 29) {
            val volume = MediaStore.VOLUME_EXTERNAL_PRIMARY
            val (collection, folder) = when {
                !album -> MediaStore.Downloads.getContentUri(volume) to Environment.DIRECTORY_DOWNLOADS
                kind == "image" -> MediaStore.Images.Media.getContentUri(volume) to Environment.DIRECTORY_PICTURES
                else -> MediaStore.Video.Media.getContentUri(volume) to Environment.DIRECTORY_MOVIES
            }
            // A fresh insert assigns a unique name when a previous export exists.
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime(file, kind))
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$folder/硬传")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            checkNotNull(resolver.insert(collection, values))
        } else {
            requireNotNull(document).also { require(it.scheme == ContentResolver.SCHEME_CONTENT) }
        }
        try {
            checkNotNull(resolver.openOutputStream(uri, "w")).use { output ->
                val written = file.inputStream().use { it.copyTo(output, 128 * 1024) }
                check(written == size && file.length() == size && file.lastModified() == time)
            }
            if (Build.VERSION.SDK_INT >= 29) {
                val visible = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                check(resolver.update(uri, visible, null, null) == 1)
            }
        } catch (error: Exception) {
            // Only the MediaStore row we inserted belongs to us. A document
            // selected by the user must never be deleted on a provider error.
            if (scoped) runCatching { resolver.delete(uri, null, null) }
            throw error
        }
        return runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        }.getOrNull() ?: file.name
    }
}
