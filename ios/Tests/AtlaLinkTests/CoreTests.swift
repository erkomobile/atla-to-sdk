import XCTest
@testable import AtlaLink

// Fakes ─────────────────────────────────────────────────────────────────────────────────────────────

final class FakeTransport: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [Result<HTTPReply, Error>]
    private(set) var bodies: [[String: String]] = []
    private(set) var headers: [[String: String]] = []
    private(set) var urls: [URL] = []
    var delayNanos: UInt64 = 0

    init(_ replies: [Result<HTTPReply, Error>]) { self.replies = replies }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return bodies.count }

    private func record(_ url: URL, _ headers: [String: String], _ body: Data) -> Result<HTTPReply, Error> {
        lock.lock(); defer { lock.unlock() }
        urls.append(url)
        self.headers.append(headers)
        bodies.append((try? JSONSerialization.jsonObject(with: body) as? [String: String]) ?? [:])
        return replies.isEmpty ? .success(HTTPReply(status: 404, headers: [:], body: Data())) : replies.removeFirst()
    }

    func post(_ url: URL, headers: [String: String], body: Data) async throws -> HTTPReply {
        let r = record(url, headers, body)
        if delayNanos > 0 { try? await Task.sleep(nanoseconds: delayNanos) }
        return try r.get()
    }
}

final class MemStore: KeyValueStore, @unchecked Sendable {
    private var d: [String: Data] = [:]
    private var b: [String: Bool] = [:]
    func data(forKey key: String) -> Data? { d[key] }
    func set(_ data: Data?, forKey key: String) { d[key] = data }
    func bool(forKey key: String) -> Bool { b[key] ?? false }
    func set(_ value: Bool, forKey key: String) { b[key] = value }
}

final class FakePasteboard: PasteboardReading, @unchecked Sendable {
    var content: String?
    var reads = 0
    var cleared = false
    var detections = 0
    private var marked = false
    init(_ c: String?) { content = c }
    @MainActor func probableURLString() async -> String? { reads += 1; return content }
    @MainActor func hasProbableURL() async -> Bool { detections += 1; return content?.hasPrefix("https://") ?? false }
    @MainActor func markPasted() async { marked = content?.hasPrefix("https://") ?? false }
    @MainActor func clear(ifEquals s: String) { if reads == 0 && !marked { return }; if content == s { content = nil; cleared = true } }
}

final class TestClock: @unchecked Sendable {
    var t = Date(timeIntervalSince1970: 1_800_000_000)
}

func ok(_ slug: String = "winter", match: String = "direct", params: [String: String] = ["screen": "paywall"]) -> Result<HTTPReply, Error> {
    let body = try! JSONSerialization.data(withJSONObject: ["slug": slug, "params": params, "match": match, "linkId": "f4ef43c1-2c72-49ad-8516-b9a7e5c35c64"])
    return .success(HTTPReply(status: 200, headers: [:], body: body))
}

func status(_ s: Int, _ h: [String: String] = [:]) -> Result<HTTPReply, Error> { .success(HTTPReply(status: s, headers: h, body: Data())) }

let offline: Result<HTTPReply, Error> = .failure(URLError(.notConnectedToInternet))
let tokenURL = "https://myapp.atla.mobile/winter?atla_t=Ab3_-xYz09QwErTy"

// Tests ─────────────────────────────────────────────────────────────────────────────────────────────

final class CoreTests: XCTestCase {
    private func core(_ t: FakeTransport, store: KeyValueStore = MemStore(), clock: TestClock = TestClock(), mode: AtlaLink.ClipboardMode = .automatic,
                      hosts: [String] = [], newInstall: Bool = true,
                      log: @escaping @Sendable (String) -> Void = { _ in }) -> Core {
        let cfg = Config(key: "atla_pk_test_AAAAAAAAAAAAAAAAAAAAAAAA_AAAAAA", baseURL: URL(string: "https://api.example.test/v1")!, platform: "ios",
                         sdkVersion: "1.0.0", clipboard: mode, clearClipboardAfterMatch: true, linkHosts: hosts, isNewInstall: newInstall)
        return Core(config: cfg, transport: t, store: store, sleep: { _ in }, now: { clock.t }, log: log)
    }

