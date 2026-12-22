// AtlaLink — public API. One callback (`onLink`) for every way a link reaches the app: Universal Link (direct) and first open after install
// (pasteboard link copied by the atla.to download page). No probabilistic matching.
import Foundation
import Network
import os

public enum AtlaLink {
    /// SDK version sent as `sdkVersion` (shown in atla.to → app → Setup → SDK).
    public static let version = "1.1.0"

    /// First-open pasteboard behaviour (iPhone only).
    public enum ClipboardMode: Sendable {
        /// On the first launch, if no Universal Link opened the app, check the pasteboard once for a link copied by the download page.
        /// iOS shows "Allow Paste" only when a web link is on the pasteboard (checked with `detectPatterns` first, which shows nothing).
        case automatic
        /// Same check as `automatic`, but only when the app calls `AtlaLink.checkClipboard()` — for example after your tracking (ATT) prompt,
        /// so two system prompts never overlap.
        case onDemand
        /// Never read the pasteboard; pass what the user pasted (for example from a `UIPasteControl`) to `AtlaLink.resolvePasted(_:)`.
        case manual
        /// No first-open matching on iPhone.
        case off
    }

    /// What happened to a pasted or checked link. A matched link is also delivered to `onLink` — route it in one place only.
    public enum ClipboardResult: Sendable, Equatable {
        case matched(AtlaDeepLink)
        /// Not an atla.to first-open link, or the token was already used or has expired. Final: continue with your normal flow.
        case noMatch
        /// No answer yet (slow network or offline). The SDK keeps trying; a match arrives later in `onLink`.
        case pending
    }

    public struct Options: Sendable {
        /// API address. Change only for testing against a staging server.
        public var apiBaseURL: URL = URL(string: "https://api.atla.to/v1")!
        public var clipboard: ClipboardMode = .automatic
        /// After a match, clear the pasteboard if it was not changed in the meantime (also after `resolvePasted` / `handlePasted`).
        public var clearClipboardAfterMatch = true
        /// Your link host(s), for example `["myapp.atla.mobile"]`. Empty = accept any https link (the server still checks the host).
        public var linkHosts: [String] = []
        /// Set to `false` when the user already had your app before this version (for example, saved data exists). The SDK cannot tell an update
        /// from a new install, so without this an updating user may be asked for paste permission once.
        public var isNewInstall = true
        /// Writes requests, HTTP status and matches to the system log (subsystem `to.atla.link`). Keys, tokens and parameter values are never written.
        public var debugLogging = false
        public init() {}
    }

    /// Call once at launch (App `init` / `application(_:didFinishLaunchingWithOptions:)`), before `handle`.
    public static func configure(publishableKey: String, options: Options = Options()) {
        let cfg = Config(key: publishableKey, baseURL: options.apiBaseURL, platform: "ios", sdkVersion: version, clipboard: options.clipboard,
                         clearClipboardAfterMatch: options.clearClipboardAfterMatch, linkHosts: options.linkHosts.map { $0.lowercased() }, isNewInstall: options.isNewInstall)
        let debug = options.debugLogging
        let log: @Sendable (String) -> Void = { line in if debug { logger.log("\(line, privacy: .public)") } }
        let core = Core(config: cfg, transport: URLSessionTransport(timeout: 10), store: DefaultsStore(), log: log)
        Registry.shared.install(core)
    }

    /// Register the single link callback. Links that arrived before registration are delivered right away. Runs on the main actor.
    public static func onLink(_ handler: @escaping @MainActor @Sendable (AtlaDeepLink) -> Void) {
        Registry.shared.run { await $0.setHandler(handler) }
    }

    /// SwiftUI `.onOpenURL`, `application(_:open:options:)`, `scene(_:openURLContexts:)`. Returns `false` for URLs the SDK ignores.
    @discardableResult
    public static func handle(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        let hosts = Registry.shared.linkHosts
        if !hosts.isEmpty && !hosts.contains(host) { return false }
        Registry.shared.run { await $0.resolve(.url(url.absoluteString)) }
        return true
    }

    /// `.onContinueUserActivity(NSUserActivityTypeBrowsingWeb)`, `application(_:continue:restorationHandler:)`, `scene(_:continue:)` and
    /// `connectionOptions.userActivities` (cold start).
    @discardableResult
    public static func handle(_ activity: NSUserActivity) -> Bool {
        guard activity.activityType == NSUserActivityTypeBrowsingWeb, let url = activity.webpageURL else { return false }
        return handle(url)
    }

    /// `ClipboardMode.manual`: pass the pasted string (for example from `UIPasteControl`). Use `resolvePasted(_:timeout:)` to learn the result.
    public static func handlePasted(_ string: String) {
        Registry.shared.run { _ = await $0.pasted(string, pasteboard: Registry.systemPasteboard()) }
    }

