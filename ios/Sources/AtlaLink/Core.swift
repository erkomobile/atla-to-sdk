// AtlaLink — resolve engine: one request per signal (coalescing), duplicate guard, retry with backoff, offline queue, first-open clipboard check,
// handler buffering. No UIKit here (tested on macOS); the pasteboard is behind `PasteboardReading`.
import Foundation

struct Config: Sendable {
    var key: String
    var baseURL: URL
    var platform: String
    var sdkVersion: String
    var clipboard: AtlaLink.ClipboardMode
    var clearClipboardAfterMatch: Bool
    var linkHosts: [String]
    var isNewInstall: Bool = true
    var maxAttempts: Int = 4
    var baseDelay: Double = 1.0
    var duplicateWindow: TimeInterval = 3
    var queueLimit: Int = 10
    var queueTTL: TimeInterval = 24 * 3600
}

/// Reads the system pasteboard. Implementations must not trigger a paste prompt unless a probable web URL is there.
protocol PasteboardReading: Sendable {
    @MainActor func probableURLString() async -> String?
    /// Pattern detection only — never shows a prompt, never reads the content.
    @MainActor func hasProbableURL() async -> Bool
    /// The user just pasted: remember the current pasteboard (only if it holds a probable web URL), so `clear` can remove it after a match.
    @MainActor func markPasted() async
    @MainActor func clear(ifEquals s: String)
}

enum Outcome: Sendable, Equatable {
    case matched(AtlaDeepLink)
    case noMatch      // 400 / 401 / 403 / 404 — permanent, not retried
    case retryLater   // network / 429 / 5xx after all attempts
}

