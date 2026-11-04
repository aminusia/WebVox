package app.alkyo.webreader

import android.app.Activity
import android.app.Dialog
import android.bluetooth.BluetoothAdapter
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Color
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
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
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray

private const val TAG = "WebVoxWV"

/**
 * Minimum number of words a page must expose before it is treated as a
 * readable article. Pages below this threshold are expanded to fullscreen so
 * the user can see/interact with what the site is actually rendering, and are
 * collapsed back to the compact strip once readable content appears.
 */
private const val MIN_READABLE_WORDS = 200

/**
 * Grace period after `onPageFinished` before a page without readable content is
 * surfaced fullscreen. Gives JS-rendered articles a moment to inject their
 * content so the WebView does not flicker between compact and fullscreen.
 */
private const val SHORT_PAGE_GRACE_MS = 3_000L

class MainActivity : AudioServiceActivity() {
    private val channelName = "app.alkyo.webreader/system"
    private val audioChannelName = "app.alkyo.webreader/audio"
    private val mainHandler = Handler(Looper.getMainLooper())

    // ─── Keep screen on ──────────────────────────────────────────────────────
    // The screen is held awake in two situations only:
    //   1. the user enabled the manual "Keep screen on" switch (Settings), or
    //   2. a page is being loaded/verified through the WebView (the user may
    //      need to watch or interact with it).
    // Articles fetched through the grep (direct HTTP) path never request it.
    private var keepScreenOnRequested = false
    private var activityResumed = false
    private var activeWebViewTasks = 0

    // ─── Audio route monitoring ──────────────────────────────────────────────
    private var audioEventSink: EventChannel.EventSink? = null
    private var audioDeviceCallback: AudioDeviceCallback? = null
    private var audioReceiverRegistered = false

    private val backupManager by lazy { BackupManager(this) }
    private var pendingBackupFolderResult: MethodChannel.Result? = null
    private val reqPickBackupFolder = 7401
    private val reqBluetoothConnect = 7402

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

    /**
     * Compact, bottom-anchored overlay used while a page is loading. It sits at
     * the very bottom of the window (covering the reader's TTS "read bar",
     * which is fine) so the reader stays usable while the WebView fetches in
     * the background. The WebView is expanded to fullscreen only once the page
     * actually needs user action (e.g. a Cloudflare verification).
     */
    private var compactContainer: FrameLayout? = null

    /** Height of the compact loading strip, matching the Flutter read bar. */
    private val readBarHeightDp = 60

