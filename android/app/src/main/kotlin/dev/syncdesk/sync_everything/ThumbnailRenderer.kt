package dev.syncdesk.sync_everything

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt

internal class ThumbnailRenderer {
    // Keep native codecs off both the platform thread and the transfer queue.
    private fun queue(capacity: Int) = ThreadPoolExecutor(
        1, 1, 30, TimeUnit.SECONDS, ArrayBlockingQueue(capacity)
    ).apply { allowCoreThreadTimeOut(true) }

    private val thumbnails = queue(24)
    // A full file listing should not delay or reject opening an individual photo.
    private val previews = queue(2)

    fun close() {
        thumbnails.shutdownNow()
        previews.shutdownNow()
    }

    fun request(size: Int, source: () -> File, metadata: Boolean, complete: (Any?) -> Unit) =
        submit(thumbnails, complete) {
            var durationMs = 0L
            val image = render(source(), size.coerceIn(1, 512)) { durationMs = it }
            if (metadata) mapOf("data" to image, "durationMs" to durationMs) else image
        }

    fun preview(cache: File, path: String, side: Int, complete: (ByteArray?) -> Unit) =
        submit(previews, complete) { PhotoDecoder.preview(cache, path, side) }

    private fun <T> submit(worker: ThreadPoolExecutor, complete: (T?) -> Unit, decode: () -> T?) {
        try {
            worker.execute {
                val data = try {
                    decode()
                } catch (_: Exception) {
                    // Files can disappear, change or require a password during decoding.
                    null
                } catch (_: OutOfMemoryError) {
                    null
                }
                if (!worker.isShutdown) complete(data)
            }
        } catch (_: RejectedExecutionException) {
            complete(null)
        }
    }

    private fun render(file: File, side: Int, duration: (Long) -> Unit): String? {
        val length = file.length()
        if (length <= 0) return null
        var bitmap = when (file.extension.lowercase()) {
            "mp4", "m4v", "webm", "mov", "mkv", "avi", "mpeg", "mpg", "3gp", "3gpp",
            "3g2", "ts", "m2ts", "wmv", "flv", "ogv" -> video(file, side, duration)
            "pdf" -> if (length <= 512L * 1024 * 1024) pdf(file, side) else null
            else -> PhotoDecoder.thumbnail(file, side)
        } ?: return null
        try {
            bitmap = scale(bitmap, side)
            val format = if (bitmap.hasAlpha()) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
            val bytes = ByteArrayOutputStream()
            if (!bitmap.compress(format, 84, bytes)) return null
            // The entire base64 reply must fit in 512 KiB, including padding.
            val limit = 384 * 1024
            if (bytes.size() > limit) {
                bytes.reset()
                bitmap = scale(bitmap, 256)
                if (!bitmap.compress(format, 80, bytes) || bytes.size() > limit) return null
            }
            return Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP)
        } finally {
            bitmap.recycle()
        }
    }

    private fun dimensions(width: Int, height: Int, side: Int): Pair<Int, Int> {
        require(width > 0 && height > 0)
        val ratio = side.toDouble() / maxOf(width, height)
        return maxOf(1, (width * ratio).roundToInt()) to maxOf(1, (height * ratio).roundToInt())
    }

    private fun scale(source: Bitmap, side: Int): Bitmap {
        if (maxOf(source.width, source.height) <= side) return source
        val (width, height) = dimensions(source.width, source.height, side)
        return Bitmap.createScaledBitmap(source, width, height, true).also {
            if (it !== source) source.recycle()
        }
    }

    private fun video(file: File, side: Int, duration: (Long) -> Unit): Bitmap? {
        val reader = MediaMetadataRetriever()
        try {
            FileInputStream(file).use { reader.setDataSource(it.fd) }
            val durationMs = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull() ?: 0L
            duration(durationMs)
            val timeUs = durationMs.coerceIn(0, 20_000) * 100
            val option = MediaMetadataRetriever.OPTION_CLOSEST_SYNC
            if (Build.VERSION.SDK_INT >= 27) {
                return reader.getScaledFrameAtTime(timeUs, option, side, side)
            }
            // Android 7/8.0 can only extract the entire frame.
            val width = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                ?.toIntOrNull() ?: return null
            val height = reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                ?.toIntOrNull() ?: return null
            if (width <= 0 || height <= 0 || width.toLong() * height > 4_194_304) return null
            return reader.getFrameAtTime(timeUs, option)
        } finally {
            reader.release()
        }
    }

    private fun pdf(file: File, side: Int): Bitmap? {
        ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY).use { descriptor ->
            PdfRenderer(descriptor).use { document ->
                if (document.pageCount < 1) return null
                document.openPage(0).use { page ->
                    val (width, height) = dimensions(page.width, page.height, side)
                    val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    bitmap.setHasAlpha(false)
                    return bitmap
                }
            }
        }
    }
}
