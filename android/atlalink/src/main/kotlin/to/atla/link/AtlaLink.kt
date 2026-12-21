// AtlaLink — public API (Android). One callback ([onLink]) for every way a link reaches the app: App Link (direct) and the first open after a
// Google Play install (Install Referrer). No probabilistic matching.
package to.atla.link

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerStateListener
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executor
import java.util.concurrent.Executors

object AtlaLink {
    /** SDK version sent as `sdkVersion` (shown in atla.to → app → Setup → SDK). */
    const val VERSION: String = BuildConfig.SDK_VERSION

    class Options {
        /** API address. Change only for testing against a staging server. */
        var apiBaseUrl: String = "https://api.atla.to/v1"
        /** Your link host(s), for example `listOf("myapp.atla.mobile")`. Empty = accept any https link (the server still checks the host). */
        var linkHosts: List<String> = emptyList()
        /** Read the Google Play Install Referrer on the first launch. */
        var installReferrer: Boolean = true
    }

    private val lock = Any()
    @Volatile private var core: Core? = null
    private val waiting = ArrayList<(Core) -> Unit>()

    /** Call once in `Application.onCreate`. */
    @JvmStatic
    @JvmOverloads
    fun configure(context: Context, publishableKey: String, options: Options = Options()) {
        val app = context.applicationContext
        val prefs = app.getSharedPreferences("to.atla.link", Context.MODE_PRIVATE)
        val main = Handler(Looper.getMainLooper())
        val c = Core(
            Config(publishableKey, options.apiBaseUrl, "android", VERSION, options.linkHosts.map { it.lowercase() }),
            HttpTransport(), PrefsStore(prefs), Executors.newSingleThreadExecutor(), Executor { main.post(it) },
        )
        val queued: List<(Core) -> Unit>
        synchronized(lock) {
            if (core != null) return
            core = c
            queued = ArrayList(waiting)
            waiting.clear()
        }
        queued.forEach { it(c) }
        c.flush()
        watchNetwork(app, c)
        if (options.installReferrer) {
            main.postDelayed({ c.firstOpen { done -> readReferrer(app, done) } }, 600) // let a cold-start App Link intent arrive first
        }
    }

    /** Register the single link callback (runs on the main thread). Links that arrived earlier are delivered right away. */
    @JvmStatic
    fun onLink(callback: (AtlaDeepLink) -> Unit) {
        withCore { it.setHandler(callback) }
    }

    /**
     * Call from the launcher / App Link activity in `onCreate(…)` and `onNewIntent(…)`. Returns `false` when the intent carries no https link the
     * SDK handles. Calling it twice for the same open is safe — one request, one callback.
     */
    @JvmStatic
    fun handle(intent: Intent?): Boolean {
        val data = intent?.data ?: return false
        if (intent.action != Intent.ACTION_VIEW || data.scheme?.lowercase() != "https" || data.host == null) return false
        val c = core
        if (c != null && !c.acceptsUrl(data.scheme, data.host)) return false
        val url = data.toString()
        withCore { if (it.acceptsUrl(data.scheme, data.host)) it.submit(Signal.Url(url)) }
        return true
    }

    private fun withCore(work: (Core) -> Unit) {
        val c = synchronized(lock) {
            val cur = core
            if (cur == null) waiting.add(work)
            cur
        }
        if (c != null) work(c)
    }

    private fun readReferrer(context: Context, done: (String?) -> Unit) {
        val client = try { InstallReferrerClient.newBuilder(context).build() } catch (e: Exception) { done(null); return }
        try {
            client.startConnection(object : InstallReferrerStateListener {
                override fun onInstallReferrerSetupFinished(code: Int) {
                    val value = if (code == InstallReferrerClient.InstallReferrerResponse.OK) {
                        try { client.installReferrer.installReferrer } catch (e: Exception) { null }
                    } else null
                    try { client.endConnection() } catch (e: Exception) { }
                    done(value)
                }

                override fun onInstallReferrerServiceDisconnected() = Unit
            })
        } catch (e: Exception) {
            done(null)
        }
    }

    private fun watchNetwork(context: Context, c: Core) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        try {
            cm.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    if (c.queuedCount() > 0) c.flush()
                }
            })
        } catch (e: Exception) {
            // ACCESS_NETWORK_STATE removed by the app's manifest merger — queued links are retried on next launch
        }
    }
}

internal class HttpTransport : Transport {
    override fun post(url: String, headers: Map<String, String>, body: String): Reply {
        val conn = URL(url).openConnection() as HttpURLConnection
        try {
            conn.requestMethod = "POST"
            conn.connectTimeout = 10_000
            conn.readTimeout = 10_000
            conn.doOutput = true
            conn.useCaches = false
            headers.forEach { (k, v) -> conn.setRequestProperty(k, v) }
            conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            val status = conn.responseCode
            val stream = if (status >= 400) conn.errorStream else conn.inputStream
            val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() } ?: ""
            val h = HashMap<String, String>()
            conn.headerFields.forEach { (k, v) -> if (k != null && v.isNotEmpty()) h[k.lowercase()] = v[0] }
            return Reply(status, h, text)
        } finally {
            conn.disconnect()
        }
    }
}

internal class PrefsStore(private val p: SharedPreferences) : KeyValueStore {
    override fun getString(key: String): String? = p.getString(key, null)
    override fun putString(key: String, value: String?) { p.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply() }
    override fun getBoolean(key: String): Boolean = p.getBoolean(key, false)
    override fun putBoolean(key: String, value: Boolean) { p.edit().putBoolean(key, value).apply() }
}
