package app.alkyo.webreader

import android.app.Dialog
import android.content.Intent
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.ViewGroup
import android.webkit.ConsoleMessage
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray

private const val TAG = "WebVoxWV"

class MainActivity : AudioServiceActivity() {
    private val channelName = "app.alkyo.webreader/system"
    private val mainHandler = Handler(Looper.getMainLooper())

    private val mobileUserAgent =
        "Mozilla/5.0 (Linux; Android 10; K) " +
            "AppleWebKit/537.36 (KHTML, like Gecko) " +
            "Chrome/150.0.0.0 Mobile Safari/537.36"

    private val baseRenderHeaders = mapOf(
        // Natural mobile browser headers
        "Accept" to "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
        "Accept-Language" to "en-US,en;q=0.9",
        "Sec-Fetch-Dest" to "document",
        "Sec-Fetch-Mode" to "navigate",
        "Sec-Fetch-Site" to "none",
        "Sec-Fetch-User" to "?1",
        "Cache-Control" to "max-age=0",
        "Upgrade-Insecure-Requests" to "1",
        // Cookie/credential acceptance headers
        "DNT" to "0",  // Do Not Track: 0=allow tracking, 1=do not track, null=unset
        "Priority" to "u=4",  // Resource priority (u=urgent)
        "TE" to "trailers"  // Transfer encoding
    )

    /** Single persistent WebView — reused across all fetchWithWebView calls. */
    private var persistentWebView: WebView? = null

    /**
     * A hidden, window-attached container that hosts the persistent WebView
     * between requests. A WebView that is never attached to a window (or is
     * parentless) can fail DNS/network lookups on some Android builds even
     * though loadUrl() appears to start — Chrome works because it is a full
     * browser process. Keeping the WebView inside this off-screen container
     * gives it a valid window token and proper network context.
     */
    private var hiddenContainer: FrameLayout? = null

    private fun ensureHiddenContainer(): FrameLayout {
        return hiddenContainer ?: FrameLayout(this).also { container ->
            container.visibility = ViewGroup.GONE
            // Off-screen but still attached to the window (1x1 px, top-left).
            val params = FrameLayout.LayoutParams(1, 1, Gravity.TOP or Gravity.START)
            addContentView(container, params)
            hiddenContainer = container
            Log.d(TAG, "Hidden WebView container created & attached to window")
        }
    }