    /// `ClipboardMode.manual`: like `handlePasted(_:)`, but returns the result, so a paste screen can close at once when nothing matches.
    /// Returns `.pending` after `timeout` seconds; the request goes on in the background.
    public static func resolvePasted(_ string: String, timeout: TimeInterval = 5) async -> ClipboardResult {
        await firstResult(timeout: timeout) { done in
            Registry.shared.run { done(ClipboardResult(await $0.pasted(string, pasteboard: Registry.systemPasteboard()))) }
        }
    }

    /// Should the app show its paste screen (or call `checkClipboard()`)? Shows nothing to the user and does not read the clipboard.
    /// `true` only on the first launch of a new install, when no link opened the app and the clipboard holds a probable web link — which may still
    /// turn out not to be an atla.to link. Call it on your first screen, after `configure` (before it: `false`), and once more right before you
    /// show the paste screen: a Universal Link of a cold start may arrive a moment after launch.
    public static func hasPendingInstallLink() async -> Bool {
        guard Registry.shared.isConfigured else { return false }
        return await withCheckedContinuation { c in
            Registry.shared.run { c.resume(returning: await $0.hasPendingInstallLink(pasteboard: Registry.systemPasteboard())) }
        }
    }

    private static let logger = Logger(subsystem: "to.atla.link", category: "AtlaLink")

    /// `ClipboardMode.onDemand`: run the first-open pasteboard check now. Works once, on the first launch after installation; later calls return
    /// `.noMatch` and read nothing. Call after `configure`.
    /// Waits for the user's answer if iOS shows "Allow Paste".
    @discardableResult
    public static func checkClipboard() async -> ClipboardResult {
        await firstResult(timeout: nil) { done in
            Registry.shared.run { done(ClipboardResult(await $0.firstOpen(pasteboard: Registry.systemPasteboard(), requested: true))) }
        }
    }

    /// Resumes with whichever comes first: the work's result or the timeout. The work is not cancelled.
    static func firstResult(timeout: TimeInterval?, _ start: (@escaping @Sendable (ClipboardResult) -> Void) -> Void) async -> ClipboardResult {
        await withCheckedContinuation { c in
            let once = Once(c)
            start { once.resume($0) }
            if let timeout {
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, min(timeout, 3600)) * 1_000_000_000))
                    once.resume(.pending)
                }
            }
        }
    }
}

extension AtlaLink.ClipboardResult {
    init(_ o: Outcome) {
        switch o {
        case .matched(let l): self = .matched(l)
        case .noMatch: self = .noMatch
        case .retryLater: self = .pending
        }
    }
}

/// Resumes a continuation exactly once.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var c: CheckedContinuation<AtlaLink.ClipboardResult, Never>?
    init(_ c: CheckedContinuation<AtlaLink.ClipboardResult, Never>) { self.c = c }
    func resume(_ r: AtlaLink.ClipboardResult) {
        lock.lock()
        let k = c
        c = nil
        lock.unlock()
        k?.resume(returning: r)
    }
}

/// Holds the configured engine; calls made before `configure` wait for it. Watches the network to retry queued requests.
final class Registry: @unchecked Sendable {
    static let shared = Registry()

    private let lock = NSLock()
    private var core: Core?
    private var waiting: [@Sendable (Core) async -> Void] = []
    private var hosts: [String] = []
    private var monitor: NWPathMonitor?

    var isConfigured: Bool { lock.lock(); defer { lock.unlock() }; return core != nil }
    var linkHosts: [String] { lock.lock(); defer { lock.unlock() }; return hosts }

    func install(_ c: Core) {
        lock.lock()
        let first = core == nil
        core = c
        hosts = c.config.linkHosts
        let queued = waiting
        waiting = []
        lock.unlock()
        for w in queued { Task { await w(c) } }
        guard first else { return }
        Task {
            await c.flush()
            try? await Task.sleep(nanoseconds: 600_000_000) // let a cold-start Universal Link arrive first
            await c.firstOpen(pasteboard: Self.systemPasteboard())
        }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            Task { await c.flush() }
        }
        m.start(queue: DispatchQueue(label: "to.atla.link.network"))
        lock.lock(); monitor = m; lock.unlock()
    }

    func run(_ work: @escaping @Sendable (Core) async -> Void) {
        lock.lock()
        if let c = core {
            lock.unlock()
            Task { await work(c) }
        } else {
            waiting.append(work)
            lock.unlock()
        }
    }

    static func systemPasteboard() -> PasteboardReading? {
        #if canImport(UIKit) && os(iOS)
        return SystemPasteboard()
        #else
        return nil
        #endif
    }
}
