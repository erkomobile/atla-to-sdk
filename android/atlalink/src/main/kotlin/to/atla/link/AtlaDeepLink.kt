// AtlaLink — the link that opened the app (callback contract: path · params · match · linkId).
package to.atla.link

import org.json.JSONObject

/** A resolved atla.to deep link. Delivered once per open to the [AtlaLink.onLink] callback on the main thread. */
data class AtlaDeepLink(
    /** The link's slug, for example `winter`. */
    val slug: String,
    /** Key-value parameters set on the link in atla.to (up to 10). */
    val params: Map<String, String>,
    /** How the link reached the app. */
    val match: Match,
    /** The link's id in atla.to (UUID). */
    val linkId: String,
) {
    enum class Match(val wire: String) {
        /** The installed app was opened by an App Link. */
        DIRECT("direct"),
        /** First open after install from Google Play (Install Referrer). */
        REFERRER("referrer"),
        /** First open after install on iPhone (iOS only — kept for a shared contract). */
        CLIPBOARD("clipboard");

        companion object {
            fun of(s: String): Match? = values().firstOrNull { it.wire == s }
        }
    }

    /** The link's path without the host, for example `/winter`. */
    val path: String get() = "/$slug"

    /** The app was installed from this link (`REFERRER` / `CLIPBOARD`). */
    val isFirstOpen: Boolean get() = match != Match.DIRECT

    internal companion object {
        fun parse(json: String): AtlaDeepLink? = try {
            val o = JSONObject(json)
            val p = o.optJSONObject("params")
            val params = LinkedHashMap<String, String>()
            p?.keys()?.forEach { k -> params[k] = p.optString(k) }
            val m = Match.of(o.getString("match"))
            if (m == null) null else AtlaDeepLink(o.getString("slug"), params, m, o.getString("linkId"))
        } catch (e: Exception) {
            null
        }
    }
}