    /** Attaches a WebChromeClient that logs all console output (incl. CF). */
    private fun attachLoggingClient(webView: WebView) {
        webView.webChromeClient = object : WebChromeClient() {
            override fun onConsoleMessage(message: ConsoleMessage?): Boolean {
                if (message == null) return false
                val src = message.sourceId()?.let { " (${it.split('/').last()}:${message.lineNumber()})" } ?: ""
                when (message.messageLevel()) {
                    ConsoleMessage.MessageLevel.ERROR ->
                        Log.e(TAG, "[console.error]$src ${message.message()}")
                    ConsoleMessage.MessageLevel.WARNING ->
                        Log.w(TAG, "[console.warn]$src ${message.message()}")
                    else -> Log.d(TAG, "[console]$src ${message.message()}")
                }
                return true
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "openTtsSettings" -> {
                        try {
                            val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                            intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
                            // Try TTS-specific settings first, fall back to accessibility
                            val ttsIntent = Intent("com.android.settings.TTS_SETTINGS")
                            ttsIntent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
                            val resolveInfo = packageManager.resolveActivity(ttsIntent, 0)
                            if (resolveInfo != null) {
                                startActivity(ttsIntent)
                            } else {
                                startActivity(intent)
                            }
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("UNAVAILABLE", e.message, null)
                        }
                    }
                    "renderUrlToHtml" -> {
                        val url = call.argument<String>("url")
                        val refererUrl = call.argument<String>("refererUrl")
                        val timeoutMillis =
                            (call.argument<Int>("timeoutMillis") ?: 15000).coerceIn(3000, 30000)
                        if (url.isNullOrBlank()) {
                            result.error("INVALID_URL", "URL is required", null)
                        } else {
                            renderUrlToHtml(url, refererUrl, timeoutMillis.toLong(), result)
                        }
                    }
                    "showInteractiveWebView" -> {
                        val url = call.argument<String>("url")
                        val refererUrl = call.argument<String>("refererUrl")
                        if (url.isNullOrBlank()) {
                            result.error("INVALID_URL", "URL is required", null)
                        } else {
                            showInteractiveWebView(url, refererUrl, result)
                        }
                    }
                    "fetchWithWebView" -> {
                        val url = call.argument<String>("url")
                        val refererUrl = call.argument<String>("refererUrl")
                        if (url.isNullOrBlank()) {
                            result.error("INVALID_URL", "URL is required", null)
                        } else {
                            fetchWithWebView(url, refererUrl, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun renderUrlToHtml(
        url: String,
        refererUrl: String?,
        timeoutMillis: Long,
        result: MethodChannel.Result
    ) {
        mainHandler.post {
            var completed = false
            var webView: WebView? = null

            fun finish(html: String?) {
                if (completed) return
                completed = true
                result.success(html)
                webView?.stopLoading()
                webView?.destroy()
                webView = null
            }

            fun evaluateHtml() {
                val view = webView ?: return finish(null)
                view.evaluateJavascript(
                    """
                    (() => {
                      const article = document.querySelector(
                        'article, main, [itemprop="articleBody"], .chapter-content, .chapter-body, .article-content, .entry-content'
                      );
                      const text = (article || document.body)?.innerText || '';
                      
                      // Enhance buttons with data-href if they have onclick handlers
                      document.querySelectorAll('button[aria-label][onclick]').forEach(btn => {
                        if (!btn.hasAttribute('data-href')) {
                          const href = btn.getAttribute('data-href') || btn.getAttribute('href');
                          if (!href) {
                            // Try to infer href from nearby link or data attributes
                            const parent = btn.closest('a[href]');
                            if (parent) {
                              btn.setAttribute('data-href', parent.getAttribute('href'));
                            }
                          }
                        }
                      });

                      // Inject the live (hydrated) document.title into a meta tag so the
                      // Dart parser can read it even when og:title is an SSR placeholder.
                      const existingMeta = document.querySelector('meta[name="x-hydrated-title"]');
                      if (!existingMeta && document.title) {
                        const meta = document.createElement('meta');
                        meta.setAttribute('name', 'x-hydrated-title');
                        meta.setAttribute('content', document.title);
                        document.head.appendChild(meta);
                      }
                      
                      return {
                        ready: text.trim().length > 500,
                        html: document.documentElement.outerHTML
                      };
                    })()
                    """.trimIndent()
                ) { value ->
                    val json = decodeJsString(value)
                    if (json == null) {
                        finish(null)
                        return@evaluateJavascript
                    }

                    val ready = json.contains("\"ready\":true")
                    val htmlMarker = "\"html\":\""
                    val html = if (ready && json.contains(htmlMarker)) {
                        try {
                            org.json.JSONObject(json).optString("html", null)
                        } catch (_: Exception) {
                            null
                        }
                    } else {
                        null
                    }
                    finish(html)
                }
            }

            try {
                webView = WebView(this).apply {
                    settings.javaScriptEnabled = true
                    settings.domStorageEnabled = true
                    settings.cacheMode = WebSettings.LOAD_DEFAULT
                    settings.userAgentString = mobileUserAgent
                    webViewClient = object : WebViewClient() {
                        override fun onPageFinished(view: WebView?, url: String?) {
                            mainHandler.postDelayed({ evaluateHtml() }, 3500)
                        }

                        override fun shouldOverrideUrlLoading(
                            view: WebView?,
                            request: WebResourceRequest?
                        ): Boolean = false
                    }
                }

                mainHandler.postDelayed({ finish(null) }, timeoutMillis)
                val headers = baseRenderHeaders.toMutableMap()
                if (!refererUrl.isNullOrBlank()) {
                    headers["Referer"] = refererUrl.trim()
                }
                webView?.loadUrl(url, headers)
            } catch (e: Exception) {
                finish(null)
            }
        }
    }

    private fun showInteractiveWebView(
        url: String,
        refererUrl: String?,
        result: MethodChannel.Result,
    ) {
        Log.d(TAG, "showInteractiveWebView START url=$url referer=${refererUrl ?: "(none)"}")
        mainHandler.post {
            var resultSent = false
            var webViewRef: WebView? = null

            fun sendResult(html: String?) {
                if (resultSent) return
                resultSent = true
                Log.d(TAG, "showInteractiveWebView result htmlLen=${html?.length ?: 0}")
                result.success(html)
            }

            val dialog = Dialog(this, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
            dialog.setCancelable(true)
            dialog.setCanceledOnTouchOutside(false)
            // Cleanup only — result is sent by extractAndClose or cancel listener
            dialog.setOnDismissListener {
                webViewRef?.stopLoading()
                webViewRef?.destroy()
                webViewRef = null
            }
            // Back button press cancels and returns null
            dialog.setOnCancelListener { sendResult(null) }

            val dp = resources.displayMetrics.density

            // ── Root layout ──────────────────────────────────────────────────
            val root = LinearLayout(this)
            root.orientation = LinearLayout.VERTICAL

            // ── Top bar ──────────────────────────────────────────────────────
            val topBar = LinearLayout(this)
            topBar.orientation = LinearLayout.HORIZONTAL
            topBar.setBackgroundColor(Color.parseColor("#1565C0"))
            val pad = (12 * dp).toInt()
            topBar.setPadding(pad * 2, pad, pad, pad)

            val statusLabel = TextView(this)
            statusLabel.text = "Loading page…"
            statusLabel.setTextColor(Color.WHITE)
            statusLabel.textSize = 14f
            statusLabel.layoutParams = LinearLayout.LayoutParams(
                0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
            )

            val doneBtn = Button(this)
            doneBtn.text = "Done"
            doneBtn.setTextColor(Color.WHITE)
            doneBtn.setBackgroundColor(Color.parseColor("#0D47A1"))
            val btnPadH = (16 * dp).toInt()
            val btnPadV = (4 * dp).toInt()
            doneBtn.setPadding(btnPadH, btnPadV, btnPadH, btnPadV)

            topBar.addView(statusLabel)
            topBar.addView(doneBtn)

            // ── WebView ───────────────────────────────────────────────────────
            val webView = WebView(this)
            webView.settings.javaScriptEnabled = true
            webView.settings.domStorageEnabled = true
            webView.settings.cacheMode = WebSettings.LOAD_DEFAULT
            webView.settings.userAgentString = mobileUserAgent
            webViewRef = webView

            fun extractAndClose() {
                if (resultSent) return
                try {
                    webView.evaluateJavascript("(document.documentElement.outerHTML)") { raw ->
                        val html = decodeJsString(raw)
                        sendResult(html)
                        mainHandler.post { if (dialog.isShowing) dialog.dismiss() }
                    }
                } catch (_: Exception) {
                    sendResult(null)
                    if (dialog.isShowing) dialog.dismiss()
                }
            }

            webView.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    Log.d(TAG, "showInteractiveWebView onPageFinished url=$pageUrl")
                    mainHandler.postDelayed({
                        if (!dialog.isShowing) return@postDelayed
                        view?.evaluateJavascript("""
                            (() => {
                              try {
                                const txt = document.body?.innerText ?? '';
                                const hasCF =
                                  txt.includes('Just a moment') ||
                                  txt.includes('Checking your browser') ||
                                  !!document.querySelector(
                                    '#cf-challenge-running, .cf-browser-verification'
                                  );
                                if (hasCF) return 'cf';
                                return txt.trim().length > 200 ? 'ready' : 'loading';
                              } catch(e) { return 'error'; }
                            })()
                        """.trimIndent()) { value ->
                            when (decodeJsString(value)) {
                                "ready" -> {
                                    statusLabel.text = "Page loaded — tap Done to continue"
                                    doneBtn.setBackgroundColor(
                                        Color.parseColor("#2E7D32"),
                                    )
                                }
                                "cf" -> statusLabel.text =
                                    "Complete the verification to continue…"
                                else -> statusLabel.text = "Loading…"
                            }
                        }
                    }, 2_500)
                }

                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): Boolean = false
            }

            doneBtn.setOnClickListener { extractAndClose() }

            root.addView(
                topBar,
                LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ),
            )
            root.addView(
                webView,
                LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f,
                ),
            )

            dialog.setContentView(root)
            dialog.window?.setLayout(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
            dialog.show()

            val headers = baseRenderHeaders.toMutableMap()
            if (!refererUrl.isNullOrBlank()) headers["Referer"] = refererUrl.trim()
            webView.loadUrl(url, headers)
        }
    }

    private fun ensureWebView(): WebView {
        return persistentWebView ?: WebView(this).also {
            it.settings.javaScriptEnabled = true
            it.settings.domStorageEnabled = true
            it.settings.databaseEnabled = true
            it.settings.cacheMode = WebSettings.LOAD_DEFAULT
            it.settings.mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
            it.settings.userAgentString = mobileUserAgent
            attachLoggingClient(it)
            // Attach to the hidden, window-hosted container so the WebView has a
            // valid window token and working DNS/network access.
            ensureHiddenContainer().addView(
                it,
                FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                ),
            )
            persistentWebView = it
            Log.d(TAG, "Persistent WebView created & attached to hidden container")
        }
    }

    private fun fetchWithWebView(
        url: String,
        refererUrl: String?,
        result: MethodChannel.Result,
    ) {
        Log.d(TAG, "fetchWithWebView START url=$url referer=${refererUrl ?: "(none)"}")
        mainHandler.post {
            val wv = ensureWebView()
            // Ensure the WebView lives in the hidden window-attached container
            // (not parentless) so DNS/network works. If it was in a CF dialog
            // that got dismissed, move it back here.
            if (wv.parent !is FrameLayout || wv.parent != hiddenContainer) {
                (wv.parent as? ViewGroup)?.removeView(wv)
                ensureHiddenContainer().addView(
                    wv,
                    FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.MATCH_PARENT,
                    ),
                )
            }

            var resultSent = false
            var cfDialog: Dialog? = null
            var cfStatusLabel: TextView? = null
            var cfDoneBtn: Button? = null
            var pageLoads = 0
            // Repeating poller used for CSR/PWA sites whose article body is
            // injected by JS after onPageFinished. We keep probing every 2s
            // until the content is ready, a CF challenge appears, or the
            // result is sent.
            var pollRunnable: Runnable? = null
            // Set true as soon as we observe any Cloudflare challenge resource
            // (challenges.cloudflare.com / turnstile / _cf_). This is the most
            // reliable CF signal because the challenge runs in an iframe whose
            // text may not appear in the main frame's innerText.
            var cfResourcesSeen = false
            // Timestamp of last checkPage call to prevent rapid-fire polling
            var lastCheckPageTime = 0L

            fun sendResult(html: String?, finalUrl: String) {
                if (resultSent) return
                resultSent = true
                pollRunnable?.let { mainHandler.removeCallbacks(it) }
                pollRunnable = null
                if (html != null) {
                    Log.d(TAG, "fetchWithWebView SUCCESS finalUrl=$finalUrl htmlLen=${html.length}")
                } else {
                    Log.w(TAG, "fetchWithWebView FAILED (null) url=$url")
                }
                result.success(
                    if (html != null) mapOf("html" to html, "finalUrl" to finalUrl)
                    else null,
                )
            }

            fun showCfDialog() {
                if (cfDialog != null) return
                // Move the WebView out of the hidden container into the dialog.
                (wv.parent as? ViewGroup)?.removeView(wv)
                Log.i(TAG, "CF dialog SHOWN — user must solve challenge")

                val dialog = Dialog(this, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
                dialog.setCancelable(true)
                dialog.setCanceledOnTouchOutside(false)
                cfDialog = dialog

                val dp = resources.displayMetrics.density
                val root = LinearLayout(this)
                root.orientation = LinearLayout.VERTICAL

                val topBar = LinearLayout(this)
                topBar.orientation = LinearLayout.HORIZONTAL
                topBar.setBackgroundColor(Color.parseColor("#1565C0"))
                val pad = (12 * dp).toInt()
                topBar.setPadding(pad * 2, pad, pad, pad)

                val label = TextView(this).apply {
                    text = "Complete verification to continue…"
                    setTextColor(Color.WHITE)
                    textSize = 14f
                    layoutParams = LinearLayout.LayoutParams(
                        0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
                    )
                }
                cfStatusLabel = label

                val doneBtn = Button(this).apply {
                    text = "Done"
                    setTextColor(Color.WHITE)
                    setBackgroundColor(Color.parseColor("#0D47A1"))
                    val bp = (16 * dp).toInt()
                    setPadding(bp, (4 * dp).toInt(), bp, (4 * dp).toInt())
                }
                cfDoneBtn = doneBtn

                topBar.addView(label)
                topBar.addView(doneBtn)
                root.addView(
                    topBar,
                    LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ),
                )
                root.addView(
                    wv,
                    LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f,
                    ),
                )

                doneBtn.setOnClickListener {
                    Log.d(TAG, "CF dialog Done tapped by user")
                    // Guard: never extract a transitional interstitial
                    // ("Verification successful. Waiting for … to respond").
                    // evaluateJavascript is ASYNC, so the check must happen
                    // inside the callback — otherwise `transitional` is read
                    // before the JS result arrives and the guard is useless.
                    isTransitionalPage(wv) { transitional ->
                        if (resultSent) return@isTransitionalPage
                        if (transitional) {
                            Log.w(TAG, "Done tapped but page is still transitional — keep waiting")
                            cfStatusLabel?.text = "Still verifying… please wait"
                            return@isTransitionalPage
                        }
                        wv.evaluateJavascript("(document.documentElement.outerHTML)") { raw ->
                            val html = decodeJsString(raw)
                            val finalUrl = wv.url ?: url
                            cfDialog?.dismiss()   // triggers onDismissListener → cleanup
                            sendResult(html, finalUrl)
                        }
                    }
                }

                dialog.setOnCancelListener {
                    Log.w(TAG, "CF dialog CANCELLED (back button) url=$url")
                    (wv.parent as? ViewGroup)?.removeView(wv)
                    // Return WebView to the hidden window-attached container.
                    ensureHiddenContainer().addView(
                        wv,
                        FrameLayout.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.MATCH_PARENT,
                        ),
                    )
                    sendResult(null, url)
                }
                dialog.setOnDismissListener {
                    cfDialog = null
                    cfStatusLabel = null
                    cfDoneBtn = null
                    (wv.parent as? ViewGroup)?.removeView(wv)
                    // Return WebView to the hidden window-attached container.
                    ensureHiddenContainer().addView(
                        wv,
                        FrameLayout.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.MATCH_PARENT,
                        ),
                    )
                }

                dialog.setContentView(root)
                dialog.window?.setLayout(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                )
                dialog.show()
            }

