package dev.syncdesk.sync_everything

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.roundToInt
import kotlin.math.sqrt

internal class PdfPages(private val source: (String) -> File) {
    // Older Android releases require a single open page per renderer. Keep open,
    // render and close on one worker, independent of transfers and thumbnails.
    private val worker = Executors.newSingleThreadExecutor()
    private val sessionPattern = Regex("[0-9a-f]{64}")
    private var session: String? = null
    private var document: PdfRenderer? = null

    fun handle(call: MethodCall, reply: Result) {
        worker.execute {
            if (worker.isShutdown) return@execute
            fun error(message: String) {
                if (!worker.isShutdown) reply.error("pdf", message, null)
            }
            val result = try {
                val id = call.argument<String>("session")
                if (id == null || !sessionPattern.matches(id)) {
                    return@execute error("PDF 会话无效，请重新打开。")
                }
                when (call.method) {
                    "pdfOpen" -> open(id, requireNotNull(call.argument<String>("path")))
                    "pdfPage" -> {
                        val pdf = document
                        if (id != session || pdf == null) {
                            return@execute error("PDF 已关闭，请重新打开。")
                        }
                        val index = call.argument<Int>("page")
                        val width = call.argument<Int>("width")
                        if (index == null || index !in 0 until pdf.pageCount ||
                            width == null || width !in 240..3000
                        ) return@execute error("PDF 页码或显示尺寸无效。")
                        pdf.openPage(index).use { render(it, width) }
                    }
                    "pdfClose" -> {
                        if (id == session) release()
                        null
                    }
                    else -> return@execute reply.notImplemented()
                }
            } catch (_: SecurityException) {
                return@execute error("此 PDF 需要密码或采用了不支持的加密方式，请先解密。")
            } catch (_: OutOfMemoryError) {
                return@execute error("内存不足，请缩小 PDF 页面后重试。")
            } catch (_: Exception) {
                return@execute error(
                    if (call.method == "pdfPage") "无法显示这一页，请尝试其他页面。"
                    else "无法打开 PDF，请检查文件是否完整且可读取。"
                )
            }
            if (!worker.isShutdown) reply.success(result)
        }
    }

    private fun open(id: String, path: String): Map<String, Int> {
        release()
        val fd = ParcelFileDescriptor.open(source(path), ParcelFileDescriptor.MODE_READ_ONLY)
        // PdfRenderer owns the descriptor after successful construction.
        val pdf = try {
            PdfRenderer(fd)
        } catch (failure: Throwable) {
            fd.close()
            throw failure
        }
        if (pdf.pageCount <= 0) {
            pdf.close()
            error("Empty PDF")
        }
        document = pdf
        session = id
        return mapOf("pages" to pdf.pageCount)
    }

    private fun render(page: PdfRenderer.Page, requested: Int): Map<String, Any> {
        require(page.width > 0 && page.height > 0)
        val aspect = page.height.toDouble() / page.width
        val width = minOf(requested.toDouble(), 4096 / aspect, sqrt(8_000_000 / aspect))
            .toInt().coerceAtLeast(1)
        val height = (width * aspect).roundToInt().coerceIn(1, minOf(4096, 8_000_000 / width))
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val data = ByteArrayOutputStream()
        try {
            bitmap.eraseColor(Color.WHITE)
            page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
            bitmap.setHasAlpha(false)
            check(bitmap.compress(Bitmap.CompressFormat.JPEG, 94, data))
        } finally {
            bitmap.recycle()
        }
        return mapOf("bytes" to data.toByteArray(), "width" to width, "height" to height)
    }

    private fun release() {
        val previous = document
        session = null
        document = null
        previous?.close()
    }

    fun close() {
        worker.execute(::release)
        worker.shutdown()
    }
}
