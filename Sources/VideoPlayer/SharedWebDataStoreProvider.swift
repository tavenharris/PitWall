import Foundation
import WebKit

/// Provides a single persistent `WKWebsiteDataStore` shared across every spawned video window.
///
/// Logging into F1 TV once in any window stores cookies, localStorage, and session state in
/// `WKWebsiteDataStore.default()`, automatically authenticating the main broadcast window and
/// all driver onboard windows.
@MainActor
public final class SharedWebDataStoreProvider {
    public static let shared = SharedWebDataStoreProvider()

    /// Desktop macOS Safari user agent matching F1 TV's supported browser requirements (Safari 17+ on macOS).
    ///
    /// Default embedded `WKWebView` user agents omit `Version/... Safari/...`, which causes F1 TV
    /// to show "This browser is not supported" before loading the site.
    public static let desktopSafariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

    /// Persistent default WebKit data store shared by all spawned `WKWebView` instances.
    public let dataStore: WKWebsiteDataStore

    /// Legacy shared `WKProcessPool` handle retained for API compatibility.
    ///
    /// Note: `WKProcessPool` is deprecated on modern Apple OS versions (iOS 15+ / visionOS 2.0+);
    /// sharing `WKWebsiteDataStore.default()` is the recommended mechanism for cross-window cookie
    /// and session sharing without relying on `WKProcessPool`.
    @available(*, deprecated, message: "WKProcessPool has no effect on visionOS 2.0+; cookies and sessions are shared via dataStore (.default()).")
    public let processPool = WKProcessPool()

    private init(dataStore: WKWebsiteDataStore = .default()) {
        self.dataStore = dataStore
    }

    /// Creates a configured `WKWebViewConfiguration` wired to the shared persistent data store.
    public func makeWebViewConfiguration(allowsInlinePlayback: Bool = true) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.allowsInlineMediaPlayback = allowsInlinePlayback
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = true

        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = true
        preferences.preferredContentMode = .desktop
        configuration.defaultWebpagePreferences = preferences

        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        return configuration
    }

    /// Clears all persisted cookies, caches, localStorage, and auth state across all video windows.
    public func clearSessionData() async {
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: dataTypes)
        await dataStore.removeData(ofTypes: dataTypes, for: records)
    }

    /// Returns whether any stored cookie matches the specified domain suffix (e.g. `"formula1.com"`).
    public func hasCookies(matchingDomain domain: String) async -> Bool {
        let lowerDomain = domain.lowercased()
        let cookies = await dataStore.httpCookieStore.allCookies()
        return cookies.contains { $0.domain.lowercased().contains(lowerDomain) }
    }
}