            fun checkPage() {
                if (resultSent) return
                // Guard against rapid-fire calls - enforce minimum 1.5s between calls
                val now = System.currentTimeMillis()
                if (now - lastCheckPageTime < 1500) {
                    Log.d(TAG, "checkPage skipped (too frequent, ${now - lastCheckPageTime}ms since last)")
                    return
                }
                lastCheckPageTime = now
                wv.evaluateJavascript("""
                    (() => {
                      try {
                        const txt = document.body?.innerText ?? '';
                        const lower = txt.toLowerCase();
                        const title = (document.title || '').trim();
                        const titleLower = title.toLowerCase();
                        const currentUrl = window.location.href.toLowerCase();
                        // Cloudflare challenge / interstitial states — keep waiting.
                        const hasCF =
                          lower.includes('just a moment') ||
                          lower.includes('checking your browser') ||
                          lower.includes('verify you are human') ||
                          lower.includes('enable javascript and cookies to continue') ||
                          lower.includes('verification successful') ||
                          lower.includes('waiting for') && lower.includes('to respond') ||
                          titleLower.includes('just a moment') ||
                          titleLower.includes('checking your browser') ||
                          titleLower.includes('enable javascript and cookies to continue') ||
                          currentUrl.includes('__cf_chl') ||
                          currentUrl.includes('cf_challenge') ||
                          !!document.querySelector(
                            '#cf-challenge-running, .cf-browser-verification, ' +
                            '#challenge-running, iframe[src*="turnstile"], ' +
                            '.cf-turnstile, #cf-challenge-form, [id*="turnstile"], ' +
                            '.cf-browser-verification, div[style*="overflow:hidden"], ' +
                            'div[style*="position:fixed"], div[style*="position: fixed"], ' +
                            '[id*="cf-chl-widget"], [id*="cf-chl-"]'
                          );
                        if (hasCF) return 'cf';
                        // A real article has a non-empty title that is NOT the
                        // CF placeholder, AND actual paragraph elements in a
                        // content container (not just nav/sidebar shell text).
                        // This avoids extracting the pre-hydration shell of a
                        // CSR/PWA site before JS injects the chapter body.
                        // The .novelhi-chapter-obf sent selector also matches
                        // ROT13-obfuscated chapter text (decoded on the Dart
                        // side), so those pages auto-extract without the user
                        // tapping Done.
                        const titleOk = title.length > 0 &&
                          !titleLower.includes('just a moment') &&
                          !titleLower.includes('attention required');
                        const pCount = document.querySelectorAll(
                          'article p, main p, [role="main"] p, ' +
                          '.chapter-content p, .chapter-body p, .entry-content p, ' +
                          '.post-content p, .article-content p, .content p, #content p, ' +
                          '.novelhi-chapter-obf sent, .chapter-obf sent, sent'
                        ).length;
                        if (titleOk && pCount >= 2) return 'ready';
                        return 'loading';
                      } catch(e) { return 'error:' + e; }
                    })()
                """.trimIndent()) { value ->
                    val decoded = decodeJsString(value)
                    Log.d(TAG, "checkPage probe -> $decoded (url=${wv.url})")
                    when (decoded) {
                        "ready" -> {
                            // Real content is present (title + paragraphs, no
                            // CF interstitial). Auto-extract and dismiss the
                            // dialog automatically — the user never has to tap
                            // Done. This covers normal articles AND ROT13-
                            // obfuscated chapters (e.g. novelhi.com) whose
                            // <sent> text is decoded on the Dart side.
                            Log.d(TAG, "checkPage ready — auto-extracting HTML (title + paragraphs present, no CF)")
                            if (cfDialog != null) cfDialog?.dismiss()
                            wv.evaluateJavascript(
                                "(document.documentElement.outerHTML)",
                            ) { raw ->
                                sendResult(decodeJsString(raw), wv.url ?: url)
                            }
                        }
                        "cf" -> {
                            // Still on a CF challenge — keep the dialog open and
                            // keep waiting for the user to solve it.
                            if (cfDialog == null) {
                                Log.i(TAG, "checkPage detected CF challenge")
                                showCfDialog()
                            } else {
                                // Dialog already shown, just update status
                                cfStatusLabel?.text = "Complete the verification to continue…"
                            }
                        }
                        else -> Log.d(TAG, "checkPage waiting (loading/error) — url=${wv.url}")
                    }
                }
            }

