package to.atla.link

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.util.concurrent.Executor

private class FakeTransport(vararg replies: Any) : Transport {
    private val q = ArrayDeque(replies.toList())
    val bodies = ArrayList<JSONObject>()
    val headers = ArrayList<Map<String, String>>()
    val urls = ArrayList<String>()
    override fun post(url: String, headers: Map<String, String>, body: String): Reply {
        urls.add(url); this.headers.add(headers); bodies.add(JSONObject(body))
        return when (val r = q.removeFirstOrNull() ?: Reply(404, emptyMap(), "")) {
            is IOException -> throw r
            is Reply -> r
            else -> error("bad fake")
        }
    }
}

private class MemStore : KeyValueStore {
    val s = HashMap<String, String>()
    val b = HashMap<String, Boolean>()
    override fun getString(key: String) = s[key]
    override fun putString(key: String, value: String?) { if (value == null) s.remove(key) else s[key] = value }
    override fun getBoolean(key: String) = b[key] ?: false
    override fun putBoolean(key: String, value: Boolean) { b[key] = value }
}

private fun ok(slug: String = "winter", match: String = "direct") = Reply(200, emptyMap(),
    """{"slug":"$slug","params":{"screen":"paywall"},"match":"$match","linkId":"f4ef43c1-2c72-49ad-8516-b9a7e5c35c64"}""")

private const val SAMPLE_T = "Ab3_-xYz09QwErTy"
private const val REFERRER = "utm_source=instagram&utm_medium=social&atla_t=$SAMPLE_T"

class CoreTest {
    private val direct = Executor { it.run() }
    private var clock = 1_800_000_000_000L

    private fun core(t: Transport, store: KeyValueStore = MemStore(), hosts: List<String> = emptyList()) =
        Core(Config("atla_pk_test_AAAAAAAAAAAAAAAAAAAAAAAA_AAAAAA", "https://api.example.test/v1/", "android", "1.0.0", hosts),
            t, store, direct, direct, sleep = {}, now = { clock })

    @Test fun directOpenSendsContractAndDelivers() {
        val t = FakeTransport(ok())
        val c = core(t)
        val got = ArrayList<AtlaDeepLink>()
        c.setHandler { got.add(it) }
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        assertEquals("https://api.example.test/v1/deeplink/resolve", t.urls[0])
        assertEquals("https://myapp.atla.mobile/winter", t.bodies[0].getString("url"))
        assertEquals("android", t.bodies[0].getString("platform"))
        assertEquals("1.0.0", t.bodies[0].getString("sdkVersion"))
        assertEquals("Bearer atla_pk_test_AAAAAAAAAAAAAAAAAAAAAAAA_AAAAAA", t.headers[0]["Authorization"])
        assertEquals(listOf(AtlaDeepLink("winter", mapOf("screen" to "paywall"), AtlaDeepLink.Match.DIRECT, "f4ef43c1-2c72-49ad-8516-b9a7e5c35c64")), got)
        assertEquals("/winter", got[0].path)
        assertFalse(got[0].isFirstOpen)
    }

    @Test fun repeatWithinWindowIsIgnoredLaterOpenResolves() {
        val t = FakeTransport(ok(), ok())
        val c = core(t)
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        assertEquals(1, t.bodies.size)
        clock += 10_000
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        assertEquals(2, t.bodies.size)
    }

    @Test fun inFlightDuplicateIsIgnored() {
        val pending = ArrayList<Runnable>()
        val t = FakeTransport(ok(), ok())
        val c = Core(Config("k", "https://api.example.test/v1", "android", "1.0.0", emptyList()), t, MemStore(), Executor { pending.add(it) }, direct,
            sleep = {}, now = { clock })
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        assertEquals("onCreate + onNewIntent for the same open → one request", 1, pending.size)
        pending.forEach { it.run() }
        assertEquals(1, t.bodies.size)
    }

