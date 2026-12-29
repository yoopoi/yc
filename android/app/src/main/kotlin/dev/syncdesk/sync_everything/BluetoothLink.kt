package dev.syncdesk.sync_everything

import android.Manifest.permission
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.JsonReader
import android.util.JsonToken
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.StringReader
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors

/**
 * One secure, paired RFCOMM link for negotiating a local Wi-Fi connection.
 * State transitions run on the UI thread; socket I/O never blocks that thread.
 * Each connection owns its queue so an old reader cannot inject into a new one.
 */
@SuppressLint("MissingPermission")
@Suppress("DEPRECATION")
internal class BluetoothLink(private val activity: MainActivity) {
    private companion object {
        val SERVICE: UUID = UUID.fromString("a770b175-5d4a-4f8d-9e53-248af19bb3d1")
        const val PERMISSIONS = 8150
        const val ENABLE = 8151
        const val VISIBLE = 8152
        const val HELLO = 0x53444231 // SDB1
        const val MAX_BYTES = 8192
    }

    private class Link(val socket: BluetoothSocket, val name: String) {
        val session = UUID.randomUUID().toString()
        val inbox = ArrayBlockingQueue<String>(16)
        var ready = false
        var writing = false
        var consent: Dialog? = null
        var needsConsent = false
    }

    private val main = Handler(Looper.getMainLooper())
    private val pool = Executors.newFixedThreadPool(3)
    private val adapter by lazy { activity.getSystemService(BluetoothManager::class.java)?.adapter }
    private val devices = linkedMapOf<String, Map<String, Any>>()
    private var server: BluetoothServerSocket? = null
    private var peer: Link? = null
    private var running = false
    private var scanning = false
    private var pairing = false
    private var visible = false
    private var error: String? = null
    private var request: Result? = null
    private var wantVisible = false
    private val leave = Runnable { stop() }
    private val timeout = Runnable { peer?.let { disconnect(it, "蓝牙连接超时，请重新连接。") } }

    fun foreground() {
        visible = true
        main.removeCallbacks(leave)
        peer?.takeIf { it.needsConsent }?.let { prompt(it) }
    }

    fun background(hotspotPending: Boolean) {
        visible = false
        // Android permission, pairing and network chooser activities can briefly
        // cover our entire activity. Do not accept new peers while covered.
        if (request != null || pairing || hotspotPending) main.postDelayed(leave, 45_000)
        else stop()
    }

    fun close() {
        stop()
        pool.shutdown()
    }

    fun handle(call: MethodCall, reply: Result) {
        when (call.method) {
            "btState" -> {
                val link = peer
                val messages = mutableListOf<String>()
                if (visible && link?.ready == true) link.inbox.drainTo(messages)
                reply.success(mapOf(
                    "devices" to devices.values.toList(), "messages" to messages,
                    "session" to link?.session,
                    "connected" to link?.takeIf { it.ready }?.name,
                    "connecting" to (link != null && !link.ready),
                    "scanning" to scanning, "error" to error
                ))
            }
            "btStop" -> { stop(); reply.success(null) }
            "btStart", "btVisible" -> {
                if (request != null || peer != null || !visible) {
                    reply.error("bluetooth", "请先完成当前蓝牙连接操作。", null)
                    return
                }
                request = reply
                wantVisible = call.method == "btVisible"
                error = null
                begin()
            }
            "btConnect" -> connect(call.argument<String>("address"), reply)
            "btSend" -> send(call.argument<String>("data"), reply)
        }
    }

    private fun requiredPermissions() = when {
        Build.VERSION.SDK_INT < 31 -> listOf(permission.ACCESS_FINE_LOCATION)
        wantVisible -> listOf(permission.BLUETOOTH_CONNECT, permission.BLUETOOTH_SCAN,
            permission.BLUETOOTH_ADVERTISE)
        else -> listOf(permission.BLUETOOTH_CONNECT, permission.BLUETOOTH_SCAN)
    }.filter { activity.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }

    private fun finish(message: String? = null) {
        val result = request ?: return
        request = null
        if (message == null) result.success(null) else {
            error = message
            result.error("bluetooth", message, null)
        }
    }

    fun permissions(code: Int) {
        if (code != PERMISSIONS || request == null) return
        if (requiredPermissions().isEmpty()) begin()
        else finish(if (Build.VERSION.SDK_INT < 31) "旧版 Android 需要位置权限才能扫描蓝牙。"
            else "请允许查找和连接附近设备。")
    }

    fun activityResult(code: Int, result: Int) {
        if (request == null) return
        when (code) {
            ENABLE -> if (result == Activity.RESULT_OK && runCatching { adapter?.isEnabled }.getOrNull() == true) {
                begin()
            } else finish("未开启蓝牙，请在系统开启后重试。")
            VISIBLE -> finish(if (result > 0) null else "已取消蓝牙可见。")
        }
    }