            wv.webViewClient = object : WebViewClient() {
                override fun onPageStarted(
                    view: WebView?,
                    pageUrl: String?,
                    favicon: android.graphics.Bitmap?,
                ) {
                    pageLoads++
                    Log.d(TAG, "onPageStarted (#$pageLoads) url=$pageUrl")
                }

                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    Log.d(TAG, "onPageFinished (#$pageLoads) url=$pageUrl title=${view?.title}")
                    // Cancel any existing poller to prevent multiple pollers running simultaneously
                    pollRunnable?.let { mainHandler.removeCallbacks(it) }
                    // Check if this is a CF challenge page based on URL or title
                    val isCfUrl = pageUrl?.contains("__cf_chl", ignoreCase = true) == true ||
                        pageUrl?.contains("cf_challenge", ignoreCase = true) == true
                    val isCfTitle = view?.title?.let { 
                        it.contains("Just a moment", ignoreCase = true) ||
                        it.contains("Checking your browser", ignoreCase = true) ||
                        it.contains("Enable JavaScript", ignoreCase = true)
                    } ?: false
                    if (isCfUrl || isCfTitle) {
                        Log.i(TAG, "CF challenge detected in onPageFinished: url=$pageUrl title=${view?.title}")
                        if (cfDialog == null) showCfDialog()
                    } else {
                        // Also run a quick JS check for Turnstile/CF elements that might not reflect in title/URL
                        view?.evaluateJavascript("""
                            (() => {
                              try {
                                return !!document.querySelector(
                                  'iframe[src*=\"turnstile\"], [id*=\"turnstile\"], [id*=\"cf-chl-widget\"], ' +
                                  '.cf-turnstile, #cf-challenge-running, .cf-browser-verification'
                                );
                              } catch(e) { return false; }
                            })()
                        """.trimIndent()) { value ->
                            if (decodeJsString(value) == "true") {
                                Log.i(TAG, "CF challenge detected via JS element check in onPageFinished")
                                if (cfDialog == null) showCfDialog()
                            }
                        }
                    }
                    // Start a repeating poller. It runs whether or not a CF
                    // challenge was detected: if real content becomes readable
                    // (incl. ROT13 <sent> chapters) it auto-extracts and
                    // dismisses the dialog; if a genuine challenge is still
                    // pending it keeps waiting for the user to solve it.
                    if (pollRunnable != null) {
                        Log.d(TAG, "Poller already running, skipping start")
                    } else {
                        pollRunnable = object : Runnable {
                            override fun run() {
                                if (resultSent) return
                                checkPage()
                                // checkPage either sends the result (and dismisses
                                // the dialog), shows/keeps the CF dialog, or logs
                                // "waiting". Keep polling while still loading.
                                if (!resultSent) {
                                    mainHandler.postDelayed(this, 2_000)
                                }
                            }
                        }
                        mainHandler.postDelayed(pollRunnable!!, 2_500)
                    }
                }

