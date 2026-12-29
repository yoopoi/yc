package dev.syncdesk.sync_everything

import android.app.Activity
import android.app.ActivityManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import android.view.Display
import android.widget.Toast
import java.io.File
import java.nio.ByteBuffer
import kotlin.concurrent.thread

/** Each tap needs a new system grant. Neither the token nor the result survives a restart. */
@Suppress("DEPRECATION")
internal class ChatCapture(
    private val activity: Activity,
    private val folder: File,
    private val finish: (Int) -> Unit
) : ResultReceiver(Handler(Looper.getMainLooper())) {
    companion object {
        const val REQUEST = 4535
    }

    private var started = false
    private var finished = false

    fun launch() {
        val manager = activity.getSystemService(MediaProjectionManager::class.java)
        activity.startActivityForResult(manager.createScreenCaptureIntent(), REQUEST)
    }

    fun onPermission(code: Int, data: Intent?) {
        if (started || finished) return
        if (code != Activity.RESULT_OK || data == null) return cancel()
        try {
            val intent = Intent(activity, ChatCaptureService::class.java)
                .putExtra("grant", data).putExtra("folder", folder.path).putExtra("reply", this)
            if (Build.VERSION.SDK_INT >= 30) {
                val bounds = activity.windowManager.maximumWindowMetrics.bounds
                intent.putExtra("size", Point(bounds.width(), bounds.height()))
            }
            if (Build.VERSION.SDK_INT >= 26) activity.startForegroundService(intent)
            else activity.startService(intent)
            started = true
        } catch (_: Exception) {
            onReceiveResult(-1, null)
        }
    }

    fun cancel() {
        if (started) activity.stopService(Intent(activity, ChatCaptureService::class.java))
        onReceiveResult(0, null)
    }

    override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
        if (finished) return
        finished = true
        if (resultCode == 1 && !activity.hasWindowFocus() && !activity.isFinishing) {
            // Some systems disallow bringing background tasks forward. The draft
            // remains available even when the user has to return manually.
            runCatching {
                activity.getSystemService(ActivityManager::class.java).appTasks
                    .firstOrNull {
                        val info = it.taskInfo
                        (if (Build.VERSION.SDK_INT >= 29) info.taskId else info.id) == activity.taskId
                    }?.moveToFront()
            }
        }
        finish(resultCode)
    }
}

/** A non-exported, non-restarting service for one frame only, never a recorder. */
@Suppress("DEPRECATION")
class ChatCaptureService : Service() {
    private companion object {
        const val CHANNEL = "chat_screenshot"
        const val DELAY = 3000L
    }

    private val main = Handler(Looper.getMainLooper())
    private lateinit var folder: File
    private var reply: ResultReceiver? = null
    private var projection: MediaProjection? = null
    private var display: VirtualDisplay? = null
    private var reader: ImageReader? = null
    private val callback = object : MediaProjection.Callback() {
        override fun onStop() {
            if (projection != null) complete(0)
        }

        // Android 14+ reports the actual selected app's bounds only after
        // projection has begun. Resize the same display without reusing a grant.
        override fun onCapturedContentResize(width: Int, height: Int) {
            val active = display ?: return
            val old = reader ?: return
            if (width == old.width && height == old.height) return
            runCatching {
                active.resize(width, height, resources.configuration.densityDpi)
                active.surface = newReader(width, height).surface
            }.onFailure { complete(-1) }
        }
    }

