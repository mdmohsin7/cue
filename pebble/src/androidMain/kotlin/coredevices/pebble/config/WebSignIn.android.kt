package coredevices.pebble.config

import PlatformUiContext
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.view.MenuItem
import android.view.KeyEvent
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toolbar
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.webkit.ProfileStore
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume

// Android WebViews share one process-global cookie jar, so the sign-in runs in a dedicated WebView
// profile with its own jar instead. Without multi-profile support the feature is disabled upstream
// ([webSignInSupported]), so performWebSignIn is never reached on a device that can't isolate it.
private val mutex = Mutex()

internal actual fun webSignInSupported(): Boolean =
    WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)

private const val PROFILE = "web-sign-in"

internal actual suspend fun performWebSignIn(
    uiContext: PlatformUiContext,
    request: WebSignInRequest,
): Map<String, String>? = mutex.withLock {
    withContext(Dispatchers.Main) { capture(uiContext.activity, request) }
}

private suspend fun capture(activity: Activity, request: WebSignInRequest): Map<String, String>? =
    suspendCancellableCoroutine { cont ->
        var completed = false
        lateinit var view: WebSignInView
        val dark = activity.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        val dialog = Dialog(activity, if (dark) android.R.style.Theme_Material_NoActionBar else android.R.style.Theme_Material_Light_NoActionBar)

        fun finish(value: Map<String, String>?) {
            if (completed) return
            completed = true
            dialog.setOnCancelListener(null)
            dialog.dismiss()
            view.dispose()
            if (cont.isActive) cont.resume(value)
        }

        view = WebSignInView(activity, request, dark, onCaptured = { finish(it) }, onCancelled = { finish(null) })
        dialog.setContentView(view.rootView)
        dialog.setOnCancelListener { finish(null) }
        dialog.window?.let { window ->
            WindowCompat.setDecorFitsSystemWindows(window, false)
            WindowCompat.getInsetsController(window, view.rootView).apply {
                isAppearanceLightStatusBars = !dark
                isAppearanceLightNavigationBars = !dark
            }
        }
        dialog.show()
        view.load()
        cont.invokeOnCancellation { activity.runOnUiThread { finish(null) } }
    }