    @Test fun retriesServerErrorsNotClientErrors() {
        val t = FakeTransport(Reply(503, emptyMap(), ""), Reply(429, mapOf("retry-after" to "2"), ""), ok())
        var out: Outcome? = null
        core(t).submit(Signal.Url("https://myapp.atla.mobile/winter")) { out = it }
        assertEquals(Outcome.MATCHED, out)
        assertEquals(3, t.bodies.size)

        val t2 = FakeTransport(Reply(404, emptyMap(), ""), ok())
        core(t2).submit(Signal.Url("https://myapp.atla.mobile/missing")) { out = it }
        assertEquals(Outcome.NO_MATCH, out)
        assertEquals(1, t2.bodies.size)
    }

    @Test fun offlineQueuesThenFlushDelivers() {
        val store = MemStore()
        val t = FakeTransport(IOException(), IOException(), IOException(), IOException())
        val c = core(t, store)
        c.submit(Signal.Referrer(REFERRER))
        assertEquals(4, t.bodies.size)
        assertEquals(1, c.queuedCount())

        val t2 = FakeTransport(ok(match = "referrer"))
        val c2 = core(t2, store)
        val got = ArrayList<AtlaDeepLink>()
        c2.setHandler { got.add(it) }
        c2.flush()
        assertEquals(REFERRER, t2.bodies[0].getString("installReferrer"))
        assertEquals(AtlaDeepLink.Match.REFERRER, got.single().match)
        assertTrue(got.single().isFirstOpen)
        assertEquals(0, c2.queuedCount())
    }

    @Test fun queueExpires() {
        val store = MemStore()
        core(FakeTransport(IOException(), IOException(), IOException(), IOException()), store).submit(Signal.Url("https://myapp.atla.mobile/winter"))
        clock += 25L * 3600 * 1000
        val t2 = FakeTransport(ok())
        core(t2, store).flush()
        assertEquals(0, t2.bodies.size)
    }

    @Test fun handlerGetsEarlierLinks() {
        val c = core(FakeTransport(ok()))
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        val got = ArrayList<AtlaDeepLink>()
        c.setHandler { got.add(it) }
        assertEquals("winter", got.single().slug)
    }

    @Test fun firstOpenReadsReferrerOnce() {
        val store = MemStore()
        val t = FakeTransport(ok(match = "referrer"))
        var reads = 0
        val fetch: ((String?) -> Unit) -> Unit = { reads++; it(REFERRER) }
        core(t, store).firstOpen(fetch)
        core(t, store).firstOpen(fetch)
        assertEquals(1, reads)
        assertEquals(1, t.bodies.size)
    }

    @Test fun firstOpenSkipsOrganicAndDirect() {
        val t = FakeTransport(ok(), ok())
        core(t).firstOpen { it("utm_source=google-play&utm_medium=organic") }
        assertEquals(0, t.bodies.size)
        val c = core(t)
        c.submit(Signal.Url("https://myapp.atla.mobile/winter"))
        var read = false
        c.firstOpen { read = true; it(REFERRER) }
        assertFalse("opened by an App Link — no referrer read", read)
    }

    @Test fun tokenAndHosts() {
        assertEquals(SAMPLE_T, Token.fromReferrer(REFERRER))
        assertEquals(SAMPLE_T, Token.fromReferrer(SAMPLE_T))
        assertNull(Token.fromReferrer("atla_t=short"))
        assertNull(Token.fromReferrer("utm_source=google-play"))
        val c = core(FakeTransport(), hosts = listOf("myapp.atla.mobile"))
        assertTrue("host match is case-insensitive", c.acceptsUrl("https", "MYAPP.atla.mobile"))
        assertFalse(c.acceptsUrl("http", "myapp.atla.mobile"))
        assertFalse(c.acceptsUrl("https", "other.atla.mobile"))
    }

    @Test fun parseEmptyParams() {
        val l = AtlaDeepLink.parse("""{"slug":"x","params":{},"match":"referrer","linkId":"id"}""")!!
        assertEquals(emptyMap<String, String>(), l.params)
        assertNull(AtlaDeepLink.parse("""{"slug":"x","params":{},"match":"weird","linkId":"id"}"""))
    }
}
