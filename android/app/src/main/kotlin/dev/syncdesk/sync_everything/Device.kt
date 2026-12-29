package dev.syncdesk.sync_everything

import android.app.ActivityManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.StatFs
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.net.Inet4Address
import java.net.NetworkInterface
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Flutter's settings contain pairing credentials and the TLS private key. */
internal class Device(private val context: Context) {
    private val state = AtomicFile(File(context.noBackupFilesDir, "peers.v1"))
    private val alias = "SyncDesk.state.v1"

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        val params = KeyGenParameterSpec.Builder(
            alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            .apply { init(params) }.generateKey()
    }

    fun save(value: String): Nothing? {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        val encrypted = cipher.doFinal(value.toByteArray())
        check(cipher.iv.size == 12)
        val output = state.startWrite()
        try {
            output.write(cipher.iv)
            output.write(encrypted)
            state.finishWrite(output)
        } catch (error: Exception) {
            state.failWrite(output)
            throw error
        }
        return null
    }

    fun load(): String? {
        if (!state.baseFile.exists()) return null
        val bytes = state.readFully()
        require(bytes.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, 12))
        return String(cipher.doFinal(bytes, 12, bytes.size - 12), Charsets.UTF_8)
    }

    val model get() = Build.MODEL.ifBlank { "Android" }
    private var previous: Pair<Long, Long>? = null

    // Most recent Android releases restrict access to /proc/stat. Do not
    // mistake app process CPU time for whole-device load when it is blocked.
    private fun cpuLoad(): Double? = runCatching {
        val line = File("/proc/stat").bufferedReader().use { it.readLine() }
        val ticks = line.trim().split(Regex("\\s+")).drop(1).take(8).map { it.toLong() }
        val total = ticks.sum()
        val idle = ticks[3] + ticks.getOrElse(4) { 0L }
        val last = previous
        previous = total to idle
        if (last == null || total <= last.first) null
        else (1.0 - (idle - last.second).toDouble() / (total - last.first)).coerceIn(0.0, 1.0)
    }.getOrNull()

    fun stats(root: File): Map<String, Any?> {
        val memory = ActivityManager.MemoryInfo()
        context.getSystemService(ActivityManager::class.java).getMemoryInfo(memory)
        val fs = StatFs(root.path)
        val soc = if (Build.VERSION.SDK_INT >= 31) Build.SOC_MODEL else Build.HARDWARE
        val chip = soc.takeIf { it.isNotBlank() && it != Build.UNKNOWN } ?: Build.SUPPORTED_ABIS.first()
        return mapOf(
            "memory" to memory.totalMem, "available" to memory.availMem,
            "total" to fs.totalBytes, "free" to fs.availableBytes,
            "model" to model, "cpu" to "$chip · ${Runtime.getRuntime().availableProcessors()} 核",
            "os" to "Android ${Build.VERSION.RELEASE}", "load" to cpuLoad()
        )
    }

    fun interfaces(): List<Map<String, String>> {
        val adapters = NetworkInterface.getNetworkInterfaces() ?: return emptyList()
        return adapters.toList().flatMap { adapter ->
            runCatching {
                if (!adapter.isUp || adapter.isLoopback) return@runCatching emptyList()
                adapter.interfaceAddresses.mapNotNull { entry ->
                    val address = entry.address as? Inet4Address ?: return@mapNotNull null
                    val prefix = entry.networkPrefixLength.toInt()
                    if (address.isLoopbackAddress || prefix !in 0..32) return@mapNotNull null
                    val bits = if (prefix == 0) 0 else -1 shl (32 - prefix)
                    val mask = (3 downTo 0).joinToString(".") { ((bits ushr (it * 8)) and 255).toString() }
                    mapOf("name" to adapter.name, "ip" to address.hostAddress!!, "mask" to mask)
                }
            }.getOrDefault(emptyList())
        }
    }

    // Prefer the platform's transport on the client side. A tethering host can
    // have a downstream interface that does not appear in allNetworks at all.
    @Suppress("DEPRECATION")
    private fun matching(transport: Int?, pattern: String): List<String> {
        val network = context.getSystemService(ConnectivityManager::class.java)
        val names = runCatching {
            network.allNetworks.mapNotNull {
                val caps = network.getNetworkCapabilities(it)
                if (transport != null && caps?.hasTransport(transport) == true &&
                    !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                ) network.getLinkProperties(it)?.interfaceName else null
            }
        }.getOrDefault(emptyList())
        val fallback = Regex(pattern, RegexOption.IGNORE_CASE)
        return interfaces().filter {
            it["name"] in names || fallback.containsMatchIn(it.getValue("name"))
        }.map { it.getValue("ip") }
    }

    fun usb() = matching(
        if (Build.VERSION.SDK_INT >= 31) NetworkCapabilities.TRANSPORT_USB else null,
        "^(rndis|ncm|usb|ecm|enx)"
    )

    fun bluetooth() = matching(
        NetworkCapabilities.TRANSPORT_BLUETOOTH, "^(bt[-_]?pan|bnep|bluetooth|pan[0-9])"
    )
}