private class WebSignInView(
    private val activity: Activity,
    private val request: WebSignInRequest,
    private val dark: Boolean,
    private val onCaptured: (Map<String, String>) -> Unit,
    private val onCancelled: () -> Unit,
) {
    private val profile = ProfileStore.getInstance().getOrCreateProfile(PROFILE)
    private val cookies = profile.cookieManager
    private val handler = Handler(Looper.getMainLooper())
    private var finished = false
    private val poll = object : Runnable {
        override fun run() {
            if (!finished && !check()) handler.postDelayed(this, POLL_INTERVAL_MS)
        }
    }
    private val pages = mutableListOf<WebView>()
    private val surface = if (dark) Color.rgb(25, 27, 24) else Color.rgb(249, 248, 244)
    private val toolbar = Toolbar(android.view.ContextThemeWrapper(activity, if (dark) android.R.style.Theme_Material else android.R.style.Theme_Material_Light)).apply {
        title = "Plugin sign-in"
        subtitle = request.domain
        setTitleTextColor(if (dark) Color.WHITE else Color.BLACK)
        setSubtitleTextColor(if (dark) Color.LTGRAY else Color.DKGRAY)
        setBackgroundColor(surface)
        menu.add("Close").setShowAsAction(MenuItem.SHOW_AS_ACTION_ALWAYS)
        setOnMenuItemClickListener { cancel(); true }
    }
    private val pageContainer = FrameLayout(activity)
    private val webView: WebView = createWebView().also {
        pages.add(it)
        pageContainer.addView(it, FrameLayout.LayoutParams(-1, -1))
    }
    val rootView = createRootView()

    @SuppressLint("SetJavaScriptEnabled")
    private fun createWebView(): WebView = WebView(activity).apply {
        WebViewCompat.setProfile(this, PROFILE)
        cookies.setAcceptCookie(true)
        cookies.setAcceptThirdPartyCookies(this, true)
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.databaseEnabled = true
        settings.setSupportMultipleWindows(true)
        webChromeClient = object : WebChromeClient() {
            override fun onCreateWindow(
                view: WebView?,
                isDialog: Boolean,
                isUserGesture: Boolean,
                resultMsg: Message?,
            ): Boolean {
                if (finished) return false
                val transport = resultMsg?.obj as? WebView.WebViewTransport ?: return false
                val popup = createWebView()
                pages.add(popup)
                pageContainer.addView(popup, FrameLayout.LayoutParams(-1, -1))
                transport.webView = popup
                resultMsg.sendToTarget()
                return true
            }

            override fun onCloseWindow(window: WebView?) {
                handler.post {
                    if (window != null && window != webView && pages.remove(window)) {
                        pageContainer.removeView(window)
                        window.destroy()
                        updateOrigin(pages.lastOrNull()?.url)
                    }
                }
            }
        }
        webViewClient = object : WebViewClient() {
            override fun onPageStarted(view: WebView?, url: String?, favicon: Bitmap?) {
                super.onPageStarted(view, url, favicon)
                if (view === pages.lastOrNull()) updateOrigin(url)
            }
            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                // Run on the handler, not this callback stack: a hit tears the WebView down,
                // and destroying it from inside its own client callback crashes.
                handler.post { check() }
            }
        }
    }

    private fun updateOrigin(url: String?) {
        toolbar.subtitle = url?.let(Uri::parse)?.host.orEmpty()
    }

    private fun createRootView(): LinearLayout {
        return LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(surface)
            isFocusableInTouchMode = true
            ViewCompat.setOnApplyWindowInsetsListener(this) { view, insets ->
                val safe = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout() or WindowInsetsCompat.Type.ime())
                view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
                insets
            }
            addView(toolbar, LinearLayout.LayoutParams(-1, (56 * resources.displayMetrics.density).toInt()))
            addView(pageContainer, LinearLayout.LayoutParams(-1, 0, 1f))
            setOnKeyListener { _, keyCode, event ->
                if (keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                    val current = pages.lastOrNull() ?: webView
                    when {
                        current.canGoBack() -> current.goBack()
                        current != webView -> {
                            pages.remove(current)
                            pageContainer.removeView(current)
                            current.destroy()
                            updateOrigin(pages.lastOrNull()?.url)
                        }
                        else -> cancel()
                    }
                    true
                } else false
            }
        }
    }

    fun load() {
        rootView.requestFocus()
        // removeAllCookies is async; load only once it's done, or the wipe can race the page's
        // own Set-Cookie and delete the sign-in cookies we're waiting for.
        cookies.removeAllCookies {
            if (finished) return@removeAllCookies
            cookies.flush()
            profile.webStorage.deleteAllData()
            webView.loadUrl(request.url)
            handler.postDelayed(poll, POLL_INTERVAL_MS)
        }
    }

    private fun check(): Boolean {
        if (finished) return true
        val jar = parseCookies(cookies.getCookie("https://${request.domain}/"))
        if (request.cookies.all { it in jar }) {
            finished = true
            onCaptured(request.cookies.associateWith { jar.getValue(it) })
            return true
        }
        return false
    }

    private fun cancel() {
        if (finished) return
        finished = true
        onCancelled()
    }

    fun dispose() {
        finished = true
        handler.removeCallbacks(poll)
        cookies.removeAllCookies(null)
        cookies.flush()
        profile.webStorage.deleteAllData()
        pages.forEach { page ->
            page.stopLoading()
            page.loadUrl("about:blank")
            pageContainer.removeView(page)
            page.destroy()
        }
        pages.clear()
    }

    private fun parseCookies(header: String?): Map<String, String> =
        header.orEmpty().split(";").mapNotNull {
            val eq = it.indexOf('=')
            if (eq <= 0) null else it.substring(0, eq).trim() to it.substring(eq + 1).trim()
        }.toMap()

    private companion object {
        const val POLL_INTERVAL_MS = 500L
    }
}
