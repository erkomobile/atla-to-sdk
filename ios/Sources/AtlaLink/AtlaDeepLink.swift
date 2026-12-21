// AtlaLink — the link that opened the app (callback contract: path · params · match · linkId).
import Foundation

/// A resolved atla.to deep link. Delivered once per open to the `AtlaLink.onLink` handler.
public struct AtlaDeepLink: Equatable, Sendable {
    /// How the link reached the app.
    public enum Match: String, Sendable, Codable {
        /// The installed app was opened by a Universal Link.
        case direct
        /// First open after install: the link copied by the iPhone download page.
        case clipboard
        /// First open after install from Google Play (Android only — kept for a shared contract).
        case referrer
    }

    /// The link's path without the host, for example `/winter`.
    public var path: String { "/" + slug }
    /// The link's slug, for example `winter`.
    public let slug: String
    /// Key-value parameters set on the link in atla.to (up to 10).
    public let params: [String: String]
    /// How the link reached the app.
    public let match: Match
    /// The link's id in atla.to (UUID).
    public let linkId: String

    public init(slug: String, params: [String: String], match: Match, linkId: String) {
        self.slug = slug
        self.params = params
        self.match = match
        self.linkId = linkId
    }

    /// `match` is `.clipboard` or `.referrer` — the app was installed from this link.
    public var isFirstOpen: Bool { match != .direct }
}

extension AtlaDeepLink: Decodable {
    private enum Keys: String, CodingKey { case slug, params, match, linkId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        slug = try c.decode(String.self, forKey: .slug)
        params = (try? c.decode([String: String].self, forKey: .params)) ?? [:]
        match = try c.decode(Match.self, forKey: .match)
        linkId = try c.decode(String.self, forKey: .linkId)
    }
}
