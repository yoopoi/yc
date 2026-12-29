package dev.syncdesk.sync_everything

import android.Manifest
import android.annotation.SuppressLint
import android.annotation.TargetApi
import android.app.Activity
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.Result
import java.net.Inet4Address
import java.net.NetworkInterface

/** A foreground, local-only Wi-Fi link. All callbacks share the main looper. */
@Suppress("DEPRECATION")
class HotspotLink(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "syncdesk/hotspot")
    private val main = Handler(Looper.getMainLooper())
    private val wifi = activity.applicationContext.getSystemService(WifiManager::class.java)
    private val connectivity = activity.getSystemService(ConnectivityManager::class.java)
    private val hasWifi = wifi != null && activity.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI)
    private val canHost get() = hasWifi && Build.VERSION.SDK_INT >= 26
    private val canJoin get() = hasWifi && Build.VERSION.SDK_INT >= 29

    private var reservation: AutoCloseable? = null
    private var beforeHost = emptySet<String>()
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var originalBinding: Network? = null
    private var bound: Network? = null
    private var gateway: String? = null
    private var generation = 0
    private var result: Result? = null
    private var permissionAction: (() -> Unit)? = null
    val pending: Boolean get() = result != null
    private val timeout = Runnable { fail("timeout", "连接超时，请保持两台设备在附近并重新尝试。") }

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, reply: Result) {
        when (call.method) {
            "capabilities" -> {
                val battery = activity.getSystemService(BatteryManager::class.java)
                val level = battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
                reply.success(mapOf(
                    "battery" to level.coerceIn(0, 100), "charging" to battery.isCharging,
                    "host" to canHost, "join" to canJoin,
                ))
            }
            "status" -> reply.success(mapOf(
                "hosting" to (reservation != null), "joined" to (bound != null),
                "ip" to if (reservation != null) hostIp() else gateway,
            ))
            "create", "join" -> {
                val hosting = call.method == "create"
                if (pending || reservation != null || callback != null) {
                    return reply.error("busy", "已有热点连接或请求，请先断开。", null)
                }
                if ((hosting && !canHost) || (!hosting && !canJoin)) {
                    return reply.error("unsupported", "当前系统不支持此 Wi-Fi 直连方式。", null)
                }
                result = reply
                val token = ++generation
                runChecked {
                    permitted {
                        if (generation != token) return@permitted
                        if (hosting && Build.VERSION.SDK_INT >= 26) {
                            create(token)
                        } else if (!hosting && Build.VERSION.SDK_INT >= 29) {
                            join(token, call)
                        }
                    }
                }
            }
            "stop" -> {
                fail("cancelled", "已结束热点连接。")
                reply.success(null)
            }
            else -> reply.notImplemented()
        }
    }

    private fun runChecked(block: () -> Unit) {
        try {
            block()
        } catch (_: SecurityException) {
            fail("permission", "请允许附近设备权限，旧版 Android 还需要开启定位服务并允许精确位置。")
        } catch (_: IllegalArgumentException) {
            fail("invalid", "热点名称、密码或加密方式无效。")
        } catch (_: Exception) {
            fail("wifi", "系统未能建立热点连接，请检查无线网络设置并重试。")
        }
    }

    private fun permitted(block: () -> Unit) {
        val permissions = when {
            Build.VERSION.SDK_INT >= 33 -> arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
            Build.VERSION.SDK_INT >= 31 -> arrayOf(
                Manifest.permission.ACCESS_COARSE_LOCATION, Manifest.permission.ACCESS_FINE_LOCATION,
            )
            else -> arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        if (permissions.all { activity.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) {
            block()
        } else {
            permissionAction = block
            activity.requestPermissions(permissions, REQUEST_PERMISSIONS)
        }
    }

    fun onPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQUEST_PERMISSIONS) return
        val action = permissionAction ?: return
        permissionAction = null
        if (grantResults.isEmpty() || grantResults.any { it != PackageManager.PERMISSION_GRANTED }) {
            fail("permission", "缺少 Wi-Fi 连接权限，请允许附近设备或精确位置后重试。")
        } else {
            runChecked(action)
        }
    }

    @TargetApi(26)
    @SuppressLint("MissingPermission")
    private fun create(token: Int) {
        beforeHost = wifiAddresses().values.toSet()
        main.postDelayed(timeout, 25_000)
        wifi.startLocalOnlyHotspot(object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(hotspot: WifiManager.LocalOnlyHotspotReservation) {
                if (generation != token || !pending) {
                    runCatching { hotspot.close() }
                    return
                }
                reservation = hotspot
                runChecked {
                    val ssid: String?
                    val password: String?
                    val security: String
                    if (Build.VERSION.SDK_INT >= 30) {
                        val config = hotspot.softApConfiguration
                        ssid = config.ssid
                        password = config.passphrase
                        security = when (config.securityType) {
                            SoftApConfiguration.SECURITY_TYPE_WPA2_PSK,
                            SoftApConfiguration.SECURITY_TYPE_WPA3_SAE_TRANSITION -> "wpa2"
                            SoftApConfiguration.SECURITY_TYPE_WPA3_SAE -> "wpa3"
                            else -> throw IllegalArgumentException()
                        }
                    } else {
                        val config = requireNotNull(hotspot.wifiConfiguration)
                        ssid = config.SSID?.removeSurrounding("\"")
                        password = config.preSharedKey?.removeSurrounding("\"")
                        security = "wpa2"
                    }
                    require(!ssid.isNullOrEmpty() && ssid != WifiManager.UNKNOWN_SSID)
                    require(!password.isNullOrEmpty())
                    success(mapOf("ssid" to ssid, "password" to password, "security" to security))
                }
            }

            override fun onStopped() {
                if (generation == token) fail("closed", "系统已关闭本地热点。")
            }

            override fun onFailed(reason: Int) {
                if (generation != token) return
                val text = when (reason) {
                    ERROR_NO_CHANNEL -> "没有可用的热点信道，请稍后重试。"
                    ERROR_INCOMPATIBLE_MODE -> "当前无线网络模式冲突，请关闭其他热点后重试。"
                    ERROR_TETHERING_DISALLOWED -> "此设备的系统策略不允许开启热点。"
                    else -> "无法开启本地热点，请检查 Wi-Fi 和系统定位设置。"
                }
                fail("create", text)
            }
        }, main)
    }

    @TargetApi(29)
    @SuppressLint("MissingPermission")
    private fun join(token: Int, call: MethodCall) {
        val ssid = requireNotNull(call.argument<String>("ssid"))
        val password = requireNotNull(call.argument<String>("password"))
        val security = requireNotNull(call.argument<String>("security")).lowercase()
        require(ssid.toByteArray().size in 1..32 && password.length in 8..63)
        val specifier = WifiNetworkSpecifier.Builder().setSsid(ssid)
        when (security) {
            "wpa2" -> specifier.setWpa2Passphrase(password)
            "wpa3" -> specifier.setWpa3Passphrase(password)
            else -> throw IllegalArgumentException()
        }
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(specifier.build())
            .build()
        originalBinding = connectivity.boundNetworkForProcess
        val listener = object : ConnectivityManager.NetworkCallback() {
            private var available: Network? = null
            private var properties: LinkProperties? = null
            private var blocked = true

            override fun onAvailable(network: Network) {
                if (token != generation) return
                available = network
                properties = null
                blocked = true
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                if (token != generation || network != available) return
                properties = linkProperties
                route(network)
            }

            override fun onBlockedStatusChanged(network: Network, isBlocked: Boolean) {
                if (token != generation || network != available) return
                blocked = isBlocked
                if (isBlocked && bound != null) {
                    fail("blocked", "系统已限制此热点连接。")
                } else {
                    route(network)
                }
            }

            private fun route(network: Network) {
                val link = properties ?: return
                if (blocked || link.linkAddresses.none { it.address is Inet4Address }) return
                runChecked {
                    // New Dart sockets use the process default network. Leave
                    // the system default route and other applications untouched.
                    if (bound != network) {
                        if (!connectivity.bindProcessToNetwork(network)) {
                            return@runChecked fail("route", "无法选择热点网络。")
                        }
                        bound = network
                    }
                    gateway = link.routes.firstOrNull {
                        it.isDefaultRoute && it.gateway is Inet4Address
                    }?.gateway?.hostAddress ?: if (Build.VERSION.SDK_INT >= 30) {
                        link.dhcpServerAddress?.hostAddress
                    } else null
                    if (pending) success(null)
                }
            }

            override fun onUnavailable() {
                if (token == generation) fail("join", "未能加入热点，请在系统弹窗中确认连接。")
            }

            override fun onLost(network: Network) {
                if (token == generation && network == available) fail("lost", "热点连接已断开。")
            }
        }
        callback = listener
        main.postDelayed(timeout, 45_000)
        connectivity.requestNetwork(request, listener, main, 44_000)
    }

    // Android exposes no fixed LOHS address. Only report a private Wi-Fi
    // address observed on a new interface, or on a clearly named AP interface.
    private fun wifiAddresses(): Map<String, String> = runCatching {
        val interfaces = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
        interfaces.filter { WIFI_IFACE.containsMatchIn(it.name) && it.isUp }.mapNotNull { net ->
            val address = net.inetAddresses.toList().firstOrNull {
                it is Inet4Address && it.isSiteLocalAddress
            }?.hostAddress ?: return@mapNotNull null
            net.name to address
        }.toMap()
    }.getOrDefault(emptyMap())

    private fun hostIp(): String? {
        val current = wifiAddresses()
        return current.values.firstOrNull { it !in beforeHost }
            ?: current.entries.firstOrNull { AP_IFACE.containsMatchIn(it.key) }?.value
    }

    private fun success(value: Any?) {
        main.removeCallbacks(timeout)
        val reply = result
        result = null
        reply?.success(value)
    }

    private fun fail(code: String, text: String) {
        generation++
        main.removeCallbacks(timeout)
        val reply = result
        result = null
        permissionAction = null
        runCatching { reservation?.close() }
        reservation = null
        beforeHost = emptySet()
        val previous = originalBinding
        val current = bound
        if (current != null && connectivity.boundNetworkForProcess == current) {
            runCatching {
                if (!connectivity.bindProcessToNetwork(previous)) {
                    connectivity.bindProcessToNetwork(null)
                }
            }
        }
        bound = null
        originalBinding = null
        gateway = null
        callback?.let { runCatching { connectivity.unregisterNetworkCallback(it) } }
        callback = null
        reply?.error(code, text, null)
    }

    fun close() {
        channel.setMethodCallHandler(null)
        fail("closed", "应用已关闭。")
    }

    private companion object {
        const val REQUEST_PERMISSIONS = 8164
        val WIFI_IFACE = Regex("^(wlan|wifi|ap|softap|swlan|sap|virt_wifi)", RegexOption.IGNORE_CASE)
        val AP_IFACE = Regex("^(ap|softap|swlan|sap)", RegexOption.IGNORE_CASE)
    }
}