                override fun onReceivedError(
                    view: WebView?,
                    errorCode: Int,
                    description: String?,
                    failingUrl: String?,
                ) {
                    Log.e(TAG, "onReceivedError code=$errorCode desc=$description url=$failingUrl")
                    // Fast-fail on unrecoverable network errors (DNS, offline, etc.)
                    // so we don't wait the full 30s timeout.
                    // -2 = ERROR_HOST_LOOKUP (DNS), -1 = ERROR_UNKNOWN,
                    // -8 = ERROR_CONNECT, -6 = ERROR_TIMEOUT
                    if (!resultSent && (errorCode == -2 || errorCode == -1 ||
                        errorCode == -8 || errorCode == -6)
                    ) {
                        Log.w(TAG, "onReceivedError fast-fail (code=$errorCode) url=$url")
                        cfDialog?.dismiss()
                        sendResult(null, failingUrl ?: url)
                    }
                }

                override fun onReceivedHttpError(
                    view: WebView?,
                    request: WebResourceRequest?,
                    response: android.webkit.WebResourceResponse?,
                ) {
                    val u = request?.url?.toString() ?: ""
                    val code = response?.statusCode ?: -1
                    // Only log main-frame errors (not sub-resources like fonts)
                    if (request?.isForMainFrame == true) {
                        Log.e(TAG, "onReceivedHttpError code=$code url=$u")
                    }
                }

