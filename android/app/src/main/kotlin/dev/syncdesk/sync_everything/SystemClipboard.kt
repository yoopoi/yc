package dev.syncdesk.sync_everything

import android.content.ClipData
import android.content.ClipboardManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.PersistableBundle
import android.util.Base64
import androidx.lifecycle.Lifecycle
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

/** One clipboard snapshot per explicit request. No listener or clipboard history. */
internal class SystemClipboard(
    private val activity: MainActivity,
    private val shared: SharedFiles
) {
    private companion object {
        const val TEXT_LIMIT = 512 * 1024
        const val FILE_LIMIT = 12 * 1024 * 1024
        const val MAX_FILES = 16
        const val FILE_MARK = "dev.syncdesk.clipboard.files"
        const val FOCUS = "请解锁手机并让 硬传 保持在前台。"
        const val EMPTY = "系统剪贴板为空。"
        const val SIZE = "剪贴板文件或图片超过 12 MiB，请使用发送文件。"
        const val COUNT = "剪贴板最多支持 16 个文件，请使用发送文件。"
        const val FORMAT = "剪贴板内容不受支持，请复制文字、图片或文件。"
        const val PICTURE = "剪贴板图片损坏或尺寸过大，请使用发送文件。"
        val IMAGE_TYPES = setOf("image/png", "image/jpeg", "image/bmp", "image/heic", "image/heif", "image/webp")
    }

    private class Problem(val reason: String) : Exception()

    private val manager get() = activity.getSystemService(ClipboardManager::class.java)
    private val resolver get() = activity.contentResolver
    private val worker = Executors.newSingleThreadExecutor()
    private var busy = false
    private fun focused() = !activity.isFinishing && !activity.isDestroyed &&
        activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && activity.hasWindowFocus()

    fun close() = worker.shutdown()

    fun handle(call: MethodCall, reply: Result) {
        fun fail(message: String) = reply.error("clipboard", message, null)
        if (!focused()) return fail(FOCUS)
        if (busy) return fail("剪贴板正在使用中，请稍后重试。")
        val source = if (call.method == "clipboardRead") {
            try {
                manager.primaryClip ?: return fail(EMPTY)
            } catch (_: Exception) {
                return fail("系统未允许读取剪贴板，请重新复制后重试。")
            }
        } else null
        busy = true
        worker.execute {
            var folder: File? = null
            var incoming: ClipData? = null
            var outgoing: Map<String, Any>? = null
            val error = try {
                if (source != null) {
                    outgoing = read(source)
                } else {
                    incoming = write(call) { shared.exportFolder().also { folder = it } }
                }
                null
            } catch (e: Problem) {
                e.reason
            } catch (_: OutOfMemoryError) {
                "内存不足，请改用发送文件。"
            } catch (_: Exception) {
                if (source != null) "无法读取剪贴板文件，请检查文件权限后重新复制。"
                else "无法写入系统剪贴板，请检查文件和存储空间。"
            }
            activity.runOnUiThread {
                busy = false
                val failure = when {
                    error != null -> error
                    !focused() -> FOCUS
                    incoming == null -> null
                    else -> try {
                        manager.setPrimaryClip(incoming)
                        null
                    } catch (_: Exception) {
                        "系统拒绝写入剪贴板，内容可能过大。"
                    }
                }
                if (failure != null) {
                    folder?.let { dir ->
                        dir.listFiles()?.forEach { it.delete() }
                        dir.delete()
                    }
                    fail(failure)
                } else reply.success(outgoing)
            }
        }
    }

    private fun text(value: String): String {
        if (value.isEmpty()) throw Problem(EMPTY)
        if (value.length > TEXT_LIMIT || value.toByteArray().size > TEXT_LIMIT) {
            throw Problem("剪贴板文字超过 512 KiB，请使用文件传输。")
        }
        return value
    }

    private fun read(clip: ClipData): Map<String, Any> {
        if (clip.itemCount == 0) throw Problem(EMPTY)
        if (clip.itemCount > MAX_FILES) throw Problem(COUNT)
        val items = List(clip.itemCount) { clip.getItemAt(it) }
        if (items.all { it.text != null && it.uri?.scheme != "content" }) {
            // Avoid coerceToText(), which may open arbitrary content URIs or serialize intents.
            return mapOf("kind" to "text", "text" to text(items.joinToString("\n") { it.text }))
        }
        var remaining = FILE_LIMIT
        val files = items.map { item ->
            val uri = item.uri ?: throw Problem(FORMAT)
            val name = shared.grantedName(uri)
            val mime = resolver.getType(uri) ?: IMAGE_TYPES.firstOrNull(clip.description::hasMimeType)
            val bytes = resolver.openInputStream(uri)?.use { stream ->
                BoundedBytes(remaining).apply { stream.copyTo(this, 64 * 1024) }.toByteArray()
            } ?: throw Problem(FORMAT)
            remaining -= bytes.size
            if (items.size == 1 && clip.description.extras?.getBoolean(FILE_MARK) != true &&
                mime in IMAGE_TYPES) {
                return mapOf("kind" to "image", "data" to encode(png(bytes, incoming = false)))
            }
            mapOf("name" to name, "data" to encode(bytes))
        }
        return mapOf("kind" to "files", "files" to files)
    }

    private fun write(call: MethodCall, makeFolder: () -> File): ClipData {
        val image = when (call.argument<String>("kind")) {
            "text" -> return ClipData.newPlainText("硬传", text(call.argument<String>("text").orEmpty()))
            "image" -> true
            "files" -> false
            else -> throw Problem(FORMAT)
        }
        val files = if (image) listOf(mapOf("name" to "剪贴板图片.png", "data" to call.argument<String>("data")))
            else call.argument<List<Map<String, String?>>>("files") ?: throw Problem(FORMAT)
        if (files.isEmpty()) throw Problem(EMPTY)
        if (files.size > MAX_FILES) throw Problem(COUNT)
        val folder = makeFolder()
        var remaining = FILE_LIMIT
        val uris = files.map { item ->
            val name = item["name"]?.takeIf { shared.validImportName(it, 255) }
                ?: throw Problem("剪贴板文件名无效或过长。")
            val data = item["data"] ?: throw Problem(FORMAT)
            if (data.length > (remaining + 2) / 3 * 4) throw Problem(SIZE)
            val bytes = Base64.decode(data, Base64.NO_WRAP)
            remaining -= bytes.size
            if (remaining < 0) throw Problem(SIZE)
            if (image) png(bytes, incoming = true)
            val file = File(folder, name)
            if (file.parentFile != folder || !file.createNewFile()) throw Problem("剪贴板文件名重复或无效。")
            file.writeBytes(bytes)
            shared.exportUri(file)
        }
        val types = uris.map { resolver.getType(it) ?: "application/octet-stream" }.distinct()
        return ClipData("硬传", types.toTypedArray(), ClipData.Item(uris.first())).apply {
            for (uri in uris.drop(1)) addItem(ClipData.Item(uri))
            if (!image) description.extras = PersistableBundle().apply { putBoolean(FILE_MARK, true) }
        }
    }

    private fun encode(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)

    private fun png(bytes: ByteArray, incoming: Boolean): ByteArray {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth !in 1..8192 || bounds.outHeight !in 1..8192 ||
            bounds.outWidth * bounds.outHeight > 16_777_216) throw Problem(PICTURE)
        if (bounds.outMimeType == "image/png") {
            // A PNG header alone is not a usable image. Validate the raster
            // before replacing a working clipboard without allocating it at full size.
            val sample = BitmapFactory.Options().apply { inSampleSize = 8 }
            val preview = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, sample) ?: throw Problem(PICTURE)
            preview.recycle()
            return bytes
        }
        if (incoming) throw Problem(PICTURE)
        val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: throw Problem(PICTURE)
        return try {
            val output = BoundedBytes(FILE_LIMIT)
            if (!bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)) throw Problem(SIZE)
            output.toByteArray()
        } finally {
            bitmap.recycle()
        }
    }

    private class BoundedBytes(private val limit: Int) : ByteArrayOutputStream() {
        override fun write(value: Int) {
            if (size() == limit) throw Problem(SIZE)
            super.write(value)
        }

        override fun write(bytes: ByteArray, offset: Int, length: Int) {
            if (length > limit - size()) throw Problem(SIZE)
            super.write(bytes, offset, length)
        }
    }
}