    func testDirectOpenSendsContractAndDecodes() async {
        let t = FakeTransport([ok()])
        let c = core(t)
        let out = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        XCTAssertEqual(out, .matched(AtlaDeepLink(slug: "winter", params: ["screen": "paywall"], match: .direct, linkId: "f4ef43c1-2c72-49ad-8516-b9a7e5c35c64")))
        XCTAssertEqual(t.urls.first?.absoluteString, "https://api.example.test/v1/deeplink/resolve")
        XCTAssertEqual(t.bodies.first, ["url": "https://myapp.atla.mobile/winter", "platform": "ios", "sdkVersion": "1.0.0"])
        XCTAssertEqual(t.headers.first?["Authorization"], "Bearer atla_pk_test_AAAAAAAAAAAAAAAAAAAAAAAA_AAAAAA")
        if case .matched(let l) = out { XCTAssertEqual(l.path, "/winter"); XCTAssertFalse(l.isFirstOpen) }
    }

    func testEmptyParamsDecode() throws {
        let l = try JSONDecoder().decode(AtlaDeepLink.self, from: Data(#"{"slug":"x","params":{},"match":"clipboard","linkId":"id"}"#.utf8))
        XCTAssertEqual(l.params, [:])
        XCTAssertTrue(l.isFirstOpen)
    }

    func testConcurrentCallsShareOneRequestAndRepeatIsIgnored() async {
        let t = FakeTransport([ok(), ok()])
        t.delayNanos = 50_000_000
        let c = core(t)
        async let a = c.resolve(.url("https://myapp.atla.mobile/winter"))
        async let b = c.resolve(.url("https://myapp.atla.mobile/winter"))
        let (ra, rb) = await (a, b)
        XCTAssertEqual(ra, rb)
        XCTAssertEqual(t.calls, 1, "onOpenURL + continueUserActivity for the same open → one request")
        let delivered = expectation(description: "one delivery")
        delivered.assertForOverFulfill = true
        await c.setHandler { _ in delivered.fulfill() }
        let again = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        XCTAssertEqual(again, ra, "a repeat reports the same link")
        XCTAssertEqual(t.calls, 1, "repeat within the duplicate window")
        await fulfillment(of: [delivered], timeout: 2)
    }

    func testRepeatAfterWindowResolvesAgain() async {
        let clock = TestClock()
        let t = FakeTransport([ok(), ok()])
        let c = core(t, clock: clock)
        _ = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        clock.t = clock.t.addingTimeInterval(10)
        _ = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        XCTAssertEqual(t.calls, 2, "a later tap is a new open")
    }

    func testRetriesServerErrorsButNotClientErrors() async {
        let t = FakeTransport([status(503), status(429, ["retry-after": "2"]), ok()])
        let c = core(t)
        let out = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        if case .matched = out {} else { XCTFail("matched after retries") }
        XCTAssertEqual(t.calls, 3)

        let t2 = FakeTransport([status(404), ok()])
        let out2 = await core(t2).resolve(.url("https://myapp.atla.mobile/missing"))
        XCTAssertEqual(out2, .noMatch)
        XCTAssertEqual(t2.calls, 1, "404 is final")
    }

    func testOfflineQueuesAndFlushDelivers() async {
        let store = MemStore()
        let t = FakeTransport([offline, offline, offline, offline])
        let c = core(t, store: store)
        let out = await c.resolve(.clipboard(tokenURL))
        XCTAssertEqual(out, .retryLater)
        XCTAssertEqual(t.calls, 4, "maxAttempts")
        let q = await c.queuedCount()
        XCTAssertEqual(q, 1)

        let t2 = FakeTransport([ok(match: "clipboard")])
        let c2 = core(t2, store: store) // next launch, same storage
        let got = expectation(description: "delivered")
        await c2.setHandler { l in XCTAssertEqual(l.match, .clipboard); got.fulfill() }
        await c2.flush()
        await fulfillment(of: [got], timeout: 2)
        let q2 = await c2.queuedCount()
        XCTAssertEqual(q2, 0)
        XCTAssertEqual(t2.bodies.first?["clipboardToken"], tokenURL)
    }

    func testQueueExpires() async {
        let store = MemStore()
        let clock = TestClock()
        let c = core(FakeTransport([offline, offline, offline, offline]), store: store, clock: clock)
        _ = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        clock.t = clock.t.addingTimeInterval(25 * 3600)
        let t2 = FakeTransport([ok()])
        let c2 = core(t2, store: store, clock: clock)
        await c2.flush()
        XCTAssertEqual(t2.calls, 0, "older than 24 h — dropped")
    }

    func testHandlerReceivesLinksThatArrivedEarlier() async {
        let c = core(FakeTransport([ok()]))
        _ = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        let got = expectation(description: "buffered link")
        await c.setHandler { l in XCTAssertEqual(l.slug, "winter"); got.fulfill() }
        await fulfillment(of: [got], timeout: 2)
    }

    @MainActor
    func testFirstOpenReadsPasteboardOnceAndClears() async {
        let store = MemStore()
        let t = FakeTransport([ok(match: "clipboard")])
        let pb = FakePasteboard(tokenURL)
        let c = core(t, store: store, hosts: ["myapp.atla.mobile"])
        await c.firstOpen(pasteboard: pb)
        XCTAssertEqual(t.bodies.first?["clipboardToken"], tokenURL)
        XCTAssertTrue(pb.cleared)
        pb.content = tokenURL
        await core(t, store: store).firstOpen(pasteboard: pb)
        XCTAssertEqual(pb.reads, 1, "never again after the first launch")
        XCTAssertEqual(t.calls, 1)
    }

    @MainActor
    func testFirstOpenSkipsWhenNoTokenOrDirectOrOtherHost() async {
        let cases: [(String?, AtlaLink.ClipboardMode, [String])] = [
            ("https://example.com/hello", .automatic, []),
            ("https://myapp.atla.mobile/winter?atla_t=short", .automatic, []),
            (tokenURL, .automatic, ["other.atla.mobile"]),
            (tokenURL, .manual, []),
            (tokenURL, .off, []),
            (nil, .automatic, []),
        ]
        for (content, mode, hosts) in cases {
            let t = FakeTransport([ok(match: "clipboard")])
            await core(t, mode: mode, hosts: hosts).firstOpen(pasteboard: FakePasteboard(content))
            XCTAssertEqual(t.calls, 0, "\(String(describing: content)) \(mode)")
        }
        let t = FakeTransport([ok(), ok(match: "clipboard")])
        let pb = FakePasteboard(tokenURL)
        let c = core(t)
        _ = await c.resolve(.url("https://myapp.atla.mobile/winter"))
        await c.firstOpen(pasteboard: pb)
        XCTAssertEqual(pb.reads, 0, "opened by a Universal Link — no pasteboard read")
    }

    func testManualPaste() async {
        let t = FakeTransport([ok(match: "clipboard")])
        let c = core(t, mode: .manual)
        let hit = await c.pasted("  " + tokenURL + "\n")
        if case .matched(let l) = hit { XCTAssertEqual(l.match, .clipboard) } else { XCTFail("matched") }
        XCTAssertEqual(t.bodies.first?["clipboardToken"], tokenURL)
        let other = await c.pasted("hello")
        XCTAssertEqual(other, .noMatch)
        XCTAssertEqual(t.calls, 1)
        let used = await core(FakeTransport([status(404)]), mode: .manual).pasted(tokenURL)
        XCTAssertEqual(used, .noMatch, "used token — the app is told")
        let off = await core(FakeTransport([offline, offline, offline, offline]), mode: .manual).pasted(tokenURL)
        XCTAssertEqual(AtlaLink.ClipboardResult(off), .pending)
    }

    func testResultTimeoutIsPendingAndLateResultIsIgnored() async {
        let r = await AtlaLink.firstResult(timeout: 0.05) { done in
            Task { try? await Task.sleep(nanoseconds: 200_000_000); done(.noMatch) }
        }
        XCTAssertEqual(r, .pending)
        let fast = await AtlaLink.firstResult(timeout: 5) { done in done(.noMatch); done(.pending) }
        XCTAssertEqual(fast, .noMatch)
        try? await Task.sleep(nanoseconds: 250_000_000) // the late call must not resume twice (would crash)
    }

    @MainActor
    func testOnDemandWaitsForTheApp() async {
        let store = MemStore()
        let t = FakeTransport([ok(match: "clipboard")])
        let pb = FakePasteboard(tokenURL)
        let c = core(t, store: store, mode: .onDemand)
        await c.firstOpen(pasteboard: pb)
        XCTAssertEqual(pb.reads, 0, "nothing at launch")
        let out = await c.firstOpen(pasteboard: pb, requested: true)
        if case .matched = out {} else { XCTFail("matched") }
        XCTAssertTrue(pb.cleared)
        let second = await c.firstOpen(pasteboard: pb, requested: true)
        XCTAssertEqual(second, .noMatch)
        XCTAssertEqual(pb.reads, 1, "once per install")
    }

    @MainActor
    func testUpdatingUserIsNeverAsked() async {
        for mode in [AtlaLink.ClipboardMode.automatic, .onDemand] {
            let store = MemStore()
            let pb = FakePasteboard(tokenURL)
            let c = core(FakeTransport([]), store: store, mode: mode, newInstall: false)
            await c.firstOpen(pasteboard: pb)
            await c.firstOpen(pasteboard: pb, requested: true)
            await core(FakeTransport([]), store: store, mode: mode).firstOpen(pasteboard: pb, requested: true) // a later launch
            XCTAssertEqual(pb.reads, 0, "\(mode)")
        }
    }

    @MainActor
    func testPendingInstallLinkNeverReads() async {
        for mode in [AtlaLink.ClipboardMode.manual, .onDemand] {
            let store = MemStore()
            let pb = FakePasteboard(tokenURL)
            let c = core(FakeTransport([ok(match: "clipboard")]), store: store, mode: mode)
            await c.firstOpen(pasteboard: pb) // the automatic call at launch
            let first = await c.hasPendingInstallLink(pasteboard: pb)
            XCTAssertTrue(first, "\(mode)")
            XCTAssertEqual(pb.reads, 0)
        }
        let pb = FakePasteboard(tokenURL)
        let off = await core(FakeTransport([]), mode: .off).hasPendingInstallLink(pasteboard: pb)
        let old = await core(FakeTransport([]), mode: .manual, newInstall: false).hasPendingInstallLink(pasteboard: pb)
        let none = await core(FakeTransport([]), mode: .manual).hasPendingInstallLink(pasteboard: FakePasteboard("hello"))
        XCTAssertFalse(off); XCTAssertFalse(old); XCTAssertFalse(none)
        let direct = core(FakeTransport([ok()]), mode: .manual)
        await direct.resolve(.url("https://myapp.atla.mobile/winter"))
        let d = await direct.hasPendingInstallLink(pasteboard: pb)
        XCTAssertFalse(d, "opened by a link")
    }

    @MainActor
    func testPendingInstallLinkInManualModeSurvivesLaunchCheckAndEndsAfterPasteOrLaunch() async {
        let store = MemStore()
        let pb = FakePasteboard(tokenURL)
        let c = core(FakeTransport([ok(match: "clipboard")]), store: store, mode: .manual)
        await c.firstOpen(pasteboard: pb)
        let a = await c.hasPendingInstallLink(pasteboard: pb)
        XCTAssertTrue(a, "the app may ask later than 0.6 s after launch")
        _ = await c.pasted(tokenURL, pasteboard: pb)
        XCTAssertTrue(pb.cleared, "cleared after a pasted match")
        pb.content = tokenURL
        let b = await c.hasPendingInstallLink(pasteboard: pb)
        XCTAssertFalse(b, "a paste was handled")
        let next = await core(FakeTransport([]), store: store, mode: .manual).hasPendingInstallLink(pasteboard: pb)
        XCTAssertFalse(next, "first launch only")
        XCTAssertEqual(pb.reads, 0)
    }

    @MainActor
    func testOnDemandIsFirstLaunchOnlyEvenIfTheAppNeverChecked() async {
        for pasteFirst in [false, true] {
            let store = MemStore()
            let one = core(FakeTransport([ok(match: "clipboard")]), store: store, mode: .onDemand)
            await one.firstOpen(pasteboard: FakePasteboard(nil)) // the automatic call at launch
            if pasteFirst { _ = await one.pasted(tokenURL) }
            let pb = FakePasteboard("https://example.com/x")
            let two = core(FakeTransport([]), store: store, mode: .onDemand)
            let pending = await two.hasPendingInstallLink(pasteboard: pb)
            XCTAssertFalse(pending, "second launch, pasteFirst=\(pasteFirst)")
            let out = await two.firstOpen(pasteboard: pb, requested: true)
            XCTAssertEqual(out, .noMatch)
            XCTAssertEqual(pb.reads, 0, "no paste prompt days later")
        }
    }

    func testPendingInstallLinkBeforeConfigureReturnsFalse() async {
        let r = await AtlaLink.hasPendingInstallLink()
        XCTAssertFalse(r)
    }

    @MainActor
    func testPasteKeepsClipboardWithoutMatchOrWithoutLink() async {
        let pb = FakePasteboard(tokenURL)
        _ = await core(FakeTransport([status(404)]), mode: .manual).pasted(tokenURL, pasteboard: pb)
        XCTAssertFalse(pb.cleared, "no match")
        let note = FakePasteboard("my note")
        _ = await core(FakeTransport([ok(match: "clipboard")]), mode: .manual).pasted(tokenURL, pasteboard: note)
        XCTAssertEqual(note.content, "my note", "text came from elsewhere — the clipboard is not ours")
    }

    func testDebugLogHasNoSecrets() async {
        final class Lines: @unchecked Sendable { let l = NSLock(); var v: [String] = []; func add(_ s: String) { l.lock(); v.append(s); l.unlock() } }
        let lines = Lines()
        let c = core(FakeTransport([offline, ok(match: "clipboard"), status(404)]), mode: .manual, log: { lines.add($0) })
        _ = await c.pasted(tokenURL)
        _ = await c.resolve(.url("https://myapp.atla.mobile/x?atla_t=Ab3_-xYz09QwErTy"))
        let all = lines.v.joined(separator: "\n")
        XCTAssertTrue(all.contains("HTTP 200") && all.contains("HTTP 404") && all.contains("matched /winter (clipboard)"), all)
        for secret in ["Ab3_-xYz09QwErTy", "atla_pk", "paywall"] { XCTAssertFalse(all.contains(secret), secret) }
    }

    func testPrivacyManifestIsBundledAndValid() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AtlaLink/PrivacyInfo.xcprivacy")
        let p = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: src), format: nil) as? [String: Any])
        XCTAssertEqual(p["NSPrivacyTracking"] as? Bool, false)
        let api = try XCTUnwrap((p["NSPrivacyAccessedAPITypes"] as? [[String: Any]])?.first)
        XCTAssertEqual(api["NSPrivacyAccessedAPITypeReasons"] as? [String], ["CA92.1"])
    }

    func testTokenPattern() {
        XCTAssertTrue(Token.isToken("Ab3_-xYz09QwErTy"))
        XCTAssertFalse(Token.isToken("Ab3_-xYz09QwErT"))
        XCTAssertFalse(Token.isToken("Ab3_-xYz09QwErT="))
        XCTAssertNil(Token.clipboardCandidate("http://myapp.atla.mobile/x?atla_t=Ab3_-xYz09QwErTy", hosts: []), "https only")
        XCTAssertEqual(Token.clipboardCandidate(tokenURL, hosts: ["myapp.atla.mobile"]), tokenURL)
    }
}
