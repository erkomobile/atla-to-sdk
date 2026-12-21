// AtlaLink — iPhone pasteboard (first open only). `detectPatterns` checks for a probable web URL without any prompt; only then the string is read
// once (iOS 16+ may show "Allow Paste" — the user's choice is respected). Nothing is read on later launches. Clearing uses `changeCount`, so it
// never reads the pasteboard a second time.
#if canImport(UIKit) && os(iOS)
import UIKit

final class SystemPasteboard: PasteboardReading, @unchecked Sendable {
    @MainActor private var readAt: Int?

    @MainActor
    func probableURLString() async -> String? {
        let pb = UIPasteboard.general
        guard pb.hasURLs || pb.hasStrings else { return nil }
        let found = (try? await pb.detectedPatterns(for: [\UIPasteboard.DetectedValues.probableWebURL])) ?? []
        let hasURL = found.contains(\UIPasteboard.DetectedValues.probableWebURL)
        guard hasURL else { return nil }
        readAt = pb.changeCount
        return pb.string
    }

    @MainActor
    func clear(ifEquals s: String) {
        let pb = UIPasteboard.general
        if let at = readAt, pb.changeCount == at {
            pb.items = []
        }
    }
}
#endif
