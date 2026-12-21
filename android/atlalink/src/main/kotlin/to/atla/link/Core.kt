// AtlaLink — resolve engine (pure JVM, no Android imports — unit-tested): one request per signal, duplicate guard, retry with backoff, offline queue,
// first-open Install Referrer, callback buffering. Same behaviour as the iOS SDK (ios/Sources/AtlaLink/Core.swift).
package to.atla.link

import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.util.concurrent.Executor

/** What the SDK sends to POST /v1/deeplink/resolve (exactly one of url / installReferrer). */
internal sealed class Signal {
    abstract val key: String
    abstract fun body(platform: String, sdkVersion: String): JSONObject

    data class Url(val url: String) : Signal() {
        override val key get() = "u:$url"
        override fun body(platform: String, sdkVersion: String) =
            JSONObject().put("url", url).put("platform", platform).put("sdkVersion", sdkVersion)
    }

    data class Referrer(val referrer: String) : Signal() {
        override val key get() = "r:$referrer"
        override fun body(platform: String, sdkVersion: String) =
            JSONObject().put("installReferrer", referrer).put("platform", platform).put("sdkVersion", sdkVersion)
    }
}

internal data class Reply(val status: Int, val headers: Map<String, String>, val body: String)

internal interface Transport {
    @Throws(IOException::class)
    fun post(url: String, headers: Map<String, String>, body: String): Reply
}

/** Persistent flags + offline queue. Only the signal (link URL or referrer with a one-time token) and a timestamp — no personal data. */
internal interface KeyValueStore {
    fun getString(key: String): String?
    fun putString(key: String, value: String?)
    fun getBoolean(key: String): Boolean
    fun putBoolean(key: String, value: Boolean)
}

internal data class Config(
    val key: String,
    val baseUrl: String,
    val platform: String,
    val sdkVersion: String,
    val linkHosts: List<String>,
    val maxAttempts: Int = 4,
    val baseDelayMs: Long = 1000,
    val duplicateWindowMs: Long = 3000,
    val queueLimit: Int = 10,
    val queueTtlMs: Long = 24L * 3600 * 1000,
)

internal enum class Outcome { MATCHED, NO_MATCH, RETRY_LATER }

internal object Token {
    const val PARAM = "atla_t"
    private val re = Regex("^[A-Za-z0-9_-]{16}$")

    fun isToken(s: String) = re.matches(s)

    /** Install Referrer string `utm_source=…&atla_t={token}` (added by the atla.to link) — token or null. */
    fun fromReferrer(referrer: String): String? {
        val r = referrer.trim()
        if (isToken(r)) return r
        return r.removePrefix("?").split('&').firstNotNullOfOrNull { part ->
            val i = part.indexOf('=')
            if (i > 0 && part.substring(0, i) == PARAM) java.net.URLDecoder.decode(part.substring(i + 1), "UTF-8").takeIf { isToken(it) } else null
        }
    }
}

