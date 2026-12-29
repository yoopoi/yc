package dev.syncdesk.sync_everything

import android.app.Dialog
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.Settings
import android.view.Gravity
import android.widget.LinearLayout
import android.widget.TextView
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

@Suppress("DEPRECATION")
class MainActivity : FlutterActivity() {
    private val device by lazy { Device(applicationContext) }
    private val shared by lazy { SharedFiles(applicationContext) }
    private val chatExport by lazy { ChatExport(applicationContext, shared) }
    private val inbox by lazy { SharedInbox(applicationContext, shared) }
    private val thumbnails = ThumbnailRenderer()
    private val pdf = PdfPages { shared.pdfSource(it) }
    private val cad by lazy { CadDrawings(applicationContext, shared, operations) }
    private val clipboard get() = getSystemService(ClipboardManager::class.java)
    private val systemClipboard by lazy { SystemClipboard(this, shared) }
    private val operations = Executors.newSingleThreadExecutor()
    private val transfers = Executors.newSingleThreadExecutor()
    private var picker: Result? = null
    private var capture: ChatCapture? = null
    private var importDir: String? = null
    private var pendingFolder: Pair<File, Boolean>? = null
    private var pendingExport: Triple<String, Boolean, String?>? = null
    private var explanation: Dialog? = null
    private var browser: WebPreviewDialog? = null
    private val bluetooth by lazy { BluetoothLink(this) }
    private val displayMode by lazy { DisplayMode(window) }
    private lateinit var hotSpot: HotspotLink
    private var networkWatch: NetworkWatch? = null
    private var visible = false
    private var lowPower = false
    private var discoveryLock: WifiManager.MulticastLock? = null

    // Some Wi-Fi chipsets filter all multicast until a visible app explicitly
    // requests it. Never keep the lock while backgrounded or saving power.
    private fun updateDiscoveryLock() {
        if (!visible || lowPower) {
            discoveryLock?.let { lock -> runCatching { if (lock.isHeld) lock.release() } }
            discoveryLock = null
        } else if (discoveryLock == null) {
            discoveryLock = runCatching {
                applicationContext.getSystemService(WifiManager::class.java)
                    ?.createMulticastLock("SyncDesk:discovery")?.apply {
                        setReferenceCounted(false)
                        acquire()
                    }
            }.getOrNull()
        }
    }

    // Consume each external share once. Never pass sender-controlled routes,
    // Flutter launch options, ClipData or arbitrary extras to the embedding.
    private fun consumeShare(source: Intent, restored: Boolean = false): Intent {
        if (source.action != Intent.ACTION_SEND && source.action != Intent.ACTION_SEND_MULTIPLE) {
            return source
        }
        if (!restored && source.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0) {
            inbox.receive(source)
        }
        return Intent(this, MainActivity::class.java).setAction(Intent.ACTION_MAIN)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        setIntent(consumeShare(intent, restored = savedInstanceState != null))
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        val launch = consumeShare(intent)
        super.onNewIntent(launch)
        setIntent(launch)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        hotSpot = HotspotLink(this, flutterEngine.dartExecutor.binaryMessenger)
        networkWatch?.close()
        networkWatch = NetworkWatch(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "syncdesk/native")
            .setMethodCallHandler(::handle)
    }

    override fun onStart() {
        super.onStart()
        visible = true
        networkWatch?.setVisible(true)
        updateDiscoveryLock()
        operations.execute { shared.cleanExports() }
        bluetooth.foreground()
    }

    override fun onStop() {
        visible = false
        networkWatch?.setVisible(false)
        updateDiscoveryLock()
        bluetooth.background(::hotSpot.isInitialized && hotSpot.pending)
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        browser?.resumePage()
    }

