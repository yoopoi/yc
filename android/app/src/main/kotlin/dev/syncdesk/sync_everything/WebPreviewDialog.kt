package dev.syncdesk.sync_everything

import android.annotation.SuppressLint
import android.app.Dialog
import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.net.http.SslError
import android.os.Build
import android.os.Bundle
import android.security.NetworkSecurityPolicy
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.view.Window
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.PermissionRequest
import android.webkit.RenderProcessGoneDetail
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import java.io.ByteArrayInputStream
import java.io.FileInputStream
import kotlin.math.roundToInt

/** One disposable WebView per opening. No JavaScript interfaces or external intents. */
@Suppress("DEPRECATION")
internal class WebPreviewDialog(
    host: Context, private val initial: WebSource, dark: Boolean?, private val eink: Boolean
) : Dialog(host, if (isDark(host, dark, eink)) android.R.style.Theme_Black_NoTitleBar
             else android.R.style.Theme_Light_NoTitleBar) {
    private val local = initial.file != null
    private val night = isDark(host, dark, eink)
    private val paper = if (night) 0xff101722.toInt() else Color.WHITE
    private val ink = when { eink -> Color.BLACK; night -> 0xffecf3ff.toInt(); else -> 0xff15243a.toInt() }
    private val blue = when { eink -> ink; night -> 0xff85baff.toInt(); else -> 0xff155fd4.toInt() }
    private val pale = when { eink -> paper; night -> 0xff1b2c45.toInt(); else -> 0xffedf4ff.toInt() }
    private val domain = TextView(context)
    private val caption = TextView(context)
    private val bar = View(context)
    private val body = FrameLayout(context)
    private var page: WebView? = null
    private var current = initial
    private var failure: View? = null

    private fun dp(value: Int) = (value * context.resources.displayMetrics.density).roundToInt()

    private fun action(label: String, click: () -> Unit) = TextView(context).apply {
        text = label
        textSize = 15f
        setTextColor(blue)
        setTypeface(typeface, Typeface.BOLD)
        isFocusable = true
        gravity = Gravity.CENTER
        minHeight = dp(48)
        setPadding(dp(16), 0, dp(16), 0)
        setOnClickListener { click() }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val win = requireNotNull(window)
        win.requestFeature(Window.FEATURE_NO_TITLE)
        win.setBackgroundDrawable(ColorDrawable(paper))
        win.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        WindowCompat.setDecorFitsSystemWindows(win, false)
        WindowCompat.getInsetsController(win, win.decorView).apply {
            isAppearanceLightStatusBars = !night
            isAppearanceLightNavigationBars = !night
        }
        if (Build.VERSION.SDK_INT < 35) {
            win.statusBarColor = paper
            win.navigationBarColor = if (Build.VERSION.SDK_INT >= 26) paper else Color.BLACK
        }
        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(paper)
        }
        ViewCompat.setOnApplyWindowInsetsListener(root) { view, insets ->
            val safe = insets.getInsets(WindowInsetsCompat.Type.systemBars() or
                WindowInsetsCompat.Type.displayCutout() or WindowInsetsCompat.Type.ime())
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            WindowInsetsCompat.CONSUMED
        }
        val title = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            addView(domain.apply {
                textSize = 15f
                setTextColor(ink)
                gravity = Gravity.CENTER
                setTypeface(typeface, Typeface.BOLD)
                setSingleLine()
                ellipsize = TextUtils.TruncateAt.MIDDLE
            }, -1, -2)
            addView(caption.apply {
                textSize = 11f
                setTextColor(blue)
                gravity = Gravity.CENTER
            }, -1, -2)
        }
        root.addView(LinearLayout(context).apply {
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(58)
            addView(action("返回") { back() })
            addView(title, LinearLayout.LayoutParams(0, -2, 1f))
            addView(action("关闭") { dismiss() })
        }, -1, -2)
        root.addView(FrameLayout(context).apply {
            setBackgroundColor(if (eink) ink else pale)
            addView(bar.apply { setBackgroundColor(blue); pivotX = 0f }, -1, -1)
        }, -1, dp(if (eink) 1 else 2))
        root.addView(body, LinearLayout.LayoutParams(-1, 0, 1f))
        setContentView(root)
        win.setLayout(-1, -1)
        open(initial)
    }

    private fun showOrigin(source: WebSource) {
        current = source
        domain.text = if (local) "HTML 文档" else source.uri.rawAuthority
        caption.text = if (local) "硬传 · 离线预览" else "硬传 · ${source.uri.scheme.uppercase()}"
    }

    private fun open(source: WebSource) {
        clearError()
        showOrigin(source)
        val browser = page ?: createPage()
        if (!local && source.uri.scheme == "http" &&
            !NetworkSecurityPolicy.getInstance().isCleartextTrafficPermitted(source.uri.host)) {
            showError("此链接使用未加密的 HTTP，系统已限制访问。", upgrade = true)
            return
        }
        browser.loadUrl(source.url)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun createPage() = WebView(context).also { browser ->
        page = browser
        browser.setBackgroundColor(paper)
        browser.isSaveEnabled = false
        browser.settings.apply {
            allowContentAccess = false
            allowFileAccess = false
            allowFileAccessFromFileURLs = false
            allowUniversalAccessFromFileURLs = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            blockNetworkLoads = local
            if (local) cacheMode = WebSettings.LOAD_NO_CACHE
            javaScriptEnabled = true
            domStorageEnabled = !local
            javaScriptCanOpenWindowsAutomatically = false
            setSupportMultipleWindows(true) // No onCreateWindow handler. Popups are refused.
            setGeolocationEnabled(false)
            mediaPlaybackRequiresUserGesture = true
            builtInZoomControls = true
            displayZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = true
            if (Build.VERSION.SDK_INT >= 26) safeBrowsingEnabled = true
            if (Build.VERSION.SDK_INT >= 33) isAlgorithmicDarkeningAllowed = night
        }
        CookieManager.getInstance().setAcceptThirdPartyCookies(browser, false)
        browser.webViewClient = Client()
        browser.webChromeClient = object : WebChromeClient() {
            override fun onPermissionRequest(request: PermissionRequest) = request.deny()
            override fun onProgressChanged(view: WebView, progress: Int) {
                if (view !== page) return
                bar.scaleX = progress / 100f
                bar.visibility = if (failure == null && progress < 100) View.VISIBLE else View.INVISIBLE
            }
        }
        browser.setDownloadListener { _, _, _, _, _ ->
            Toast.makeText(context, "网页预览不允许下载文件", Toast.LENGTH_SHORT).show()
        }
        body.addView(browser, 0, FrameLayout.LayoutParams(-1, -1))
    }

    private inner class Client : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            val blocked = local || WebSource.web(request.url.toString()) == null
            if (blocked && request.isForMainFrame) {
                Toast.makeText(context, "已阻止打开此链接", Toast.LENGTH_SHORT).show()
            }
            return blocked
        }

        // This callback runs off the main thread. Never use a file URL or put a
        // whole document into a Java or JavaScript string.
        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            val url = request.url.toString()
            if (!request.isForMainFrame && request.url.scheme == "data") return null
            if (!local) return if (WebSource.web(url) != null) null else denied()
            if (!request.isForMainFrame || url != initial.url || request.method != "GET") return denied()
            return try {
                val file = initial.file!!
                if (file.canonicalFile != file || file.length() !in 1..64L * 1024 * 1024) return denied()
                WebResourceResponse("text/html", "UTF-8", 200, "OK", HEADERS, FileInputStream(file))
            } catch (_: Exception) {
                denied()
            }
        }

        override fun onPageStarted(view: WebView, url: String, icon: Bitmap?) {
            if (view !== page) return
            val source = if (local) initial.takeIf { url == it.url } else WebSource.web(url)
            if (source == null) {
                view.stopLoading()
                showError("已阻止不受支持的网页跳转。")
                return
            }
            clearError()
            showOrigin(source)
        }

        override fun onReceivedSslError(view: WebView, handler: SslErrorHandler, error: SslError) {
            handler.cancel()
            if (view === page && error.url == view.url) showError("此网站的安全证书无法验证。")
        }

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (view !== page || !request.isForMainFrame) return
            val source = if (local) null else WebSource.web(request.url.toString())
            if (source != null) showOrigin(source)
            when {
                local -> showError("无法读取文档，请重新打开文件。")
                error.errorCode == ERROR_FAILED_SSL_HANDSHAKE -> showError("无法建立安全连接，请检查网站证书。")
                source?.uri?.scheme == "http" -> showError("无法访问这个 HTTP 链接。", upgrade = true)
                else -> showError("请检查网络连接或网址后重试。")
            }
        }

        override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: WebResourceResponse) {
            if (view !== page || !request.isForMainFrame) return
            showError(if (local) "无法读取此文档。" else "网站返回错误 ${response.statusCode}。")
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (view === page) {
                destroyPage(crashed = true)
                showError("网页进程已停止，请重试。")
            }
            return true
        }
    }

    private fun clearError() {
        failure?.let(body::removeView)
        failure = null
        page?.visibility = View.VISIBLE
    }

    private fun showError(message: String, upgrade: Boolean = false) {
        clearError()
        page?.visibility = View.INVISIBLE
        bar.visibility = View.INVISIBLE
        val panel = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(dp(24), dp(12), dp(24), dp(12))
            addView(TextView(context).apply {
                text = if (local) "文档未能打开" else "网页未能加载"
                setTextColor(ink)
                textSize = 20f
                setTypeface(typeface, Typeface.BOLD)
            })
            addView(TextView(context).apply {
                text = message
                gravity = Gravity.CENTER
                setTextColor(ink)
                textSize = 15f
                setPadding(0, dp(12), 0, dp(20))
            })
            if (upgrade) addView(action("改用 HTTPS") {
                WebSource.web(current.url.replaceFirst("http://", "https://"))?.let(::open)
            })
            addView(action("重新加载") { open(current) }.apply {
                background = GradientDrawable().apply {
                    setColor(pale)
                    if (eink) setStroke(dp(1), ink)
                    cornerRadius = dp(8).toFloat()
                }
            })
        }
        failure = panel
        body.addView(panel, -1, -1)
    }

    private fun back() {
        val view = page
        if (!local && view != null && view.canGoBack()) view.goBack() else dismiss()
    }

    override fun onBackPressed() = back()
    fun pausePage() = page?.onPause()
    fun resumePage() = page?.onResume()

    private fun destroyPage(crashed: Boolean = false) {
        val view = page ?: return
        page = null
        body.removeView(view)
        if (!crashed) view.stopLoading()
        view.destroy()
    }

    override fun onStop() {
        destroyPage()
        super.onStop()
    }

    private companion object {
        fun isDark(context: Context, dark: Boolean?, eink: Boolean) = !eink && (dark ?:
            (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES))

        fun denied() = WebResourceResponse("text/plain", "UTF-8", 403, "Forbidden",
            emptyMap(), ByteArrayInputStream(ByteArray(0)))

        // Opaque origin even when inline scripts run. No frames, form submission,
        // service workers, network requests or persistent origin privileges.
        val HEADERS = mapOf(
            "Content-Security-Policy" to ("sandbox allow-scripts; default-src 'none'; " +
                "script-src 'unsafe-inline' data:; style-src 'unsafe-inline' data:; " +
                "img-src data: blob:; font-src data:; media-src data: blob:; " +
                "form-action 'none'; base-uri 'none'; frame-ancestors 'none'; worker-src 'none'"),
            "X-DNS-Prefetch-Control" to "off", "X-Content-Type-Options" to "nosniff",
            "Referrer-Policy" to "no-referrer", "Cache-Control" to "no-store"
        )
    }
}