internal class Core(
    val config: Config,
    private val transport: Transport,
    private val store: KeyValueStore,
    private val worker: Executor,
    private val main: Executor,
    private val sleep: (Long) -> Unit = { Thread.sleep(it) },
    private val now: () -> Long = { System.currentTimeMillis() },
) {
    companion object {
        const val FIRST_OPEN_KEY = "atlalink.firstOpenChecked"
        const val QUEUE_KEY = "atlalink.pending"
    }

    private val lock = Any()
    private var handler: ((AtlaDeepLink) -> Unit)? = null
    private val buffered = ArrayList<AtlaDeepLink>()
    private val inFlight = HashSet<String>()
    private val recent = HashMap<String, Long>()
    @Volatile private var directSeen = false
    @Volatile var requestCount = 0
        private set

    fun setHandler(h: (AtlaDeepLink) -> Unit) {
        val pending: List<AtlaDeepLink>
        synchronized(lock) {
            handler = h
            pending = ArrayList(buffered)
            buffered.clear()
        }
        pending.forEach { l -> main.execute { h(l) } }
    }

    private fun deliver(link: AtlaDeepLink) {
        val h = synchronized(lock) {
            handler ?: run {
                buffered.add(link)
                while (buffered.size > 5) buffered.removeAt(0)
                null
            }
        }
        if (h != null) main.execute { h(link) }
    }

    /** One result per signal: a call while the same signal is in flight, or within the duplicate window after a match, is ignored. */
    fun submit(s: Signal, done: ((Outcome) -> Unit)? = null) {
        if (s is Signal.Url) directSeen = true
        synchronized(lock) {
            val t = now()
            recent.entries.removeAll { t - it.value >= config.duplicateWindowMs }
            if (s.key in inFlight || recent.containsKey(s.key)) {
                done?.invoke(Outcome.NO_MATCH)
                return
            }
            inFlight.add(s.key)
        }
        worker.execute {
            val (out, link) = perform(s)
            synchronized(lock) {
                inFlight.remove(s.key)
                if (out == Outcome.MATCHED) recent[s.key] = now()
            }
            when (out) {
                Outcome.MATCHED -> deliver(link!!)
                Outcome.RETRY_LATER -> enqueue(s)
                Outcome.NO_MATCH -> Unit
            }
            done?.invoke(out)
        }
    }

    private fun perform(s: Signal): Pair<Outcome, AtlaDeepLink?> {
        val url = config.baseUrl.trimEnd('/') + "/deeplink/resolve"
        val headers = mapOf("Authorization" to "Bearer ${config.key}", "Content-Type" to "application/json", "Accept" to "application/json",
            "User-Agent" to "AtlaLink-Android/${config.sdkVersion}")
        val body = s.body(config.platform, config.sdkVersion).toString()
        var delay = config.baseDelayMs
        for (attempt in 1..maxOf(1, config.maxAttempts)) {
            requestCount++
            var wait = delay
            try {
                val r = transport.post(url, headers, body)
                when (r.status) {
                    200 -> return AtlaDeepLink.parse(r.body)?.let { Outcome.MATCHED to it } ?: (Outcome.NO_MATCH to null)
                    400, 401, 403, 404, 405, 413, 415 -> return Outcome.NO_MATCH to null
                    else -> r.headers["retry-after"]?.toLongOrNull()?.let { wait = minOf(maxOf(it * 1000, delay), 30_000) }
                }
            } catch (e: IOException) {
                // offline / timeout — retried
            }
            if (attempt < config.maxAttempts) {
                sleep(wait)
                delay = minOf(delay * 2, 16_000)
            }
        }
        return Outcome.RETRY_LATER to null
    }

    // offline queue ────────────────────────────────────────────────────────────────────────────────

    private fun loadQueue(): List<Pair<Signal, Long>> {
        val raw = store.getString(QUEUE_KEY) ?: return emptyList()
        return try {
            val a = JSONArray(raw)
            (0 until a.length()).mapNotNull { i ->
                val o = a.getJSONObject(i)
                val at = o.getLong("at")
                val sig = when (o.getString("k")) {
                    "u" -> Signal.Url(o.getString("v"))
                    "r" -> Signal.Referrer(o.getString("v"))
                    else -> null
                }
                if (sig == null || now() - at >= config.queueTtlMs) null else sig to at
            }
        } catch (e: Exception) {
            emptyList()
        }
    }

    private fun saveQueue(q: List<Pair<Signal, Long>>) {
        if (q.isEmpty()) {
            store.putString(QUEUE_KEY, null)
            return
        }
        val a = JSONArray()
        q.forEach { (s, at) ->
            val (k, v) = when (s) {
                is Signal.Url -> "u" to s.url
                is Signal.Referrer -> "r" to s.referrer
            }
            a.put(JSONObject().put("k", k).put("v", v).put("at", at))
        }
        store.putString(QUEUE_KEY, a.toString())
    }

    private fun enqueue(s: Signal) = synchronized(lock) {
        val q = loadQueue().filter { it.first != s } + (s to now())
        saveQueue(q.takeLast(config.queueLimit))
    }

    fun queuedCount(): Int = synchronized(lock) { loadQueue().size }

    /** Retries queued signals (on configure and when the network comes back). Failing ones go back to the queue. */
    fun flush() {
        val q = synchronized(lock) { loadQueue().also { saveQueue(emptyList()) } }
        q.forEach { submit(it.first) }
    }

    // first open ───────────────────────────────────────────────────────────────────────────────────

    /** Once per install: if no App Link opened the app, read the Install Referrer (via [fetch]) and resolve it when it carries a token. */
    fun firstOpen(fetch: ((String?) -> Unit) -> Unit) {
        synchronized(lock) {
            if (store.getBoolean(FIRST_OPEN_KEY)) return
            store.putBoolean(FIRST_OPEN_KEY, true)
        }
        if (directSeen) return
        fetch { referrer ->
            if (referrer != null && !directSeen && Token.fromReferrer(referrer) != null) submit(Signal.Referrer(referrer))
        }
    }

    /** App Link intent data. Only https; when [Config.linkHosts] is set, only those hosts. */
    fun acceptsUrl(scheme: String?, host: String?): Boolean {
        if (scheme?.lowercase() != "https" || host == null) return false
        return config.linkHosts.isEmpty() || host.lowercase() in config.linkHosts
    }
}
