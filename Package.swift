// swift-tools-version:5.9
// AtlaLink — atla.to deep link SDK for iOS. Sources live in ios/; Android is a separate Gradle project in android/.
// macOS is listed only so the unit tests run with `swift test` on a Mac.
import PackageDescription

let package = Package(
    name: "AtlaLink",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "AtlaLink", targets: ["AtlaLink"]),
    ],
    targets: [
        .target(name: "AtlaLink", path: "ios/Sources/AtlaLink", resources: [.copy("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "AtlaLinkTests", dependencies: ["AtlaLink"], path: "ios/Tests/AtlaLinkTests"),
    ],
    swiftLanguageVersions: [.v5]
)