                override fun shouldInterceptRequest(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): WebResourceResponse? {
                    val u = request?.url?.toString() ?: ""
                    // Only treat ACTUAL Cloudflare bot-challenge resources as a CF
                    // signal. The generic "cloudflare" string also matches
                    // harmless assets like email-decode.min.js (Cloudflare's
                    // email-obfuscation script present on every page), which
                    // would wrongly force the manual dialog and block the
                    // automatic content extraction below.
                    val isCfChallenge = u.contains("turnstile", ignoreCase = true) ||
                        u.contains("challenges.cloudflare.com", ignoreCase = true) ||
                        u.contains("_cf_chl", ignoreCase = true) ||
                        u.contains("cf-chl", ignoreCase = true) ||
                        u.contains("challenge-platform", ignoreCase = true) ||
                        u.contains("cdn-cgi/challenge", ignoreCase = true) ||
                        u.contains("cf-challenge", ignoreCase = true) ||
                        u.contains("cfturnstile", ignoreCase = true) ||
                        u.contains("0r.tfl", ignoreCase = true) ||
                        u.contains("api.cloudflare.com", ignoreCase = true) ||
                        u.contains("__cf_chl_rt_tk", ignoreCase = true) ||
                        u.contains("cf_challenge", ignoreCase = true) ||
                        u.contains("cf-chl-widget", ignoreCase = true) ||
                        u.contains("turnstile.js", ignoreCase = true) ||
                        u.contains("turnstile.min.js", ignoreCase = true)
                    if (isCfChallenge) {
                        if (!cfResourcesSeen) {
                            cfResourcesSeen = true
                            Log.i(TAG, "CF challenge resource detected: $u")
                            // Force the interactive dialog so the user can solve
                            // it. The repeating poller keeps running and will
                            // auto-extract + dismiss the dialog once the real
                            // content is present (no interstitial).
                            mainHandler.post { if (cfDialog == null) showCfDialog() }
                        }
                    }
                    return null
                }

                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): Boolean {
                    val reqUrl = request?.url?.toString() ?: ""
                    // Block navigation during CF challenge - user must solve it first
                    if (cfDialog != null) {
                        Log.d(TAG, "shouldOverrideUrlLoading BLOCKED during CF challenge: $reqUrl")
                        return true  // Block the navigation
                    }
                    Log.d(TAG, "shouldOverrideUrlLoading url=$reqUrl")
                    return false
                }
            }

            val headers = mutableMapOf<String, String>()
            if (!refererUrl.isNullOrBlank()) headers["Referer"] = refererUrl.trim()
            Log.d(TAG, "fetchWithWebView loadUrl url=$url headers=${headers.keys}")
            wv.loadUrl(url, headers)
        }
    }

    /**
     * Invokes [onResult] with true if the given WebView is showing a
     * Cloudflare transitional interstitial (e.g. "Verification successful.
     * Waiting for … to respond") that must NOT be extracted as the final
     * article. The callback is required because evaluateJavascript is async.
     */
    private fun isTransitionalPage(webView: WebView, onResult: (Boolean) -> Unit) {
        webView.evaluateJavascript("""
            (() => {
              try {
                const lower = (document.body?.innerText ?? '').toLowerCase();
                return (lower.includes('verification successful') ||
                        (lower.includes('waiting for') && lower.includes('to respond')))
                  ? 'yes' : 'no';
              } catch(e) { return 'no'; }
            })()
        """.trimIndent()) { value ->
            onResult(decodeJsString(value) == "yes")
        }
    }

    private fun decodeJsString(value: String?): String? {
        if (value == null || value == "null") return null
        if (value.startsWith("{") || value.startsWith("[")) return value
        return try {
            JSONArray("[$value]").getString(0)
        } catch (_: Exception) {
            null
        }
    }
}
