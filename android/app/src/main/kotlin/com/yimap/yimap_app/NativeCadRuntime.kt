// The JNI exports in libyimap_cad_jni.so require this exact class and package.
package com.yimap.yimap_app

import android.content.Context
import org.json.JSONObject
import java.io.DataInputStream
import java.io.File
import java.util.zip.ZipInputStream

/** Read-only subset of the YiMap model-space viewer. All calls use one worker. */
internal object NativeCadRuntime {
    private var ready = false

    fun start(context: Context) {
        if (ready) return
        val libraries = context.applicationInfo.nativeLibraryDir
        // An emulator can advertise ARM translation while the installed process
        // uses x86_64. Only the current ABI's extracted libraries are usable.
        val bridge = File(libraries, "libyimap_cad_jni.so")
        if (!bridge.isFile) {
            throw UnsatisfiedLinkError("CAD runtime unavailable for installed ABI")
        }
        // Read ELF e_machine from the installed bridge. The Mono framework
        // assemblies differ even between two 64-bit architectures.
        val header = ByteArray(20)
        DataInputStream(bridge.inputStream()).use { it.readFully(header) }
        val origin = when (header[18].toInt() and 255) {
            183 -> "yimap-cad"       // EM_AARCH64
            62 -> "yimap-cad-x64"    // EM_X86_64
            else -> throw UnsatisfiedLinkError("Unsupported CAD ABI")
        }
        val directory = extract(context, origin)
        // Its JNI_OnLoad needs the application class loader for the Java provider.
        System.loadLibrary("System.Security.Cryptography.Native.Android")
        System.loadLibrary("yimap_cad_jni")
        initialize(directory.path, libraries)
        execute(JSONObject().put("command", "configure").put("projDataPath", directory.path).toString())
        ready = true
    }

    // Construct the request here. The Flutter channel cannot send engine
    // commands, write a .modelcad next to a user's file, or select a map.
    fun openDrawing(file: File): JSONObject {
        check(ready)
        val request = JSONObject()
            .put("command", "openReviewDrawing")
            .put("name", file.name)
            .put("path", file.path)
        return JSONObject(execute(request.toString()))
    }

    fun render(id: String, x: Int, y: Int, level: Int): ByteArray {
        check(ready)
        return tile(id, x, y, level)
    }

    fun closeDrawing(id: String) {
        check(ready)
        execute(JSONObject().put("command", "close").put("documentId", id).toString())
    }

    private fun extract(context: Context, origin: String): File {
        val revision = context.assets.open("$origin/revision").bufferedReader().use { it.readLine() }
        require(revision != null && revision.matches(Regex("[a-f0-9]{64}")))
        val root = File(context.codeCacheDir, "syncdesk-cad-runtime")
        check(root.isDirectory || root.mkdirs())
        val target = File(root, revision)
        val required = listOf("System.Private.CoreLib.dll", "YiMap.NativeCad.dll",
            "ACadSharp.dll", "SkiaSharp.dll", "NetTopologySuite.dll", "proj.db")
        fun complete(dir: File) = required.all { File(dir, it).length() > 0 }
        if (complete(target)) return target
        val staging = File(root, "$revision.tmp")
        val validEntry = Regex("""[A-Za-z0-9_.-]+\.dll|proj\.(db|ini)""")
        staging.deleteRecursively()
        check(staging.mkdir())
        try {
            ZipInputStream(context.assets.open("$origin/runtime.zip").buffered()).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    check(!entry.isDirectory && validEntry.matches(entry.name))
                    File(staging, entry.name).outputStream().buffered().use { zip.copyTo(it) }
                    zip.closeEntry()
                }
            }
            check(complete(staging))
            if (target.exists()) check(target.deleteRecursively())
            check(staging.renameTo(target))
        } finally {
            staging.deleteRecursively()
        }
        return target
    }

    // The existing binary resolves this callback even for read-only previews.
    @Suppress("UNUSED_PARAMETER", "unused")
    @JvmStatic private fun onNativeProgress(phase: String, current: Int, total: Int) = Unit
    @JvmStatic private external fun initialize(assemblyDir: String, libraryDir: String)
    @JvmStatic private external fun execute(request: String): String
    @JvmStatic private external fun tile(documentId: String, x: Int, y: Int, level: Int): ByteArray
}
