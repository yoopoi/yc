package dev.syncdesk.sync_everything

import java.io.File
import java.net.IDN
import java.net.URI
import java.util.UUID

/** Never pass an arbitrary intent, filesystem URL or custom scheme to WebView. */
internal class WebSource private constructor(val uri: URI, val file: File? = null) {
    val url: String = uri.toASCIIString()

    companion object {
        private const val MAX_HTML = 64L * 1024 * 1024
        private val controls = Regex("""[\s\p{Cc}\\\u202a-\u202e\u2066-\u2069]|%(?:0[\da-f]|1[\da-f]|7f)""", RegexOption.IGNORE_CASE)

        fun web(value: String): WebSource? {
            if (value.length !in 1..8192 || controls.containsMatchIn(value)) return null
            return try {
                val parsed = URI(value)
                val scheme = parsed.scheme?.lowercase()
                if (scheme != "https" && scheme != "http") return null
                val authority = parsed.rawAuthority ?: return null
                if (authority.isEmpty() || '@' in authority || '%' in authority ||
                    authority.endsWith(':') || parsed.rawUserInfo != null) return null
                // Canonical ASCII also makes the exact origin visible for international domains.
                val ascii = if (authority.startsWith('[')) authority else {
                    val name = authority.substringBefore(':')
                    val host = IDN.toASCII(name, IDN.USE_STD3_ASCII_RULES)
                    if (host.isBlank() || host.removeSuffix(".").length > 253) return null
                    host.lowercase() + authority.removePrefix(name)
                }
                val suffix = value.substring(scheme.length + 3 + authority.length)
                val uri = URI("$scheme://$ascii$suffix").parseServerAuthority()
                if (uri.host.isNullOrEmpty() || uri.rawUserInfo != null ||
                    (uri.port != -1 && uri.port !in 1..65535)) return null
                WebSource(uri)
            } catch (_: Exception) {
                null
            }
        }

        // Only Flutter's single staged document may be read. Give every opening
        // its own non-resolving origin, never file:// or a persistent shared site.
        fun html(cache: File, path: String): WebSource? {
            val root = File(cache.canonicalFile, "hardhtml")
            val file = File(path)
            if (!file.isAbsolute || file.name != "index.html" ||
                file.parentFile?.parentFile != root || file.canonicalPath != path ||
                !file.isFile || file.length() !in 1..MAX_HTML) return null
            return WebSource(URI("https://${UUID.randomUUID()}.invalid/index.html"), file)
        }
    }
}
