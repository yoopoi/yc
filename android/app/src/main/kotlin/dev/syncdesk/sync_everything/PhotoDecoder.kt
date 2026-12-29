package dev.syncdesk.sync_everything

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.media.ExifInterface
import android.os.Build
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.math.roundToInt
import kotlin.math.sqrt

/** All file I/O and codec work runs on ThumbnailRenderer's bounded workers. */
internal object PhotoDecoder {
    private const val MAX_FILE = 256L * 1024 * 1024
    private const val MAX_JPEG = 8 * 1024 * 1024
    private val raw = setOf(
        "dng", "raw", "nef", "nrw", "cr2", "cr3", "crw", "arw", "srf", "sr2", "raf",
        "rw2", "rwl", "orf", "pef", "srw", "3fr", "fff", "dcr", "kdc", "erf", "mrw", "iiq", "x3f"
    )
    private val formats = raw + setOf("heic", "heif", "hif")

    fun preview(cache: File, path: String, side: Int): ByteArray? {
        // Dart creates a per-request subdirectory. Do not resolve a link out of
        // this private tree, including a link replacing the staging root itself.
        val root = File(cache.canonicalFile, "hardphoto")
        val file = File(path)
        if (side <= 0 || !file.isAbsolute || !path.startsWith(root.path + File.separator) ||
            file.extension.lowercase() !in formats || file.canonicalPath != path ||
            !file.isFile || file.length() !in 1..MAX_FILE) return null

        // Reserve room for a sampled image, rotation, native codec buffers
        // and the channel's copies of the JPEG on low-memory devices.
        val vm = Runtime.getRuntime()
        val available = vm.maxMemory() - vm.totalMemory() + vm.freeMemory()
        val limit = minOf(side, 3200, sqrt(available / 20.0).toInt())
        if (limit <= 0 || available < 8L * 1024 * 1024) return null
        val bitmap = decode(file, limit) ?: return null
        try {
            val bytes = ByteArrayOutputStream()
            for (quality in intArrayOf(91, 78)) {
                bytes.reset()
                if (!bitmap.compress(Bitmap.CompressFormat.JPEG, quality, bytes)) return null
                if (bytes.size() <= MAX_JPEG) return bytes.toByteArray()
            }
            return null
        } finally {
            bitmap.recycle()
        }
    }

    /** The caller has already verified that this file is in a shared folder. */
    fun thumbnail(file: File, side: Int): Bitmap? {
        val extension = file.extension.lowercase()
        val maxBytes = if (extension in formats) MAX_FILE else 128L * 1024 * 1024
        if (file.length() !in 1..maxBytes) return null
        if (extension in raw) {
            // Prefer the camera's small JPEG only in a folder listing. Full
            // previews leave the larger embedded JPEG fallback to Dart.
            try {
                val exif = ExifInterface(file.path)
                val range = exif.thumbnailRange
                if (range != null && range[1] in 1L..2L * 1024 * 1024 &&
                    range[0] in 0L..file.length() - range[1]) {
                    exif.thumbnail?.let { bytes ->
                        sampled(file, side, bytes, exif)?.let { return it }
                    }
                }
            } catch (_: Exception) {
                // Unsupported maker notes do not rule out a usable system decoder.
            }
        }
        return decode(file, side)
    }

    private fun valid(width: Int, height: Int) = width in 1..65535 && height in 1..65535 &&
        width.toLong() * height <= 120_000_000L

    private fun decode(file: File, side: Int): Bitmap? {
        if (Build.VERSION.SDK_INT >= 28) {
            try {
                // ImageDecoder applies EXIF/HEIF transforms itself. Never rotate twice.
                return ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
                    val w = info.size.width
                    val h = info.size.height
                    require(valid(w, h))
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    decoder.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
                    if (maxOf(w, h) > side) {
                        val ratio = side.toDouble() / maxOf(w, h)
                        decoder.setTargetSize(
                            (w * ratio).roundToInt().coerceAtLeast(1),
                            (h * ratio).roundToInt().coerceAtLeast(1)
                        )
                    }
                }
            } catch (_: Exception) {
                // Some system codecs are exposed only through BitmapFactory.
            }
        }
        return sampled(file, side)
    }

    private fun sampled(
        file: File, side: Int, bytes: ByteArray? = null, metadata: ExifInterface? = null
    ): Bitmap? {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        fun read() = if (bytes == null) BitmapFactory.decodeFile(file.path, options)
            else BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
        read()
        val w = options.outWidth
        val h = options.outHeight
        if (!valid(w, h)) return null
        options.inJustDecodeBounds = false
        options.inSampleSize = 1
        // Limit the intermediate allocation even when the next power-of-two
        // downsample is just smaller than the requested image.
        val budget = minOf(12_000_000L, side.toLong() * side * 2)
        while (true) {
            val n = options.inSampleSize
            val pixels = ((w + n - 1) / n).toLong() * ((h + n - 1) / n)
            if (maxOf(w, h) / (n * 2) < side && pixels <= budget) break
            options.inSampleSize *= 2
        }
        val orientation = try {
            (metadata ?: ExifInterface(file.path)).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1)
        } catch (_: Exception) {
            ExifInterface.ORIENTATION_NORMAL
        }
        val bitmap = read() ?: return null
        val transform = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> transform.setScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> transform.setRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> transform.setScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                transform.setRotate(90f)
                transform.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_90 -> transform.setRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                transform.setRotate(-90f)
                transform.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_270 -> transform.setRotate(-90f)
        }
        val longest = maxOf(bitmap.width, bitmap.height)
        if (longest > side) {
            val ratio = side.toFloat() / longest
            transform.postScale(ratio, ratio)
        }
        if (transform.isIdentity) return bitmap
        var result: Bitmap? = null
        try {
            result = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, transform, true)
            return result
        } finally {
            if (result !== bitmap) bitmap.recycle()
        }
    }
}
