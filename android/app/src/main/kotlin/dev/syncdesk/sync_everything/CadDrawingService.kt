package dev.syncdesk.sync_everything

import android.app.Service
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Message
import android.os.Messenger
import android.os.Process
import android.os.RemoteException
import com.yimap.yimap_app.NativeCadRuntime
import java.io.File

/** Private :cad process. Only model-space open, tile and close are accepted. */
class CadDrawingService : Service() {
    companion object {
        internal const val OPEN = 1
        internal const val TILE = 2
        internal const val CLOSE = 3
        internal val SESSION = Regex("[a-f0-9]{64}")

        // Mono attaches the initializing thread. Keep it across unbind/rebind
        // while Android caches this process. Never start it in the UI process.
        private val thread by lazy { HandlerThread("SyncDesk CAD").apply { start() } }
    }

    private class Drawing(val session: String, val document: String)
    private var active: Drawing? = null
    private val worker by lazy {
        Handler(thread.looper) { message ->
            if (message.sendingUid == Process.myUid()) dispatch(message)
            true
        }
    }

    override fun onBind(intent: Intent): IBinder = Messenger(worker).binder

    override fun onDestroy() {
        worker.post { runCatching { release() } }
        super.onDestroy()
    }

    private fun dispatch(request: Message) {
        val reply = request.replyTo ?: return
        val payload = try {
            val args = request.data
            val session = requireNotNull(args.getString("session"))
            require(SESSION.matches(session))
            when (request.what) {
                OPEN -> open(session, requireNotNull(args.getString("path")))
                TILE -> {
                    val drawing = active
                    if (drawing == null || drawing.session != session) {
                        failure("图纸已关闭，请重新打开。")
                    } else {
                        val x = args.getInt("x", -1)
                        val y = args.getInt("y", -1)
                        val level = args.getInt("level", -1)
                        require(level in 0..23 && x in 0 until (1 shl level) && y in 0 until (1 shl level))
                        val data = NativeCadRuntime.render(drawing.document, x, y, level)
                        // A 256 px RGBA tile needs less than 300 KiB even uncompressed.
                        require(data.size <= 384 * 1024)
                        Bundle().apply { if (data.isNotEmpty()) putByteArray("bytes", data) }
                    }
                }
                CLOSE -> {
                    if (active?.session == session) release()
                    Bundle()
                }
                else -> failure("图纸操作无效。")
            }
        } catch (_: LinkageError) {
            failure("此设备不支持原生 CAD")
        } catch (_: OutOfMemoryError) {
            failure("内存不足，无法显示此图纸。")
        } catch (e: Exception) {
            // Never return a native exception, file name or model data to logs.
            failure(when {
                request.what == TILE -> "无法加载此处的图纸内容。"
                e.message == "图纸中没有可查看的模型空间内容。" -> "图纸中没有可查看的模型空间内容。"
                else -> "无法读取图纸，请确认文件完整且为支持的 DWG 或 DXF 版本。"
            })
        }
        try {
            reply.send(Message.obtain(null, request.what, request.arg1, 0).apply { data = payload })
        } catch (_: RemoteException) {
            // The client may already have closed the app.
        }
    }

    private fun failure(text: String) = Bundle().apply { putString("error", text) }

    private fun open(session: String, path: String): Bundle {
        // The trusted UI process already checked its folder grant. Recheck
        // the file type and canonical path here before passing it to JNI.
        val file = File(path)
        require(file.isAbsolute && file.canonicalPath == path && file.isFile && file.canRead())
        require(file.extension.lowercase() in setOf("dwg", "dxf"))
        release()
        NativeCadRuntime.start(applicationContext)
        val info = NativeCadRuntime.openDrawing(file)
        active = Drawing(session, info.getString("documentId"))
        return Bundle().apply {
            putDouble("widthRatio", info.getDouble("widthRatio"))
            putDouble("heightRatio", info.getDouble("heightRatio"))
            putDouble("centerX", info.optDouble("centerX", .5))
            putDouble("centerY", info.optDouble("centerY", .5))
            putBoolean("clusterFit", info.optBoolean("clusterFit"))
        }
    }

    private fun release() {
        val previous = active ?: return
        active = null
        NativeCadRuntime.closeDrawing(previous.document)
    }
}
