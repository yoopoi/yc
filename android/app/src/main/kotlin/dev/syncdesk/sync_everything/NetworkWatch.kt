package dev.syncdesk.sync_everything

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel

/** Wake discovery on address changes, including non-default LAN and VPN links.
 * The engine always re-enumerates allowed interfaces before binding a socket. */
internal class NetworkWatch(context: Context, messenger: BinaryMessenger) : EventChannel.StreamHandler {
    private val manager = context.getSystemService(ConnectivityManager::class.java)
    private val channel = EventChannel(messenger, "syncdesk/network")
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var visible = false
    private var callback: ConnectivityManager.NetworkCallback? = null

    init {
        channel.setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
        update()
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        update()
    }

    fun setVisible(value: Boolean) {
        visible = value
        update()
    }

    private fun update() {
        if (!visible || sink == null) {
            val old = callback ?: return
            callback = null
            runCatching { manager.unregisterNetworkCallback(old) }
            return
        }
        if (callback != null) return
        val listener = object : ConnectivityManager.NetworkCallback() {
            private fun changed() {
                main.post {
                    // The Activity can stop and restart before delivery.
                    if (callback === this && visible) sink?.success(true)
                }
            }

            override fun onAvailable(network: Network) = changed()
            override fun onLost(network: Network) = changed()
            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) = changed()
        }
        try {
            val request = NetworkRequest.Builder()
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build()
            manager.registerNetworkCallback(request, listener)
            callback = listener
        } catch (_: RuntimeException) {
            // Restricted devices can still use periodic interface enumeration.
        }
    }

    fun close() {
        setVisible(false)
        sink = null
        channel.setStreamHandler(null)
    }
}