    private fun begin() {
        try {
            val radio = adapter ?: return finish("此设备不支持蓝牙。")
            val missing = requiredPermissions()
            if (missing.isNotEmpty()) {
                activity.requestPermissions(missing.toTypedArray(), PERMISSIONS)
                return
            }
            if (!radio.isEnabled) {
                activity.startActivityForResult(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE), ENABLE)
                return
            }
            if (!running) {
                val filter = IntentFilter().apply {
                    addAction(BluetoothDevice.ACTION_FOUND)
                    addAction(BluetoothDevice.ACTION_BOND_STATE_CHANGED)
                    addAction(BluetoothAdapter.ACTION_DISCOVERY_FINISHED)
                    addAction(BluetoothAdapter.ACTION_STATE_CHANGED)
                }
                // System Bluetooth events originate from a privileged non-system UID.
                if (Build.VERSION.SDK_INT >= 33) {
                    activity.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
                } else activity.registerReceiver(receiver, filter)
                running = true
            }
            listen()
            if (server == null) return finish(error ?: "无法启动蓝牙连接。")
            if (!wantVisible) devices.clear()
            radio.bondedDevices.forEach(::remember)
            if (wantVisible) {
                cancelScan()
                activity.startActivityForResult(Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE)
                    .putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 120), VISIBLE)
            } else {
                scanning = radio.isDiscovering || radio.startDiscovery()
                if (!scanning) error = "未能开始扫描，请检查附近设备权限或系统定位开关。"
                finish()
            }
        } catch (_: Exception) {
            finish("无法启动蓝牙，请检查系统权限和蓝牙状态。")
        }
    }

    private fun name(device: BluetoothDevice): String =
        device.name.orEmpty().replace(Regex("""[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]"""), "")
            .trim().take(60).ifEmpty { device.address }

    private fun remember(device: BluetoothDevice) {
        val address = device.address ?: return
        if (!BluetoothAdapter.checkBluetoothAddress(address)) return
        if (device.type == BluetoothDevice.DEVICE_TYPE_LE) return
        if (devices.size >= 128 && address !in devices) return
        devices[address] = mapOf(
            "name" to name(device), "address" to address,
            "paired" to (device.bondState == BluetoothDevice.BOND_BONDED)
        )
    }

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (!running) return
            runCatching {
                when (intent.action) {
                    BluetoothDevice.ACTION_FOUND, BluetoothDevice.ACTION_BOND_STATE_CHANGED -> {
                        val device = intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)
                            ?: return
                        remember(device)
                        if (intent.action == BluetoothDevice.ACTION_BOND_STATE_CHANGED) {
                            pairing = device.bondState == BluetoothDevice.BOND_BONDING
                        }
                    }
                    BluetoothAdapter.ACTION_DISCOVERY_FINISHED -> scanning = false
                    BluetoothAdapter.ACTION_STATE_CHANGED -> if (adapter?.isEnabled == false) {
                        stop()
                        error = "蓝牙已关闭。"
                    }
                }
            }
        }
    }

    private fun cancelScan() {
        if (scanning) runCatching { adapter?.cancelDiscovery() }
        scanning = false
    }

    private fun listen() {
        if (!running || server != null || peer != null) return
        val listener = try {
            adapter!!.listenUsingRfcommWithServiceRecord("SyncDesk", SERVICE)
        } catch (_: Exception) {
            error = "无法监听蓝牙连接，请重试。"
            return
        }
        server = listener
        pool.execute {
            val socket = runCatching { listener.accept() }.getOrNull()
            runCatching { listener.close() }
            main.post {
                if (server !== listener) {
                    runCatching { socket?.close() }
                    return@post
                }
                server = null
                if (socket == null) {
                    error = "蓝牙监听已停止，请重新扫描。"
                } else if (peer != null || (!visible && !pairing && request == null)) {
                    runCatching { socket.close() }
                    listen()
                } else {
                    attach(socket, outgoing = false)
                }
            }
        }
    }

    private fun connect(address: String?, reply: Result) {
        val radio = adapter
        if (!running || !visible || peer != null || address !in devices || radio == null) {
            return reply.error("bluetooth", "请先扫描并选择一台设备。", null)
        }
        cancelScan()
        val socket = radio.getRemoteDevice(address).createRfcommSocketToServiceRecord(SERVICE)
        attach(socket, outgoing = true)
        reply.success(null)
    }

    private fun attach(socket: BluetoothSocket, outgoing: Boolean) {
        val link = try {
            Link(socket, name(socket.remoteDevice))
        } catch (_: Exception) {
            runCatching { socket.close() }
            error = "无法识别蓝牙设备。"
            listen()
            return
        }
        peer = link
        cancelScan()
        val previous = server
        server = null
        runCatching { previous?.close() }
        error = null
        main.postDelayed(timeout, 60_000)
        pool.execute {
            try {
                if (outgoing) socket.connect()
                // Secure RFCOMM delegates bonding and encryption to the system.
                check(socket.remoteDevice.bondState == BluetoothDevice.BOND_BONDED)
                if (outgoing) DataOutputStream(socket.outputStream).apply { writeInt(HELLO); flush() }
                check(DataInputStream(socket.inputStream).readInt() == HELLO)
                main.post {
                    if (peer !== link) return@post
                    if (outgoing) ready(link) else prompt(link)
                }
            } catch (_: Exception) {
                main.post { disconnect(link, "蓝牙连接失败或对方未同意，请确认两端已打开蓝牙连接页。") }
            }
        }
    }

    private fun prompt(link: Link) {
        link.needsConsent = !visible
        if (!visible || link.consent != null) return
        link.consent = activity.consent(
            "允许这台设备连接？",
            "设备名称  ${link.name}\n蓝牙地址  ${link.socket.remoteDevice.address}\n\n仅在确认对方身份后允许。连接后可交换临时热点信息。",
            "允许连接"
        ) { allowed ->
            if (peer !== link) return@consent
            if (!allowed) {
                disconnect(link, "已拒绝连接。")
                return@consent
            }
            pool.execute {
                try {
                    DataOutputStream(link.socket.outputStream).apply { writeInt(HELLO); flush() }
                    main.post { if (peer === link) ready(link) }
                } catch (_: Exception) {
                    main.post { disconnect(link, "蓝牙连接已中断。") }
                }
            }
        }
    }

    private fun ready(link: Link) {
        main.removeCallbacks(timeout)
        link.ready = true
        pool.execute {
            try {
                val input = DataInputStream(link.socket.inputStream)
                while (true) {
                    val length = input.readInt()
                    require(length in 2..MAX_BYTES)
                    val bytes = ByteArray(length)
                    input.readFully(bytes)
                    val text = Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString()
                    require(validMessage(text) && link.inbox.offer(text))
                }
            } catch (_: Exception) {
                main.post { disconnect(link, "蓝牙连接已断开。") }
            }
        }
    }

    // Reject malformed and excessively nested objects before forwarding them
    // to Flutter. The negotiated schema and phase are checked by the caller.
    private fun validMessage(text: String): Boolean = runCatching {
        JsonReader(StringReader(text)).use { reader ->
            require(reader.peek() == JsonToken.BEGIN_OBJECT)
            var depth = 0
            while (true) {
                when (reader.peek()) {
                    JsonToken.BEGIN_ARRAY -> { reader.beginArray(); depth++ }
                    JsonToken.BEGIN_OBJECT -> { reader.beginObject(); depth++ }
                    JsonToken.END_ARRAY -> { reader.endArray(); depth-- }
                    JsonToken.END_OBJECT -> { reader.endObject(); depth-- }
                    JsonToken.END_DOCUMENT -> break
                    JsonToken.NAME -> reader.nextName()
                    else -> reader.skipValue()
                }
                require(depth in 0..12)
            }
            depth == 0
        }
    }.getOrDefault(false)

    private fun send(data: String?, reply: Result) {
        val link = peer
        if (!visible || link == null || !link.ready || link.writing) {
            return reply.error("bluetooth", "蓝牙连接暂不可用。", null)
        }
        val bytes = data?.toByteArray()
        if (bytes == null || bytes.size !in 2..MAX_BYTES || !validMessage(data)) {
            return reply.error("bluetooth", "蓝牙消息格式错误或超过 8 KiB。", null)
        }
        link.writing = true
        main.postDelayed(timeout, 15_000)
        pool.execute {
            val ok = runCatching {
                DataOutputStream(link.socket.outputStream).apply {
                    writeInt(bytes.size)
                    write(bytes)
                    flush()
                }
            }.isSuccess
            main.post {
                if (peer === link) {
                    link.writing = false
                    main.removeCallbacks(timeout)
                    if (!ok) disconnect(link, "蓝牙发送失败。")
                }
                if (ok) reply.success(null)
                else reply.error("bluetooth", "蓝牙发送失败。", null)
            }
        }
    }

    private fun disconnect(link: Link, reason: String) {
        if (peer !== link) return
        peer = null
        main.removeCallbacks(timeout)
        link.consent?.dismiss()
        runCatching { link.socket.close() }
        link.inbox.clear()
        error = reason
        listen()
    }

    private fun stop() {
        main.removeCallbacks(leave)
        if (running) runCatching { activity.unregisterReceiver(receiver) }
        running = false
        pairing = false
        finish("蓝牙操作已取消。")
        cancelScan()
        runCatching { server?.close() }
        server = null
        peer?.let { disconnect(it, "已断开") }
        devices.clear()
        error = null
    }
}