    override fun onBind(intent: Intent) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null || intent.action == "cancel") {
            complete(0)
            return START_NOT_STICKY
        }
        val receiver = intent.getParcelableExtra<ResultReceiver>("reply")
        if (reply != null) {
            receiver?.send(-1, null)
            return START_NOT_STICKY
        }
        reply = receiver
        try {
            val notification = countdown()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(ChatCapture.REQUEST, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            } else startForeground(ChatCapture.REQUEST, notification)
            folder = SharedFiles(this).captureFolder(requireNotNull(intent.getStringExtra("folder")))
            val size = intent.getParcelableExtra<Point>("size")
            val grant = requireNotNull(intent.getParcelableExtra<Intent>("grant"))
            val manager = getSystemService(MediaProjectionManager::class.java)
            projection = requireNotNull(manager.getMediaProjection(Activity.RESULT_OK, grant))
            projection!!.registerCallback(callback, main)
            Toast.makeText(this, "3 秒后截图，请切换到要截取的内容", Toast.LENGTH_SHORT).show()
            // Do not request a surface or any frames during the countdown.
            main.postDelayed({ capture(size) }, DELAY)
            main.postDelayed({ complete(-1) }, DELAY + 8000L)
        } catch (_: Exception) {
            complete(-1)
        }
        return START_NOT_STICKY
    }

    private fun countdown(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, "聊天截图", NotificationManager.IMPORTANCE_LOW)
            )
            Notification.Builder(this, CHANNEL)
        } else Notification.Builder(this)
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        val cancel = PendingIntent.getService(
            this, 0, Intent(this, ChatCaptureService::class.java).setAction("cancel"),
            PendingIntent.FLAG_IMMUTABLE
        )
        return builder.setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentTitle("硬传 · 单次截图").setContentText("轻触取消截图")
            .setContentIntent(cancel).setOngoing(true)
            .setWhen(System.currentTimeMillis() + DELAY)
            .setUsesChronometer(true).setChronometerCountDown(true).build()
    }

    private fun newReader(width: Int, height: Int): ImageReader {
        reader?.close()
        val source = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
        reader = source
        source.setOnImageAvailableListener(::readFrame, main)
        return source
    }

    private fun capture(initialSize: Point?) {
        runCatching {
            val size = initialSize ?: Point().also {
                getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(it)
            }
            val source = newReader(size.x, size.y)
            display = requireNotNull(projection!!.createVirtualDisplay(
                "硬传 · 单次截图", size.x, size.y, resources.configuration.densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, source.surface, null, main
            ))
        }.onFailure { complete(-1) }
    }

    private fun readFrame(source: ImageReader) {
        if (reader !== source) return
        val bitmap = runCatching {
            val image = source.acquireLatestImage() ?: return
            image.use { it.toBitmap() }
        }.getOrElse { return complete(-1) }
        // Release the screen before doing any PNG compression or disk IO.
        releaseScreen()
        thread(name = "chat-screenshot") {
            var file: File? = null
            val success = runCatching {
                val target = File.createTempFile("截图-", ".png", folder)
                file = target
                target.outputStream().buffered().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            }.getOrDefault(false)
            bitmap.recycle()
            main.post {
                if (!success || reply == null) file?.delete()
                if (reply != null) complete(if (success) 1 else -1)
            }
        }
    }

    // Row stride on real devices can contain padding. The last row need not
    // include it, so copying an artificially widened image can underflow.
    private fun Image.toBitmap(): Bitmap {
        val plane = planes.first()
        val rowBytes = width * 4
        require(plane.pixelStride == 4 && plane.rowStride >= rowBytes)
        val source = plane.buffer
        val pixels = if (plane.rowStride == rowBytes) source else {
            val packed = ByteBuffer.allocateDirect(rowBytes * height)
            for (row in 0 until height) {
                val start = row * plane.rowStride
                source.limit(start + rowBytes).position(start)
                packed.put(source)
            }
            packed.rewind()
            packed
        }
        return Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply {
            copyPixelsFromBuffer(pixels)
        }
    }

    private fun releaseScreen() {
        main.removeCallbacksAndMessages(null)
        val active = projection
        projection = null
        active?.unregisterCallback(callback)
        display?.release()
        display = null
        reader?.close()
        reader = null
        active?.stop()
    }

    private fun complete(count: Int) {
        releaseScreen()
        reply?.send(count, null)
        reply = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        releaseScreen()
        reply?.send(0, null)
        reply = null
        super.onDestroy()
    }
}
