// AtlaLink — public API. One callback (`onLink`) for every way a link reaches the app: Universal Link (direct) and first open after install
// (pasteboard link copied by the atla.to download page). No probabilistic matching.
import Foundation
import Network

public enum AtlaLink {
    /// SDK version sent as `sdkVersion` (shown in atla.to → app → Setup → SDK).
    public static let version = "1.0.0"

    /// First-open pasteboard behaviour (iPhone only).
    public enum ClipboardMode: Sendable {
        /// On the first launch, if no Universal Link opened the app, check the pasteboard once for a link copied by the download page.
        /// iOS shows "Allow Paste" only when a web link is on the pasteboard (checked with `detectPatterns` first, which shows nothing).
        case automatic
        /// Never read the pasteboard; pass what the user pasted (for example from a `UIPasteControl`) to `AtlaLink.handlePasted(_:)`.
        case manual
        /// No first-open matching on iPhone.
        case off
    }

    public struct Options: Sendable {
        /// API address. Change only for testing against a staging server.
        public var apiBaseURL: URL = URL(string: "https://api.atla.to/v1")!
        public var clipboard: ClipboardMode = .automatic
        /// After a pasteboard match, clear the pasteboard if it still holds that link.
        public var clearClipboardAfterMatch = true
        /// Your link host(s), for example `["myapp.atla.mobile"]`. Empty = accept any https link (the server still checks the host).
        public var linkHosts: [String] = []
        public init() {}
    }

    /// Call once at launch (App `init` / `application(_:didFinishLaunchingWithOptions:)`), before `handle`.
    public static func configure(publishableKey: String, options: Options = Options()) {
        let cfg = Config(key: publishableKey, baseURL: options.apiBaseURL, platform: "ios", sdkVersion: version, clipboard: options.clipboard,
                         clearClipboardAfterMatch: options.clearClipboardAfterMatch, linkHosts: options.linkHosts.map { $0.lowercased() })
        let core = Core(config: cfg, transport: URLSessionTransport(timeout: 10), store: DefaultsStore())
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

    /// `ClipboardMode.manual`: pass the pasted string (for example from `UIPasteControl`).
    public static func handlePasted(_ string: String) {
        Registry.shared.run { await $0.pasted(string) }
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