    override fun onPause() {
        browser?.pausePage()
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) displayMode.restoreAfterFocus()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        bluetooth.permissions(requestCode)
        if (::hotSpot.isInitialized && requestCode == 8164) {
            hotSpot.onPermissionsResult(requestCode, grantResults)
        }
    }

    override fun onDestroy() {
        networkWatch?.close()
        networkWatch = null
        bluetooth.close()
        if (::hotSpot.isInitialized) hotSpot.close()
        explanation?.dismiss()
        browser?.dismiss()
        capture?.cancel()
        picker?.success(null)
        picker = null
        thumbnails.close()
        pdf.close()
        cad.close()
        systemClipboard.close()
        transfers.shutdown()
        operations.shutdown()
        super.onDestroy()
    }

    private fun handle(call: MethodCall, reply: Result) {
        fun arg(key: String) = requireNotNull(call.argument<String>(key))
        try {
            when (call.method) {
                "display" -> {
                    lowPower = call.argument<Boolean>("eink") == true || call.argument<Boolean>("powerSave") == true
                    updateDiscoveryLock()
                    displayMode.update(
                        eink = call.argument<Boolean>("eink") == true,
                        powerSave = call.argument<Boolean>("powerSave") == true,
                    )
                    reply.success(null)
                }
                "btStart", "btVisible", "btConnect", "btSend", "btState", "btStop" ->
                    bluetooth.handle(call, reply)
                "info" -> task(reply) {
                    mapOf(
                        "platform" to "Android", "name" to device.model,
                        "root" to shared.home.path, "chatRoot" to shared.defaultChatRoot.path,
                        "thumbRoot" to File(cacheDir.canonicalFile, "Thumbnails").path,
                        "sharedInboxRoot" to inbox.root.absolutePath,
                        "syncRoot" to File(filesDir.canonicalFile, "FolderSync").path
                    )
                }
                "save" -> task(reply) { device.save(arg("data")) }
                "load" -> task(reply) { device.load() }
                "stats" -> task(reply) { device.stats(shared.checked(arg("root"))) }
                "usb" -> task(reply) { device.usb() }
                "bluetooth" -> task(reply) { device.bluetooth() }
                "bluetoothSettings", "tetherSettings" -> {
                    val action = if (call.method == "bluetoothSettings")
                        Settings.ACTION_BLUETOOTH_SETTINGS else "android.settings.TETHER_SETTINGS"
                    // Some vendors only expose tethering inside Wireless settings.
                    try {
                        startActivity(Intent(action).setPackage("com.android.settings"))
                    } catch (_: Exception) {
                        val fallback = if (call.method == "tetherSettings")
                            Settings.ACTION_WIRELESS_SETTINGS else Settings.ACTION_BLUETOOTH_SETTINGS
                        startActivity(Intent(fallback))
                    }
                    reply.success(null)
                }
                "interfaces" -> task(reply) { device.interfaces() }
                "sharedInbox" -> task(reply) { inbox.snapshot() }
                "clearChatExports" -> task(reply, transfers) { shared.cleanExports(all = true) }
                "pickRoot" -> pick(reply, null)
                "pickContentRoot" -> pick(reply, null, content = true)
                "setContentRoot" -> task(reply) { shared.setContentRoot(arg("path")) }
                "import" -> pick(reply, arg("dir"))
                "captureChat" -> {
                    if (capture != null || picker != null || !visible || !hasWindowFocus()) {
                        return reply.error("busy", "请返回聊天窗口再截图。", null)
                    }
                    capture = ChatCapture(this, shared.captureFolder(arg("dir"))) { count ->
                        capture = null
                        if (count < 0) reply.error("capture", "截图失败，请检查系统权限和可用空间。", null)
                        else reply.success(count)
                    }.also { it.launch() }
                }
                "clipboardRead", "clipboardWrite" -> systemClipboard.handle(call, reply)
                "paste" -> {
                    // Keep local media on disk. Do not route videos through the
                    // size-limited, base64-encoded remote clipboard protocol.
                    val clip = clipboard.primaryClip ?: return reply.success(0)
                    val sources = clipUris(clip).filter { it.scheme == "content" }
                    if (sources.isEmpty()) return reply.success(0)
                    val mime = clip.description.run {
                        (0 until mimeTypeCount).map { getMimeType(it) }
                            .filter { it.startsWith("image/") || it.startsWith("video/") }
                            .singleOrNull()
                    }
                    task(reply, transfers) { shared.ingest(arg("dir"), sources, mime) }
                }
                "copy", "open" -> export(reply, arg("path"), call.method == "copy")
                "chatExport" -> exportChat(
                    reply, arg("path"), arg("action"), call.argument<String>("kind")
                )
                "viewerCache" -> reply.success(cacheDir.canonicalPath)
                "openWebLink", "openHtmlFile" -> openPage(call, reply)
                "pdfOpen", "pdfPage", "pdfClose" -> pdf.handle(call, reply)
                "cadOpen", "cadTile", "cadClose" -> cad.handle(call, reply)
                "photoPreview" -> thumbnails.preview(
                    cacheDir, call.argument<String>("path").orEmpty(),
                    call.argument<Number>("side")?.toInt() ?: 3200,
                    complete = { reply.success(it) }
                )
                "thumbnail" -> thumbnails.request(
                    call.argument<Number>("size")?.toInt() ?: 192,
                    source = { shared.readable(arg("path")) },
                    metadata = call.argument<Boolean>("metadata") == true,
                    complete = { reply.success(it) }
                )
                else -> reply.notImplemented()
            }
        } catch (_: Exception) {
            reply.error("native", "无法完成系统操作，请检查应用权限。", null)
        }
    }

    private fun openPage(call: MethodCall, reply: Result) {
        val local = call.method == "openHtmlFile"
        val value = call.argument<String>(if (local) "path" else "url").orEmpty()
        val dark = call.argument<Boolean>("dark")
        val eink = call.argument<Boolean>("eink") == true
        operations.execute {
            val source = try {
                if (local) WebSource.html(cacheDir, value) else WebSource.web(value)
            } catch (_: Exception) {
                null
            }
            runOnUiThread {
                if (source == null) {
                    val message = if (local) "无法读取 HTML 临时文件，文件上限为 64 MiB。"
                        else "只允许打开不含账号密码的 HTTP 或 HTTPS 网页。"
                    return@runOnUiThread reply.error("web", message, null)
                }
                if (!visible || !hasWindowFocus() || isFinishing || isDestroyed || browser != null) {
                    return@runOnUiThread reply.error("web", "请在应用前台打开网页。", null)
                }
                try {
                    // A dialog keeps Flutter and active transfers in the foreground.
                    val dialog = WebPreviewDialog(this, source, dark, eink)
                    dialog.show()
                    browser = dialog
                    dialog.setOnDismissListener {
                        if (browser === dialog) browser = null
                        // Flutter may delete the staged HTML as soon as we reply.
                        if (local) reply.success(true)
                    }
                    if (!local) reply.success(true)
                } catch (_: Exception) {
                    reply.error("web", "无法启动网页预览，请检查系统 WebView。", null)
                }
            }
        }
    }

    private fun task(reply: Result, executor: ExecutorService = operations, job: () -> Any?) {
        executor.execute {
            try {
                reply.success(job())
            } catch (_: Exception) {
                reply.error("native", "操作失败，请检查访问权限、目录和剩余空间。", null)
            }
        }
    }

    private fun exportChat(reply: Result, path: String, action: String, kind: String?) {
        if (action == "share") return export(reply, path, false, true, kind)
        require(action == "album" || action == "downloads")
        val album = action == "album"
        if (Build.VERSION.SDK_INT >= 29) {
            task(reply, transfers) { chatExport.save(path, album, kind) }
            return
        }
        // Old releases need user-selected storage. No blanket write grant.
        if (picker != null) return reply.error("busy", "已有文件选择窗口。", null)
        picker = reply
        pendingExport = Triple(path, album, kind)
        try {
            val file = File(path)
            startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = chatExport.mime(file, kind)
                putExtra(Intent.EXTRA_TITLE, file.name)
            }, SAVE_CHAT)
        } catch (_: Exception) {
            finishPicker { it.error("file", "无法打开系统保存窗口。", null) }
        }
    }

    private fun export(
        reply: Result, path: String, copying: Boolean, sharing: Boolean = false, kind: String? = null
    ) {
        transfers.execute {
            val uri = try {
                if (sharing) chatExport.attachment(path)
                shared.export(path)
            } catch (_: Exception) {
                reply.error("file", "无法读取文件或创建共享副本，请检查剩余空间。", null)
                return@execute
            }
            runOnUiThread {
                try {
                    check(!isFinishing && !isDestroyed && hasWindowFocus())
                    val clip = ClipData.newUri(contentResolver, File(path).name, uri)
                    if (copying) {
                        clipboard.setPrimaryClip(clip)
                    } else if (sharing) {
                        val send = Intent(Intent.ACTION_SEND).apply {
                            type = chatExport.mime(File(path), kind)
                            putExtra(Intent.EXTRA_STREAM, uri)
                            clipData = clip
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivity(Intent.createChooser(send, "分享文件").apply {
                            putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, arrayOf(componentName))
                        })
                    } else {
                        startActivity(Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, contentResolver.getType(uri) ?: "application/octet-stream")
                            clipData = clip
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        })
                    }
                    reply.success(if (sharing) File(path).name else null)
                } catch (_: Exception) {
                    reply.error("external", "无法处理文件，请检查是否有支持此格式的应用。", null)
                }
            }
        }
    }

    private fun clipUris(clip: ClipData?) = if (clip == null) emptyList()
        else (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }

    private fun pick(reply: Result, dir: String?, content: Boolean = false) {
        if (picker != null) return reply.error("busy", "已有文件选择窗口。", null)
        val intent = if (dir == null) Intent(Intent.ACTION_OPEN_DOCUMENT_TREE) else
            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                type = "*/*"
            }
        picker = reply
        importDir = dir
        try {
            startActivityForResult(intent, when {
                content -> CONTENT_FOLDER
                dir == null -> FOLDER
                else -> IMPORT
            })
        } catch (_: Exception) {
            finishPicker { it.error("picker", "无法打开系统文件选择器。", null) }
        }
    }

    private fun finishPicker(send: (Result) -> Unit) {
        val reply = picker ?: return
        picker = null
        importDir = null
        pendingFolder = null
        pendingExport = null
        send(reply)
    }

    private fun finishFolder(folder: File, content: Boolean) {
        finishPicker { reply ->
            task(reply) {
                if (content) shared.contentFolder(folder) else shared.select(folder)
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == ChatCapture.REQUEST) {
            capture?.onPermission(resultCode, data)
            return
        }
        bluetooth.activityResult(requestCode, resultCode)
        if (picker == null) return
        try {
            when (requestCode) {
                SAVE_CHAT -> {
                    val (path, album, kind) = requireNotNull(pendingExport)
                    val uri = data?.data
                    finishPicker { reply ->
                        if (resultCode != RESULT_OK || uri == null) reply.success(null)
                        else task(reply, transfers) { chatExport.save(path, album, kind, uri) }
                    }
                }
                IMPORT -> {
                    val dir = requireNotNull(importDir)
                    val uris = if (resultCode == RESULT_OK) clipUris(data?.clipData) +
                        listOfNotNull(data?.data) else emptyList()
                    finishPicker { reply -> task(reply, transfers) { shared.ingest(dir, uris) } }
                }
                FOLDER, CONTENT_FOLDER -> {
                    val uri = data?.data
                    if (resultCode != RESULT_OK || uri == null) {
                        finishPicker { it.success(null) }
                        return
                    }
                    val folder = shared.localFolder(uri)
                    val content = requestCode == CONTENT_FOLDER
                    if (Build.VERSION.SDK_INT >= 30 && !Environment.isExternalStorageManager()) {
                        pendingFolder = folder to content
                        explainPermission(content)
                    } else {
                        finishFolder(folder, content)
                    }
                }
                STORAGE -> {
                    val (folder, content) = requireNotNull(pendingFolder)
                    if (Build.VERSION.SDK_INT >= 30 && Environment.isExternalStorageManager()) {
                        finishFolder(folder, content)
                    } else {
                        finishPicker { it.success(null) }
                    }
                }
            }
        } catch (_: Exception) {
            finishPicker { it.error("folder", "请选择本机存储中的普通子目录，或将文件导入默认目录。", null) }
        }
    }

    private fun explainPermission(content: Boolean) {
        explanation = consent(
            "使用所选目录",
            if (content) "将聊天内容保存到所选目录需要系统的“所有文件访问权限”。该权限允许应用访问其他公共目录。选择存储位置不会更改共享目录，也可取消并保留原位置。"
            else "直接管理这个目录需要系统的“所有文件访问权限”。该权限允许应用访问其他公共目录。硬传 仅共享你选择的目录。也可取消后将文件导入默认目录。",
            "前往系统设置"
        ) { accept ->
            explanation = null
            if (accept) {
                try {
                    startActivityForResult(Intent(
                        Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                        Uri.parse("package:$packageName")
                    ), STORAGE)
                } catch (_: Exception) {
                    finishPicker { it.error("permission", "请在系统设置中检查所有文件访问权限。", null) }
                }
            } else {
                finishPicker { it.success(null) }
            }
        }
    }

    internal fun consent(
        title: String, body: String, button: String, answer: (Boolean) -> Unit
    ): Dialog {
        val dialog = Dialog(this)
        val density = resources.displayMetrics.density
        fun dp(value: Int) = (value * density).toInt()
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(20), dp(20), dp(12))
            setBackgroundColor(Color.WHITE)
        }
        fun line(label: String, heading: Boolean = false, press: (() -> Unit)? = null) {
            panel.addView(TextView(this).apply {
                text = label
                textSize = if (heading) 19f else 16f
                setTextColor(Color.parseColor(if (press != null) "#176BEB" else "#15243A"))
                setPadding(dp(4), dp(6), dp(4), dp(6))
                if (press != null) {
                    gravity = Gravity.CENTER
                    minHeight = dp(48)
                    isFocusable = true
                    background = GradientDrawable().apply {
                        setColor(Color.parseColor("#ECF4FF"))
                        cornerRadius = dp(8).toFloat()
                    }
                    setOnClickListener { dialog.dismiss(); press() }
                }
            }, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(6) })
        }
        line(title, heading = true)
        line(body)
        line(button) { answer(true) }
        line("取消") { answer(false) }
        dialog.setContentView(android.widget.ScrollView(this).apply { addView(panel) })
        dialog.setOnCancelListener { answer(false) }
        dialog.show()
        return dialog
    }

    private companion object {
        const val FOLDER = 4531
        const val IMPORT = 4532
        const val STORAGE = 4533
        const val SAVE_CHAT = 4534
        const val CONTENT_FOLDER = 4535
    }
}

