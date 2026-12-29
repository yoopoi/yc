package dev.syncdesk.sync_everything

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.RemoteException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result
import java.util.ArrayDeque
import java.util.concurrent.Executor

/** Flutter-side proxy. Never loads Mono or decodes drawings in the UI process. */
internal class CadDrawings(
    private val app: Context,
    private val shared: SharedFiles,
    private val operations: Executor
) {
    private class Request(val command: Int, val args: Bundle, val reply: Result)

    private val main = Handler(Looper.getMainLooper())
    private var connection: Link? = null
    private var destroyed = false

    fun handle(call: MethodCall, reply: Result) {
        val session = call.argument<String>("session")
        if (destroyed || session == null || !CadDrawingService.SESSION.matches(session)) {
            return reply.error("cad", "图纸会话无效，请重新打开。", null)
        }
        val args = Bundle().apply { putString("session", session) }
        val command = when (call.method) {
            "cadOpen" -> {
                args.putString("path", requireNotNull(call.argument<String>("path")))
                CadDrawingService.OPEN
            }
            "cadTile" -> {
                if (connection?.session != session) {
                    return reply.error("cad", "图纸已断开，请重新打开。", null)
                }
                for (key in listOf("level", "x", "y")) {
                    args.putInt(key, requireNotNull(call.argument<Int>(key)))
                }
                CadDrawingService.TILE
            }
            "cadClose" -> {
                if (connection?.session != session) return reply.success(null)
                CadDrawingService.CLOSE
            }
            else -> return reply.notImplemented()
        }
        val link = connection ?: Link().also { connection = it }
        if (command == CadDrawingService.OPEN) link.session = session
        link.enqueue(Request(command, args, reply))
    }

    fun close() {
        destroyed = true
        connection?.detach()
    }

    // Flutter and ServiceConnection callbacks all run on the main looper.
    // One in-flight request bounds the amount of PNG data in Binder buffers.
    private inner class Link : ServiceConnection {
        var session: String? = null
        private var bound = false
        private var remote: Messenger? = null
        private val requests = ArrayDeque<Request>()
        private var sequence = 0
        private var busy = false
        private val timeout = Runnable { detach("图纸加载超时，请重新打开。") }
        private val receiver = Messenger(Handler(Looper.getMainLooper()) { message ->
            if (connection === this && busy && sequence == message.arg1) complete(message.data)
            true
        })

        fun enqueue(request: Request) {
            if (request.command == CadDrawingService.TILE && requests.size >= 32) {
                return request.reply.error("cad", "图纸加载繁忙，请稍后重试。", null)
            }
            requests.addLast(request)
            if (!bound) {
                bound = try {
                    val intent = Intent(app, CadDrawingService::class.java)
                    app.bindService(intent, this, Context.BIND_AUTO_CREATE)
                } catch (_: RuntimeException) {
                    false
                }
                if (!bound) return detach("无法启动本地图纸服务。")
                main.postDelayed(timeout, 15_000)
            }
            sendNext()
        }

        override fun onServiceConnected(name: ComponentName, binder: IBinder) {
            if (connection !== this) return
            main.removeCallbacks(timeout)
            remote = Messenger(binder)
            sendNext()
        }

        override fun onServiceDisconnected(name: ComponentName) = detach()
        override fun onBindingDied(name: ComponentName) = detach()
        override fun onNullBinding(name: ComponentName) = detach()

        private fun sendNext() {
            val target = remote ?: return
            if (busy) return
            val current = requests.peekFirst() ?: return
            busy = true
            main.postDelayed(timeout, if (current.command == CadDrawingService.OPEN) 180_000L else 45_000L)
            if (current.command != CadDrawingService.OPEN) return submit(target, current)
            // The main process owns the current folder grant. SharedPreferences
            // can be stale in a cached service process after a folder change.
            operations.execute {
                val valid = try {
                    shared.cadSource(
                        requireNotNull(current.args.getString("path")),
                        requireNotNull(current.args.getString("session"))
                    )
                    true
                } catch (_: Exception) {
                    false
                }
                main.post {
                    if (connection !== this || requests.peekFirst() !== current) return@post
                    if (valid) submit(target, current)
                    else complete(Bundle().apply { putString("error", "图纸已移动或不在授权目录中。") })
                }
            }
        }

        private fun submit(target: Messenger, current: Request) {
            try {
                target.send(Message.obtain(null, current.command, ++sequence, 0).apply {
                    replyTo = receiver
                    data = current.args
                })
            } catch (_: RemoteException) {
                detach()
            }
        }

        private fun complete(data: Bundle) {
            main.removeCallbacks(timeout)
            val current = requests.removeFirst()
            busy = false
            val failure = data.getString("error")
            if (failure != null) {
                current.reply.error("cad", failure, null)
            } else {
                val result = when (current.command) {
                    CadDrawingService.OPEN -> mapOf(
                        "widthRatio" to data.getDouble("widthRatio"),
                        "heightRatio" to data.getDouble("heightRatio"),
                        "centerX" to data.getDouble("centerX"),
                        "centerY" to data.getDouble("centerY"),
                        "clusterFit" to data.getBoolean("clusterFit")
                    )
                    CadDrawingService.TILE -> data.getByteArray("bytes")?.let { mapOf("bytes" to it) }
                    else -> null
                }
                current.reply.success(result)
            }
            if (requests.isEmpty() && (current.command == CadDrawingService.CLOSE ||
                    current.command == CadDrawingService.OPEN && failure != null)) detach()
            else sendNext()
        }

        fun detach(message: String = "本地图纸服务已断开，请重新打开图纸。") {
            if (connection !== this) return
            connection = null
            main.removeCallbacks(timeout)
            if (bound) runCatching { app.unbindService(this) }
            if (!destroyed) {
                for (request in requests) request.reply.error("cad", message, null)
            }
            requests.clear()
        }
    }
}
