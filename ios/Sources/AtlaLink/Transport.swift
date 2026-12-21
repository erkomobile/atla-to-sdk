// AtlaLink — HTTP + local storage behind small protocols (tests inject fakes).
import Foundation

struct HTTPReply: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data
}

protocol Transport: Sendable {
    func post(_ url: URL, headers: [String: String], body: Data) async throws -> HTTPReply
}

struct URLSessionTransport: Transport {
    let timeout: TimeInterval

    func post(_ url: URL, headers: [String: String], body: Data) async throws -> HTTPReply {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = "POST"
        r.httpBody = body
        headers.forEach { r.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, resp) = try await URLSession.shared.data(for: r)
        let http = resp as? HTTPURLResponse
        var h: [String: String] = [:]
        http?.allHeaderFields.forEach { if let k = $0.key as? String, let v = $0.value as? String { h[k.lowercased()] = v } }
        return HTTPReply(status: http?.statusCode ?? 0, headers: h, body: data)
    }
}

/// Persistent flags + offline queue. Stores no personal data: only the signal (link URL or one-time token) and a timestamp.
protocol KeyValueStore: AnyObject, Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
    func bool(forKey key: String) -> Bool
    func set(_ value: Bool, forKey key: String)
}

final class DefaultsStore: KeyValueStore, @unchecked Sendable {
    private let d: UserDefaults
    init(_ d: UserDefaults = .standard) { self.d = d }
    func data(forKey key: String) -> Data? { d.data(forKey: key) }
    func set(_ data: Data?, forKey key: String) { d.set(data, forKey: key) }
    func bool(forKey key: String) -> Bool { d.bool(forKey: key) }
    func set(_ value: Bool, forKey key: String) { d.set(value, forKey: key) }
}
