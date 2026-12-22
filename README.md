# AtlaLink — deep link SDK for atla.to

Deep links for apps on [atla.to](https://atla.to). When a link opens your app, AtlaLink gives you the link's key-value parameters — and it
also finds the link on the **first open** after the link sent the user to the App Store or Google Play.

| | iOS | Android |
|---|---|---|
| Minimum | iOS 15, Swift 5.9 | Android 5.0 (API 21), Kotlin / Java |
| Install | Swift Package Manager | JitPack |
| Opened by a link | Universal Links | App Links |
| First open after install | link copied by the atla.to download page | Google Play Install Referrer |

One callback on both platforms: `link.path`, `link.params`, `link.match`, `link.linkId`.
No fingerprinting: first-open matching uses only a one-time token that the atla.to link creates (valid for 24 hours).

## 1 · Get your app key

In atla.to open **Deep link → your app → Setup → SDK** and copy the app key (`atla_pk_live_…`). It is not secret — it ships inside your
app — and it only resolves links of this app. It is not your account API key.

## 2 · iOS

### Install

Xcode › File › Add Package Dependencies › `https://github.com/erkomobile/atla-to-sdk` › Dependency Rule: Up to Next Major, `1.1.0`.

Or in `Package.swift`:

```swift
.package(url: "https://github.com/erkomobile/atla-to-sdk", from: "1.1.0")
// target dependency:
.product(name: "AtlaLink", package: "atla-to-sdk")
```

### Associated Domains

Xcode › target › Signing & Capabilities › + Capability › **Associated Domains** › add the line shown in atla.to → your app → Setup:

```
applinks:myapp.atla.mobile
```

Simulator: entitlements are applied only when the simulator build is signed with your team. If Universal Links open Safari in the simulator,
set Build Settings › `DEVELOPMENT_TEAM[sdk=iphonesimulator*]` to your Team ID.

Development builds can skip Apple's CDN cache: use `applinks:myapp.atla.mobile?mode=developer` and turn on
Settings › Developer › Associated Domains Development on the device.

### SwiftUI

```swift
import AtlaLink

@main
struct MyApp: App {
    init() {
        AtlaLink.configure(publishableKey: "atla_pk_live_…")
        AtlaLink.onLink { link in
            // link.path → "/winter" · link.params["screen"] → "paywall"
            // link.match → .direct (app was installed) · .clipboard (first open after install)
            Router.shared.open(link.path, params: link.params)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { AtlaLink.handle($0) }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { AtlaLink.handle($0) }
        }
    }
}
```

Calling both handlers for the same open is safe — one request, one callback.

### UIKit with SceneDelegate (including cold start)

```swift
// AppDelegate
func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    AtlaLink.configure(publishableKey: "atla_pk_live_…")
    AtlaLink.onLink { link in Router.shared.open(link.path, params: link.params) }
    return true
}

// SceneDelegate
func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
    connectionOptions.userActivities.forEach { AtlaLink.handle($0) }   // cold start
    connectionOptions.urlContexts.forEach { AtlaLink.handle($0.url) }
}

func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    AtlaLink.handle(userActivity)
}

func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    URLContexts.forEach { AtlaLink.handle($0.url) }
}
```

Without scenes, call `AtlaLink.handle(userActivity)` in `application(_:continue:restorationHandler:)`.

### First open and the clipboard

When the app is not installed, the atla.to download page copies the link (`https://myapp.atla.mobile/winter?atla_t=…`) and opens the App Store.
On the **first launch only**, if no Universal Link opened the app, the SDK:

1. asks iOS whether the clipboard holds a probable web URL (`detectedPatterns` — nothing is shown to the user);
2. only then reads the string once — iOS 16+ may show "Allow Paste";
3. sends it only if it is an https link with an `atla_t` token (and, if you set `linkHosts`, your host);
4. after a match, clears the clipboard if it was not changed in the meantime.

```swift
var o = AtlaLink.Options()
o.linkHosts = ["myapp.atla.mobile"]   // recommended: ignore other links on the clipboard
o.clipboard = .onDemand                // see the table below; the default is .automatic
o.isNewInstall = !userHasSavedData     // false for people who update from a version without AtlaLink
AtlaLink.configure(publishableKey: "atla_pk_live_…", options: o)
```

| `clipboard` | When the clipboard is checked |
|---|---|
| `.automatic` (default) | about 0.6 s after `configure`, on the first launch |
| `.onDemand` | when you call `AtlaLink.checkClipboard()`, on the first launch |
| `.manual` | never; you pass what the user pasted |
| `.off` | never; no first-open matching on iPhone |

**Your app shows the tracking (ATT) prompt at launch?** Use `.onDemand`, so "Allow Paste" and the tracking prompt do not overlap:

```swift
await ATTrackingManager.requestTrackingAuthorization()
await AtlaLink.checkClipboard()        // a match also arrives in onLink
```

**Your app has its own paste screen?** Use `.manual`; `resolvePasted` tells you when to close it:

```swift
// Shows nothing to the user; true only on the first launch of a new install with a probable web link on the clipboard
if await AtlaLink.hasPendingInstallLink() { showPasteScreen() } else { showOnboarding() }

// The user pasted — in every case close the paste screen first, then present the next one
switch await AtlaLink.resolvePasted(text) {
case .matched: closePasteScreen()                       // onLink opens the page — do not route here too
case .noMatch: closePasteScreen(then: showOnboarding)   // not an atla.to link, or already used / expired
case .pending: closePasteScreen(then: showOnboarding)   // no answer in 5 s (timeout: parameter); a match can still arrive in onLink
}
```

Call `hasPendingInstallLink()` on your first screen, after `configure` (before it, it returns `false`), and once more right before you show the
paste screen: on a cold start the Universal Link may arrive a moment after launch.

After a match the SDK clears the clipboard if it was not changed in the meantime (`clearClipboardAfterMatch`).

A matched link comes back from `resolvePasted` **and** in `onLink`. Route it in one place. If you route from `.matched`, skip the one `onLink` with
the same `linkId` and `.clipboard`. After `.pending` the link comes only in `onLink`.

**Updating users.** iOS does not tell the SDK whether a first launch is a new install or an update. Without `isNewInstall = false`, a person who
updates to your first version with AtlaLink may see "Allow Paste" once if a web link is on the clipboard.

### Present screens at the right time

- **Cold start:** `onLink` can run before your first screen is on. Presenting at once may show a blank screen or crash. Keep the link and open
  it when your main screen is ready:

  ```swift
  @MainActor final class LinkInbox {
      static let shared = LinkInbox()
      private var waiting: AtlaDeepLink?
      private var ready = false

      func receive(_ link: AtlaDeepLink) { if ready { Router.shared.open(link.path, params: link.params) } else { waiting = link } }

      func mainScreenIsReady() {          // viewDidAppear / .onAppear of your main screen, after launch transitions
          ready = true
          if let link = waiting { waiting = nil; Router.shared.open(link.path, params: link.params) }
      }
  }

  AtlaLink.onLink { LinkInbox.shared.receive($0) }
  ```
- **Paste screen:** close it first and open the link's screen when the closing animation has finished (`onDismiss`, `dismiss(animated:completion:)`).
  A screen presented while another one closes is lost.

### Debug log

`o.debugLogging = true` writes each request, HTTP status and match to the system log (Console, subsystem `to.atla.link`). Keys, tokens and
parameter values are never written.

### Privacy manifest

The package includes `PrivacyInfo.xcprivacy`: no tracking; `UserDefaults` (reason CA92.1) for the first-open flag and the offline queue; product
interaction, not linked to the user (atla.to counts link opens and installs). Xcode adds it to your app's privacy report.

## 3 · Android

### Install

```kotlin
// settings.gradle.kts
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
        maven("https://jitpack.io")
    }
}

// app/build.gradle.kts
dependencies {
    implementation("com.github.erkomobile:atla-to-sdk:1.1.0")
}
```

### App Links

Add the intent filter shown in atla.to → your app → Setup to the activity that opens links:

```xml
<intent-filter android:autoVerify="true">
    <action android:name="android.intent.action.VIEW" />
    <category android:name="android.intent.category.DEFAULT" />
    <category android:name="android.intent.category.BROWSABLE" />
    <data android:scheme="https" android:host="myapp.atla.mobile" />
</intent-filter>
```

Add your signing certificate's SHA-256 fingerprint (Play Console › App integrity › App signing) in atla.to → your app → Setup → Android.
Check with `adb shell pm get-app-links your.package` — the host should be `verified`.

### Code

```kotlin
class MyApp : Application() {
    override fun onCreate() {
        super.onCreate()
        AtlaLink.configure(this, "atla_pk_live_…")
        AtlaLink.onLink { link ->
            // link.path → "/winter" · link.params["screen"] → "paywall"
            // link.match → DIRECT (app was installed) · REFERRER (first open after install)
            Router.open(link.path, link.params)
        }
    }
}

class MainActivity : AppCompatActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        AtlaLink.handle(intent)          // cold start
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        AtlaLink.handle(intent)          // app already running
    }
}
```

The callback runs on the main thread. On the **first launch only**, if no App Link opened the app, the SDK reads the Google Play Install
Referrer once and sends it only if it carries an `atla_t` token; organic installs send nothing.

## Reliability (both platforms)

- Network errors, 429 and 5xx are retried (1 s, 2 s, 4 s; `Retry-After` is honoured).
- Offline: the request is kept (max 10, 24 hours) and sent when the network is back or on the next launch.
- No match (unknown or paused link, used or expired token) is not retried and does not call `onLink`.

## Using AtlaLink inside another SDK

AtlaLink has no knowledge of any other SDK and adds no keys or prefixes: `params` arrive exactly as written in the atla.to panel.
If your company ships its own SDK, embed AtlaLink and keep one owner for each job:

| Job | Who does it |
|---|---|
| `configure(publishableKey:)` — once, at launch | your SDK (take the key from your own setup call) |
| `onLink` — the single callback | your SDK; translate `slug` / `params` into your own routing and expose your own callback to the app |
| Forward Universal / App Links (`handle(url)` · `handle(activity)` · `handle(intent)`) | your SDK, from the hooks it already receives |
| Clipboard on first launch (iOS) | AtlaLink by default; if your SDK shows its own paste screen, set `clipboard = .manual` and call `resolvePasted(_:)` |
| Install Referrer (Android) | AtlaLink by default; set `installReferrer = false` only if your SDK already reads it and calls the API itself |

Rules: register exactly one `onLink` handler (the last registration wins), and do not let the app register its own. Links that arrive before
`onLink` is registered are kept and delivered on registration, so cold starts are safe.

```swift
// iOS — inside your SDK
public enum MySDK {
    public static func start(atlaKey: String, onRoute: @escaping @MainActor @Sendable (String, [String: String]) -> Void) {
        AtlaLink.configure(publishableKey: atlaKey)
        AtlaLink.onLink { link in onRoute(link.slug, link.params) }
    }
    @discardableResult public static func open(_ url: URL) -> Bool { AtlaLink.handle(url) }
}
```

```kotlin
// Android — inside your SDK
object MySdk {
    fun start(context: Context, atlaKey: String, onRoute: (String, Map<String, String>) -> Unit) {
        AtlaLink.configure(context, atlaKey)
        AtlaLink.onLink { link -> onRoute(link.slug, link.params) }
    }
    fun open(intent: Intent?): Boolean = AtlaLink.handle(intent)
}
```

## Without the SDK

Your app can call the API directly: `POST https://api.atla.to/v1/deeplink/resolve` with `Authorization: Bearer atla_pk_live_…` and one of
`url`, `clipboardToken` or `installReferrer` in a JSON body. atla.to → your app → Setup → SDK → **Without SDK (API)** shows ready-to-copy
curl, URLSession and HttpURLConnection examples, and the API reference describes the fields and responses. Without the SDK, reading the
clipboard / referrer once, retries and duplicate protection are up to your app.

## Testing

1. Create a deep link in atla.to (Deep link → your app → Create) with a parameter, for example `screen = paywall`.
2. **Installed:** tap the link in Notes or Messages on iPhone, or run
   `adb shell am start -a android.intent.action.VIEW -d "https://myapp.atla.mobile/winter"` → `onLink` with `.direct` / `DIRECT`.
3. **First open, iPhone:** delete the app, open the link in Safari, tap the App Store badge on the download page, install your build, open it
   → `.clipboard`. A second open does not match again (the token works once).
4. **First open, Android:** the referrer only comes from a real Play install — use an internal testing track (sideloaded builds have none) → `REFERRER`.
5. atla.to → your app → Setup → SDK shows **Connected** with the last request; the link row shows opens and installs.

## Changelog

**1.1.0** — iOS: `hasPendingInstallLink()` tells you whether to show a paste screen, without a prompt; the clipboard is also cleared after a pasted
match; `debugLogging`; README notes on presenting screens. Android: no code changes.

**1.0.1** — iOS: `resolvePasted(_:timeout:)` returns the result of a paste; `.onDemand` clipboard mode with `checkClipboard()`; `isNewInstall`
option for updating users; privacy manifest. Android: no code changes.

**1.0.0** — first release.

## Development

- iOS unit tests: `swift test` in the repository root (runs on macOS).
- Android unit tests: in `android/`, `./gradlew :atlalink:testDebugUnitTest` (JDK 17).

## License

MIT — see [LICENSE](LICENSE).