    private fun ensureCompactContainer(): FrameLayout {
        return compactContainer ?: FrameLayout(this).also { container ->
            val density = resources.displayMetrics.density
            // Flush with the bottom edge — no side or bottom margins.
            val params = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                (readBarHeightDp * density).toInt(),
                Gravity.BOTTOM,
            )
            container.layoutParams = params
            container.visibility = ViewGroup.GONE
            addContentView(container, params)
            compactContainer = container
            Log.d(TAG, "Compact WebView container created & attached to window")
        }
    }

    /** Shows [webView] in the compact bottom strip (no header bar). */
    private fun showCompactWebView(webView: WebView) {
        (webView.parent as? ViewGroup)?.removeView(webView)
        val container = ensureCompactContainer()
        container.addView(
            webView,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        container.visibility = ViewGroup.VISIBLE
    }

    /** Hides the compact strip and parks [webView] in the off-screen container. */
    private fun hideCompactWebView(webView: WebView) {
        (webView.parent as? ViewGroup)?.removeView(webView)
        compactContainer?.visibility = ViewGroup.GONE
        ensureHiddenContainer().addView(
            webView,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
    }

    // ─── Fetch request serialization ─────────────────────────────────────────
    // The WebView instance is shared by the reader and the background cache
    // service. Running two loadUrl() calls concurrently makes the second page
    // replace the first, so a request can end up returning the previous
    // chapter (chapter 52 repeatedly instead of 53, 54, ...). Requests are
    // therefore queued and executed one at a time.
    private class FetchRequest(
        val url: String,
        val refererUrl: String?,
        val result: MethodChannel.Result,
    )

    private val fetchQueue = java.util.ArrayDeque<FetchRequest>()
    private var activeFetch: FetchRequest? = null

    /** Probe used to classify the current page and count content words. */
    private val pageProbeJs = """
        (() => {
          try {
            const body = document.body;
            const text = body ? (body.innerText || '') : '';
            const lower = text.toLowerCase();
            const title = (document.title || '').trim();
            const titleLower = title.toLowerCase();
            const currentUrl = (window.location.href || '').toLowerCase();
            const sel =
              'article, main, [role="main"], [itemprop="articleBody"], ' +
              '.chapter-content, .chapter-body, .entry-content, .post-content, ' +
              '.article-content, .content, #content, .novelhi-chapter-obf, ' +
              '[class*="chapter-obf"]';
            const el = document.querySelector(sel);
            let content = '';
            if (el) {
              const sents = el.querySelectorAll('sent');
              if (sents.length > 0) {
                content = Array.from(sents).map(s => s.innerText || '').join(' ');
              } else {
                content = el.innerText || el.textContent || '';
              }
            }
            if (!content.trim()) content = text;
            const words = content.trim()
              ? content.trim().split(/\s+/).filter(w => w.length > 0).length
              : 0;
            // A page with enough article text is ready even if it also carries
            // Cloudflare widgets/scripts (ads frequently embed them). Content
            // wins over the CF heuristics.
            if (words > ${MIN_READABLE_WORDS}) return 'ready:' + words;
            const hasCf =
              lower.includes('just a moment') ||
              lower.includes('checking your browser') ||
              lower.includes('verify you are human') ||
              lower.includes('enable javascript and cookies to continue') ||
              lower.includes('verification successful') ||
              (lower.includes('waiting for') && lower.includes('to respond')) ||
              titleLower.includes('just a moment') ||
              titleLower.includes('checking your browser') ||
              titleLower.includes('attention required') ||
              currentUrl.includes('__cf_chl') ||
              currentUrl.includes('cf_challenge') ||
              !!document.querySelector(
                '#cf-challenge-running, .cf-browser-verification, #challenge-running, ' +
                '#cf-challenge-form, iframe[src*="turnstile"], .cf-turnstile, ' +
                '[id*="cf-chl-widget"], [id*="cf-chl-"]'
              );
            if (hasCf) return 'cf';
            return 'loading:' + words;
          } catch (e) {
            return 'error';
          }
        })()
    """.trimIndent()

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

    override fun onResume() {
        super.onResume()
        activityResumed = true
        applyKeepScreenOn()
        backupManager.startAutoSchedule()
    }

    override fun onPause() {
        activityResumed = false
        backupManager.stopAutoSchedule()
        // Persist a backup when leaving the app (throttled).
        backupManager.maybeAutoBackup(force = true)
        applyKeepScreenOn()
        super.onPause()
    }

    override fun onDestroy() {
        stopAudioRouteMonitoring()
        super.onDestroy()
    }

    /** Syncs FLAG_KEEP_SCREEN_ON with the manual setting + WebView activity. */
    private fun applyKeepScreenOn() {
        val keepOn = activityResumed &&
            (keepScreenOnRequested || activeWebViewTasks > 0)
        if (keepOn) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    /**
     * Asks for BLUETOOTH_CONNECT (Android 12+) so the sleep timer is allowed to
     * switch Bluetooth off later. Returns true when the permission is already
     * granted; the request result arrives through the system callback.
     */
    private fun ensureBluetoothPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val granted =
            checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) ==
                PackageManager.PERMISSION_GRANTED
        if (granted) return true
        return try {
            requestPermissions(
                arrayOf(android.Manifest.permission.BLUETOOTH_CONNECT),
                reqBluetoothConnect,
            )
            false
        } catch (e: Exception) {
            Log.w(TAG, "BLUETOOTH_CONNECT request failed: ${e.message}")
            false
        }
    }

    /**
     * Turns Bluetooth off if it is currently enabled.
     *
     * Returns false when there is nothing to do, the permission is missing, or
     * the platform refuses the request (Android 13+ blocks app-initiated
     * toggling for non-system apps).
     */
    @Suppress("DEPRECATION")
    private fun disableBluetoothIfEnabled(): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                Log.d(TAG, "disableBluetooth: BLUETOOTH_CONNECT not granted")
                false
            } else {
                val adapter =
                    getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothAdapter
                if (adapter == null || !adapter.isEnabled) {
                    false
                } else {
                    val disabled = adapter.disable()
                    Log.d(TAG, "disableBluetooth: requested, accepted=$disabled")
                    disabled
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "disableBluetooth failed: ${e.message}")
            false
        }
    }

    /** Marks a WebView page load as running (the screen stays awake meanwhile). */
    private fun beginWebViewTask() {
        activeWebViewTasks++
        applyKeepScreenOn()
    }

    private fun endWebViewTask() {
        if (activeWebViewTasks > 0) activeWebViewTasks--
        applyKeepScreenOn()
    }

    // ─── Audio route monitoring ──────────────────────────────────────────────
    // Reports sound-output changes so the reader can pause TTS when Bluetooth
    // is switched off, a headset is unplugged, or the output device changes
    // (headset plugged in, Bluetooth device connected, …).

    private val audioRouteReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                Log.d(TAG, "audio route: ACTION_AUDIO_BECOMING_NOISY")
                emitAudioRouteChange("becameNoisy", null)
            }
        }
    }

    private fun startAudioRouteMonitoring() {
        if (audioDeviceCallback != null || audioReceiverRegistered) return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val manager =
                    getSystemService(Context.AUDIO_SERVICE) as AudioManager
                val callback = object : AudioDeviceCallback() {
                    override fun onAudioDevicesAdded(
                        addedDevices: Array<out AudioDeviceInfo>,
                    ) {
                        val outputs = addedDevices.filter { it.isSink }
                        if (outputs.isEmpty()) return
                        Log.d(TAG, "audio route: output added — ${describe(outputs)}")
                        emitAudioRouteChange("outputAdded", describe(outputs))
                    }

                    override fun onAudioDevicesRemoved(
                        removedDevices: Array<out AudioDeviceInfo>,
                    ) {
                        val outputs = removedDevices.filter { it.isSink }
                        if (outputs.isEmpty()) return
                        Log.d(TAG, "audio route: output removed — ${describe(outputs)}")
                        emitAudioRouteChange("outputRemoved", describe(outputs))
                    }
                }
                manager.registerAudioDeviceCallback(callback, mainHandler)
                audioDeviceCallback = callback
            }

            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(
                    audioRouteReceiver,
                    filter,
                    Context.RECEIVER_NOT_EXPORTED,
                )
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(audioRouteReceiver, filter)
            }
            audioReceiverRegistered = true
            Log.d(TAG, "audio route monitoring started")
        } catch (e: Exception) {
            Log.w(TAG, "Could not start audio route monitoring", e)
        }
    }

    private fun stopAudioRouteMonitoring() {
        audioDeviceCallback?.let { callback ->
            try {
                val manager =
                    getSystemService(Context.AUDIO_SERVICE) as AudioManager
                manager.unregisterAudioDeviceCallback(callback)
            } catch (e: Exception) {
                Log.w(TAG, "Could not unregister audio device callback", e)
            }
        }
        audioDeviceCallback = null
        if (audioReceiverRegistered) {
            try {
                unregisterReceiver(audioRouteReceiver)
            } catch (e: Exception) {
                Log.w(TAG, "Could not unregister audio route receiver", e)
            }
            audioReceiverRegistered = false
        }
    }

    private fun describe(devices: List<AudioDeviceInfo>): String =
        devices.joinToString(", ") { "${it.type}:${it.productName}" }

    private fun emitAudioRouteChange(reason: String, details: String?) {
        mainHandler.post {
            val sink = audioEventSink ?: return@post
            sink.success(mapOf("reason" to reason, "details" to details))
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != reqPickBackupFolder) return
        val pending = pendingBackupFolderResult
        pendingBackupFolderResult = null
        val uri = data?.data
        if (resultCode == Activity.RESULT_OK && uri != null) {
            try {
                val name = backupManager.saveSelectedTree(uri)
                pending?.success(mapOf("hasFolder" to true, "folderName" to name))
            } catch (e: Exception) {
                Log.e(TAG, "Failed to persist backup folder permission", e)
                pending?.error("PICK_FAILED", e.message, null)
            }
        } else {
            pending?.success(null)
        }
    }

    private fun pickBackupFolder(result: MethodChannel.Result) {
        if (pendingBackupFolderResult != null) {
            result.error("BUSY", "A folder picker is already open", null)
            return
        }
        pendingBackupFolderResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
        }
        try {
            startActivityForResult(intent, reqPickBackupFolder)
        } catch (e: Exception) {
            pendingBackupFolderResult = null
            result.error("UNAVAILABLE", e.message, null)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setKeepScreenOn" -> {
                        keepScreenOnRequested =
                            call.argument<Boolean>("enabled") ?: false
                        applyKeepScreenOn()
                        result.success(null)
                    }
                    "disableBluetooth" -> {
                        result.success(disableBluetoothIfEnabled())
                    }
                    "requestBluetoothPermission" -> {
                        result.success(ensureBluetoothPermission())
                    }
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
                    "pickBackupFolder" -> pickBackupFolder(result)
                    "getBackupInfo" -> result.success(backupManager.info())
                    "backupNow" -> backupManager.backupNow { info ->
                        if (info == null) {
                            result.error("BACKUP_FAILED", "Could not create backup", null)
                        } else {
                            result.success(info)
                        }
                    }
                    "listBackups" -> backupManager.listBackups { list ->
                        result.success(list)
                    }
                    "restoreBackup" -> {
                        val name = call.argument<String>("name")
                        if (name.isNullOrBlank()) {
                            result.error("INVALID_NAME", "Backup name is required", null)
                        } else {
                            backupManager.restoreBackup(name) { info ->
                                val error = info?.get("error")
                                if (info == null || error != null) {
                                    result.error(
                                        "RESTORE_FAILED",
                                        error?.toString() ?: "Restore failed",
                                        null,
                                    )
                                } else {
                                    result.success(info)
                                    backupManager.restartApp()
                                }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, audioChannelName)
            .setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(
                        arguments: Any?,
                        events: EventChannel.EventSink?,
                    ) {
                        audioEventSink = events
                        startAudioRouteMonitoring()
                    }

                    override fun onCancel(arguments: Any?) {
                        audioEventSink = null
                        stopAudioRouteMonitoring()
                    }
                },
            )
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
        beginWebViewTask()
        mainHandler.post {
            var resultSent = false
            var dialog: Dialog? = null
            var statusLabel: TextView? = null
            var doneBtn: Button? = null
            var pollRunnable: Runnable? = null
            var fullscreen = false
            var pageFinished = false
            val webView = WebView(this).apply {
                settings.javaScriptEnabled = true
                settings.domStorageEnabled = true
                settings.cacheMode = WebSettings.LOAD_DEFAULT
                settings.userAgentString = mobileUserAgent
            }

            fun destroyWebView() {
                pollRunnable?.let { mainHandler.removeCallbacks(it) }
                pollRunnable = null
                (webView.parent as? ViewGroup)?.removeView(webView)
                compactContainer?.visibility = ViewGroup.GONE
                webView.stopLoading()
                webView.destroy()
            }

            fun sendResult(html: String?) {
                if (resultSent) return
                resultSent = true
                dialog?.dismiss()
                dialog = null
                statusLabel = null
                doneBtn = null
                destroyWebView()
                Log.d(TAG, "showInteractiveWebView result htmlLen=${html?.length ?: 0}")
                result.success(html)
                endWebViewTask()
            }

            fun extractAndClose() {
                if (resultSent) return
                webView.evaluateJavascript("(document.documentElement.outerHTML)") { raw ->
                    sendResult(decodeJsString(raw))
                }
            }

            fun expandToFullscreen() {
                if (resultSent || fullscreen) return
                fullscreen = true
                (webView.parent as? ViewGroup)?.removeView(webView)
                compactContainer?.visibility = ViewGroup.GONE

                val dp = resources.displayMetrics.density
                val d = Dialog(this, android.R.style.Theme_Black_NoTitleBar_Fullscreen)
                d.setCancelable(true)
                d.setCanceledOnTouchOutside(false)
                d.setOnCancelListener { sendResult(null) }
                d.setOnDismissListener {
                    dialog = null
                    statusLabel = null
                    doneBtn = null
                    if (!resultSent) sendResult(null)
                }
                dialog = d

                // ── Root layout ──────────────────────────────────────────────
                val root = LinearLayout(this)
                root.orientation = LinearLayout.VERTICAL

                // ── Top bar (only created once the WebView is fullscreen) ────
                val topBar = LinearLayout(this)
                topBar.orientation = LinearLayout.HORIZONTAL
                topBar.setBackgroundColor(Color.parseColor("#1565C0"))
                val pad = (12 * dp).toInt()
                topBar.setPadding(pad * 2, pad, pad, pad)

                val label = TextView(this).apply {
                    text = "Loading page…"
                    setTextColor(Color.WHITE)
                    textSize = 14f
                    layoutParams = LinearLayout.LayoutParams(
                        0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f,
                    )
                }
                statusLabel = label

                val button = Button(this).apply {
                    text = "Done"
                    setTextColor(Color.WHITE)
                    setBackgroundColor(Color.parseColor("#0D47A1"))
                    val bp = (16 * dp).toInt()
                    setPadding(bp, (4 * dp).toInt(), bp, (4 * dp).toInt())
                }
                doneBtn = button
                button.setOnClickListener { extractAndClose() }

                topBar.addView(label)
                topBar.addView(button)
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

                d.setContentView(root)
                d.window?.setLayout(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                )
                d.show()
                d.window?.addFlags(
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
                )
            }

            fun probe() {
                if (resultSent) return
                webView.evaluateJavascript(pageProbeJs) { value ->
                    val decoded = decodeJsString(value)
                    Log.d(TAG, "showInteractiveWebView probe -> $decoded (url=${webView.url})")
                    when {
                        decoded == null -> Unit
                        decoded == "cf" -> {
                            expandToFullscreen()
                            statusLabel?.text = "Complete the verification to continue…"
                        }
                        decoded.startsWith("ready:") -> {
                            // Enough readable content: extract and hide.
                            extractAndClose()
                        }
                        else -> {
                            if (pageFinished && !fullscreen) expandToFullscreen()
                            statusLabel?.text = "Loading…"
                        }
                    }
                }
            }

            webView.webViewClient = object : WebViewClient() {
                override fun onPageStarted(
                    view: WebView?,
                    pageUrl: String?,
                    favicon: android.graphics.Bitmap?,
                ) {
                    pageFinished = false
                }

                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    Log.d(TAG, "showInteractiveWebView onPageFinished url=$pageUrl")
                    pageFinished = true
                    pollRunnable?.let { mainHandler.removeCallbacks(it) }
                    pollRunnable = object : Runnable {
                        override fun run() {
                            if (resultSent) return
                            probe()
                            if (!resultSent) mainHandler.postDelayed(this, 1_500)
                        }
                    }
                    mainHandler.postDelayed(pollRunnable!!, 500)
                }

                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): Boolean = false
            }

            // While loading, only occupy the reader's read-bar height.
            showCompactWebView(webView)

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
        // Serialize requests — see FetchRequest.
        fetchQueue.addLast(FetchRequest(url, refererUrl, result))
        if (activeFetch == null) runNextFetch()
    }

    private fun runNextFetch() {
        val request = fetchQueue.pollFirst() ?: return
        activeFetch = request
        fetchWithWebViewInternal(request)
    }

    private fun fetchWithWebViewInternal(request: FetchRequest) {
        val url = request.url
        val refererUrl = request.refererUrl
        val result = request.result
        Log.d(TAG, "fetchWithWebView START url=$url referer=${refererUrl ?: "(none)"}")
        beginWebViewTask()
        mainHandler.post {
            val wv = ensureWebView()
            // While loading the WebView only occupies the height of the reader's
            // read bar. It is expanded to fullscreen when the page needs user
            // interaction (verification) or exposes no readable content, and
            // collapses back to the strip once content is available.
            showCompactWebView(wv)

            var resultSent = false
            var cfDialog: Dialog? = null
            var cfStatusLabel: TextView? = null
            var cfDoneBtn: Button? = null
            var pageLoads = 0
            var pageFinished = false
            var pageFinishedAt = 0L
            var fullscreen = false
            // True while we are deliberately shrinking the fullscreen dialog
            // back into the compact strip, so dismissal does not park the
            // WebView in the hidden container.
            var collapsingToCompact = false
            // Repeating poller used for CSR/PWA sites whose article body is
            // injected by JS after onPageFinished. We keep probing every 2s
            // until the content is ready, a CF challenge appears, or the
            // result is sent.
            var pollRunnable: Runnable? = null
            var timeoutRunnable: Runnable? = null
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
                timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                timeoutRunnable = null
                cfDialog?.dismiss()
                cfDialog = null
                cfStatusLabel = null
                cfDoneBtn = null
                hideCompactWebView(wv)
                if (html != null) {
                    Log.d(TAG, "fetchWithWebView SUCCESS finalUrl=$finalUrl htmlLen=${html.length}")
                } else {
                    Log.w(TAG, "fetchWithWebView FAILED (null) url=$url")
                }
                result.success(
                    if (html != null) mapOf("html" to html, "finalUrl" to finalUrl)
                    else null,
                )
                endWebViewTask()
                activeFetch = null
                mainHandler.post { runNextFetch() }
            }

            fun extractAndSend() {
                if (resultSent) return
                wv.evaluateJavascript("(document.documentElement.outerHTML)") { raw ->
                    sendResult(decodeJsString(raw), wv.url ?: url)
                }
            }

            /**
             * Expands the WebView from the compact strip into a fullscreen
             * dialog so the user can see and interact with the page (Cloudflare
             * verification, login wall, JS-only shell, ...).
             */
            fun expandForManualInteraction(statusText: String) {
                if (cfDialog != null || resultSent) return
                fullscreen = true
                // Move the WebView out of the compact strip into the dialog.
                (wv.parent as? ViewGroup)?.removeView(wv)
                compactContainer?.visibility = ViewGroup.GONE
                Log.i(TAG, "Fullscreen interaction dialog SHOWN — $statusText")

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
                    text = statusText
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
                        extractAndSend()
                    }
                }

                dialog.setOnCancelListener {
                    Log.w(TAG, "CF dialog CANCELLED (back button) url=$url")
                    sendResult(null, url)
                }
                dialog.setOnDismissListener {
                    val wasCollapsing = collapsingToCompact
                    collapsingToCompact = false
                    cfDialog = null
                    cfStatusLabel = null
                    cfDoneBtn = null
                    // sendResult() parks the WebView itself; only do it here
                    // when the dialog was closed without a result and we are
                    // not intentionally collapsing back to the compact strip.
                    if (!resultSent && !wasCollapsing) hideCompactWebView(wv)
                }

                dialog.setContentView(root)
                dialog.window?.setLayout(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                )
                dialog.show()
                dialog.window?.addFlags(
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
                )
            }

            /**
             * Shrinks the fullscreen dialog back into the compact strip and
             * re-attaches the WebView to it. Called when the page starts
             * exposing valid readable content again.
             */
            fun collapseToCompact() {
                val openDialog = cfDialog ?: return
                if (!openDialog.isShowing) return
                Log.d(TAG, "Page readable again — collapsing WebView to compact strip")
                fullscreen = false
                collapsingToCompact = true
                (wv.parent as? ViewGroup)?.removeView(wv)
                openDialog.dismiss()
                cfDialog = null
                cfStatusLabel = null
                cfDoneBtn = null
                showCompactWebView(wv)
            }

            fun checkPage() {
                if (resultSent) return
                // Guard against rapid-fire calls - enforce minimum 1.2s between calls
                val now = System.currentTimeMillis()
                if (now - lastCheckPageTime < 1200) {
                    Log.d(TAG, "checkPage skipped (too frequent, ${now - lastCheckPageTime}ms since last)")
                    return
                }
                lastCheckPageTime = now
                wv.evaluateJavascript(pageProbeJs) { value ->
                    val decoded = decodeJsString(value)
                    Log.d(TAG, "checkPage probe -> $decoded (url=${wv.url})")
                    when {
                        decoded == null -> Unit
                        decoded == "cf" -> {
                            // Verification required. Expand the compact strip to
                            // fullscreen so the user can interact; the header
                            // bar (status + Done) is only built from here on.
                            if (cfDialog == null) {
                                Log.i(TAG, "checkPage detected CF challenge")
                                expandForManualInteraction(
                                    "Complete verification to continue…",
                                )
                            } else {
                                cfStatusLabel?.text = "Complete the verification to continue…"
                            }
                        }
                        decoded.startsWith("ready:") -> {
                            // Enough readable content: this is a real article.
                            // Collapse back to the minimal strip first, then
                            // extract the HTML and hide the WebView. Covers
                            // normal articles AND ROT13-obfuscated chapters
                            // (decoded on the Dart side).
                            val words = decoded.substringAfter(':').toIntOrNull() ?: 0
                            Log.d(TAG, "checkPage ready ($words words) — auto-extracting HTML")
                            pollRunnable?.let { mainHandler.removeCallbacks(it) }
                            pollRunnable = null
                            collapseToCompact()
                            extractAndSend()
                        }
                        pageFinished && cfResourcesSeen &&
                            decoded.startsWith("loading:") &&
                            ((decoded.substringAfter(':').toIntOrNull() ?: 0) < 50) -> {
                            // A genuine CF challenge resource was requested and
                            // the page has no readable article text — surface it.
                            if (cfDialog == null) {
                                Log.i(TAG, "checkPage CF resource + short page — expanding to fullscreen")
                                expandForManualInteraction(
                                    "Complete verification to continue…",
                                )
                            }
                        }
                        pageFinished && decoded.startsWith("loading:") &&
                            System.currentTimeMillis() - pageFinishedAt >= SHORT_PAGE_GRACE_MS -> {
                            // The page finished loading but still exposes too
                            // little readable text (login wall, JS-only shell,
                            // unknown challenge, ...). Expand to fullscreen so
                            // the user can see and interact with the page.
                            val words = decoded.substringAfter(':').toIntOrNull() ?: 0
                            if (cfDialog == null) {
                                Log.i(
                                    TAG,
                                    "checkPage short page ($words words < $MIN_READABLE_WORDS) — expanding to fullscreen",
                                )
                                expandForManualInteraction(
                                    "No readable article content yet — interact with the page, then tap Done.",
                                )
                            }
                        }
                        else -> Log.d(TAG, "checkPage waiting ($decoded) — url=${wv.url}")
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
                    pageFinished = false
                    Log.d(TAG, "onPageStarted (#$pageLoads) url=$pageUrl")
                }

                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    Log.d(TAG, "onPageFinished (#$pageLoads) url=$pageUrl title=${view?.title}")
                    pageFinished = true
                    pageFinishedAt = System.currentTimeMillis()
                    // Cancel any existing poller to prevent multiple pollers running simultaneously
                    pollRunnable?.let { mainHandler.removeCallbacks(it) }
                    pollRunnable = null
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
                        expandForManualInteraction(
                            "Complete verification to continue…",
                        )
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
                                expandForManualInteraction(
                                    "Complete verification to continue…",
                                )
                            }
                        }
                    }
                    // Start a repeating poller. While the page is loading (or
                    // not readable yet) it stays in the compact strip; once it
                    // exposes at least MIN_READABLE_WORDS the HTML is extracted
                    // and the WebView is hidden. Verification / non-readable
                    // pages are expanded to fullscreen for manual interaction
                    // and collapse back to the strip when content appears.
                    pollRunnable = object : Runnable {
                        override fun run() {
                            if (resultSent) return
                            checkPage()
                            if (!resultSent) {
                                mainHandler.postDelayed(this, 2_000)
                            }
                        }
                    }
                    mainHandler.postDelayed(pollRunnable!!, 1_500)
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
                            // Do NOT pop the fullscreen dialog here — the page may
                            // still be loading. checkPage() decides whether the
                            // page needs user interaction once it has finished.
                        }
                    }
                    return null
                }

                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): Boolean {
                    val reqUrl = request?.url?.toString() ?: ""
                    // Never block navigation: Cloudflare solves by navigating
                    // (redirects / challenge endpoints). Blocking those would
                    // leave the WebView stuck on the same chapter forever.
                    Log.d(TAG, "shouldOverrideUrlLoading url=$reqUrl")
                    return false
                }
            }

            // Give up after 60 s when the page never becomes readable, unless
            // the user is actively interacting with a fullscreen page. The
            // extension is bounded so a forgotten dialog cannot keep the fetch
            // (and the screen) alive forever.
            var fullscreenWaitExtensions = 0
            fun scheduleTimeout() {
                timeoutRunnable = object : Runnable {
                    override fun run() {
                        if (resultSent) return
                        if (fullscreen && fullscreenWaitExtensions < 5) {
                            // User is interacting — keep waiting.
                            fullscreenWaitExtensions++
                            Log.d(
                                TAG,
                                "fetchWithWebView timeout extended (fullscreen) #$fullscreenWaitExtensions",
                            )
                            scheduleTimeout()
                            return
                        }
                        Log.w(
                            TAG,
                            if (fullscreen) "fetchWithWebView TIMEOUT (fullscreen wait exceeded) url=$url"
                            else "fetchWithWebView TIMEOUT (no content) url=$url",
                        )
                        sendResult(null, wv.url ?: url)
                    }
                }
                mainHandler.postDelayed(timeoutRunnable!!, 60_000)
            }
            scheduleTimeout()

            val headers = mutableMapOf<String, String>()
            if (!refererUrl.isNullOrBlank()) headers["Referer"] = refererUrl.trim()
            Log.d(TAG, "fetchWithWebView loadUrl url=$url headers=${headers.keys}")
            wv.stopLoading()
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