actor Core {
    static let firstOpenKey = "atlalink.firstOpenChecked"
    static let queueKey = "atlalink.pending"

    let config: Config
    private let transport: Transport
    private let store: KeyValueStore
    private let sleep: @Sendable (Double) async -> Void
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    private var handler: (@MainActor @Sendable (AtlaDeepLink) -> Void)?
    private var buffered: [AtlaDeepLink] = []
    private var inFlight: [String: Task<Outcome, Never>] = [:]
    private var recent: [String: (at: Date, link: AtlaDeepLink)] = [:]
    private var directSeen = false
    /// The first-open check has not run in an earlier launch.
    private let firstLaunch: Bool
    /// The pasteboard was checked (or a paste was handled) in this launch.
    private var checked = false
    private(set) var requestCount = 0

    init(config: Config, transport: Transport, store: KeyValueStore,
         sleep: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         now: @escaping @Sendable () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.config = config
        self.transport = transport
        self.store = store
        self.sleep = sleep
        self.now = now
        self.log = log
        self.firstLaunch = !store.bool(forKey: Self.firstOpenKey)
    }

    // MARK: handler

    func setHandler(_ h: @escaping @MainActor @Sendable (AtlaDeepLink) -> Void) {
        handler = h
        let pending = buffered
        buffered = []
        for l in pending { Task { @MainActor in h(l) } }
    }

    private func deliver(_ link: AtlaDeepLink) {
        if let h = handler {
            Task { @MainActor in h(link) }
        } else {
            buffered.append(link)
            if buffered.count > 5 { buffered.removeFirst(buffered.count - 5) }
        }
    }

    // MARK: resolve

    /// One result per signal: concurrent calls share the request; a repeat within `duplicateWindow` returns the same link
    /// without a new request or a second delivery.
    @discardableResult
    func resolve(_ s: Signal) async -> Outcome {
        if case .url = s { directSeen = true }
        if let t = inFlight[s.key] { return await t.value }
        if let r = recent[s.key], now().timeIntervalSince(r.at) < config.duplicateWindow { return .matched(r.link) }
        let task = Task { await self.perform(s) }
        inFlight[s.key] = task
        let out = await task.value
        inFlight[s.key] = nil
        recent = recent.filter { now().timeIntervalSince($0.value.at) < config.duplicateWindow }
        switch out {
        case .matched(let l):
            recent[s.key] = (now(), l)
            log("matched /\(l.slug) (\(l.match.rawValue)), \(l.params.count) params" + (handler == nil ? " — kept until onLink is set" : ""))
            deliver(l)
        case .retryLater:
            enqueue(s)
            log("resolve \(s.logName): kept, retried when the network is back or on the next launch")
        case .noMatch: log("resolve \(s.logName): no match")
        }
        return out
    }

    private func perform(_ s: Signal) async -> Outcome {
        guard let body = try? JSONSerialization.data(withJSONObject: s.body(platform: config.platform, sdkVersion: config.sdkVersion)) else { return .noMatch }
        let url = config.baseURL.appendingPathComponent("deeplink").appendingPathComponent("resolve")
        let headers = ["Authorization": "Bearer " + config.key, "Content-Type": "application/json", "Accept": "application/json",
                       "User-Agent": "AtlaLink-iOS/" + config.sdkVersion]
        var delay = config.baseDelay
        for attempt in 1...max(1, config.maxAttempts) {
            requestCount += 1
            var wait = delay
            do {
                let r = try await transport.post(url, headers: headers, body: body)
                log("resolve \(s.logName): HTTP \(r.status), attempt \(attempt)")
                switch r.status {
                case 200:
                    if let l = try? JSONDecoder().decode(AtlaDeepLink.self, from: r.body) { return .matched(l) }
                    return .noMatch
                case 400, 401, 403, 404, 405, 413, 415:
                    return .noMatch
                default: // 0, 408, 429, 5xx
                    if let ra = r.headers["retry-after"], let sec = Double(ra) { wait = min(max(sec, delay), 30) }
                }
            } catch {
                log("resolve \(s.logName): no connection (\((error as NSError).code)), attempt \(attempt)") // offline, timeout, DNS… — retried
            }
            if attempt < config.maxAttempts {
                await sleep(wait)
                delay = min(delay * 2, 16)
            }
        }
        return .retryLater
    }

    // MARK: offline queue

    private struct Pending: Codable { let signal: Signal; let at: Date }

    private func loadQueue() -> [Pending] {
        guard let d = store.data(forKey: Self.queueKey), let q = try? JSONDecoder().decode([Pending].self, from: d) else { return [] }
        return q.filter { now().timeIntervalSince($0.at) < config.queueTTL }
    }

    private func saveQueue(_ q: [Pending]) {
        store.set(q.isEmpty ? nil : try? JSONEncoder().encode(q), forKey: Self.queueKey)
    }

    private func enqueue(_ s: Signal) {
        var q = loadQueue().filter { $0.signal != s }
        q.append(Pending(signal: s, at: now()))
        saveQueue(Array(q.suffix(config.queueLimit)))
    }

    func queuedCount() -> Int { loadQueue().count }

    /// Retries queued signals (on configure and when the network comes back). Failing ones go back to the queue.
    func flush() async {
        let q = loadQueue()
        saveQueue([])
        for p in q { await resolve(p.signal) }
    }

    // MARK: first open

    /// First launch only, once: if no Universal Link opened the app, look at the pasteboard for a link copied by the download page.
    /// `requested` = the app called `checkClipboard()`; in `onDemand` mode the automatic call at launch leaves the check open for it until the app is closed.
    @discardableResult
    func firstOpen(pasteboard: PasteboardReading?, requested: Bool = false) async -> Outcome {
        if !firstLaunch || checked { return .noMatch }
        store.set(true, forKey: Self.firstOpenKey) // first launch only, in every mode — also when the app never asks
        if config.isNewInstall, config.clipboard == .onDemand, !requested { return .noMatch }
        if config.clipboard != .manual { checked = true }
        guard config.isNewInstall, !directSeen, config.clipboard == .automatic || config.clipboard == .onDemand, let pb = pasteboard else { return .noMatch }
        guard let raw = await pb.probableURLString(), let candidate = Token.clipboardCandidate(raw, hosts: config.linkHosts) else { return .noMatch }
        let out = await resolve(.clipboard(candidate))
        if case .matched = out, config.clearClipboardAfterMatch {
            await pb.clear(ifEquals: raw)
        }
        return out
    }

    /// Manual mode (UIPasteControl / paste button): the app passes what the user pasted.
    func pasted(_ raw: String, pasteboard: PasteboardReading? = nil) async -> Outcome {
        checked = true
        guard let candidate = Token.clipboardCandidate(raw, hosts: config.linkHosts) else {
            log("pasted text is not an atla.to first-open link")
            return .noMatch
        }
        if config.clearClipboardAfterMatch { await pasteboard?.markPasted() }
        let out = await resolve(.clipboard(candidate))
        if case .matched = out, config.clearClipboardAfterMatch { await pasteboard?.clear(ifEquals: raw) }
        return out
    }

    /// True only while a first-open link is still possible: first launch, new install, not opened by a link, not checked yet, probable web URL there.
    func hasPendingInstallLink(pasteboard: PasteboardReading?) async -> Bool {
        guard firstLaunch, config.isNewInstall, config.clipboard != .off, !directSeen, !checked, let pb = pasteboard else { return false }
        let found = await pb.hasProbableURL()
        return found && !directSeen && !checked
    }
}
