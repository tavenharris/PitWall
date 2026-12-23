import Foundation
import Observation
import PitWallShared
import SwiftUI
import WebKit

/// Extracts and holds the user's legitimate F1 TV `subscriptionToken` (`ascendontoken`)
/// after they sign in once through F1 TV's standard web login inside `WKWebView`.
///
/// The app never handles or stores the user's password — it only reads the already-issued
/// `login-session` cookie from `SharedWebDataStoreProvider.shared.dataStore.httpCookieStore`
/// so native `AVPlayer` windows can request authorized HLS manifests directly without running
/// full web pages in the background.
@MainActor
@Observable
public final class F1TVSessionAuth {
    public static let shared = F1TVSessionAuth()

    public private(set) var subscriptionToken: String?
    public private(set) var subscriberDisplayName: String?
    public private(set) var tokenExpiryDate: Date?
    public private(set) var lastCheckedAt: Date?

    public var isAuthenticated: Bool {
        guard let token = subscriptionToken, !token.isEmpty else { return false }
        if let expiry = tokenExpiryDate, expiry <= Date() { return false }
        return true
    }

    private init() {}

    /// Refreshes the active `subscriptionToken` from shared WebKit cookies.
    @discardableResult
    public func refreshFromWebCookies() async -> Bool {
        let cookies = await SharedWebDataStoreProvider.shared.dataStore.httpCookieStore.allCookies()
        lastCheckedAt = Date()

        // F1 TV stores login session JSON in the URL-encoded `login-session` cookie on formula1.com.
        guard let sessionCookie = cookies.first(where: {
            $0.domain.lowercased().contains("formula1.com")
                && ($0.name == "login-session" || $0.name == "entitlement_token")
        }) else {
            return isAuthenticated
        }

        if let parsed = Self.extractSubscriptionToken(fromCookieValue: sessionCookie.value) {
            subscriptionToken = parsed.token
            subscriberDisplayName = parsed.displayName
            tokenExpiryDate = sessionCookie.expiresDate
            return true
        }

        return isAuthenticated
    }

    /// Reads the `login-session` JSON from a `WKWebView`'s `document.cookie` / `localStorage` if
    /// the cookie was marked non-enumerable in `httpCookieStore` or freshly written in JS.
    @discardableResult
    public func ingestFromCookieHeader(_ rawValue: String) -> Bool {
        guard let parsed = Self.extractSubscriptionToken(fromCookieValue: rawValue) else {
            return false
        }
        subscriptionToken = parsed.token
        subscriberDisplayName = parsed.displayName
        return true
    }

    public func markUnauthorized() {
        subscriptionToken = nil
        tokenExpiryDate = nil
    }

    public func signOut() async {
        subscriptionToken = nil
        subscriberDisplayName = nil
        tokenExpiryDate = nil
        await SharedWebDataStoreProvider.shared.clearSessionData()
    }

    public static func extractSubscriptionToken(
        fromCookieValue rawValue: String
    ) -> (token: String, displayName: String?)? {
        let candidates = [
            rawValue,
            rawValue.removingPercentEncoding ?? rawValue
        ]

        for candidate in candidates {
            guard let data = candidate.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            let dataNode = (obj["data"] as? [String: Any]) ?? obj
            if let token = dataNode["subscriptionToken"] as? String, !token.isEmpty {
                let first = (dataNode["firstName"] as? String) ?? ""
                let last = (dataNode["lastName"] as? String) ?? ""
                let email = dataNode["email"] as? String
                let combined = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
                return (token, combined.isEmpty ? email : combined)
            }
            if let token = obj["subscriptionToken"] as? String, !token.isEmpty {
                return (token, obj["email"] as? String)
            }
            if let token = dataNode["entitlementToken"] as? String, !token.isEmpty {
                return (token, nil)
            }
        }
        return nil
    }
}

/// Compact modal sheet hosting F1 TV's standard web login page once so native `AVPlayer`
/// windows can fetch authorized HLS streams directly without keeping web pages open.
public struct F1TVLoginSheetView: View {
    public let auth: F1TVSessionAuth
    public let onAuthenticated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var webBackend = WebViewVideoBackend(initialMuted: true)
    @State private var statusText = "Sign in to your F1 TV account — this window closes automatically once authenticated."

    public init(
        auth: F1TVSessionAuth = .shared,
        onAuthenticated: @escaping () -> Void = {}
    ) {
        self.auth = auth
        self.onAuthenticated = onAuthenticated
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: auth.isAuthenticated ? "checkmark.shield.fill" : "lock.shield")
                        .foregroundStyle(auth.isAuthenticated ? .green : .secondary)
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)

                F1WebViewWrapper(
                    url: URL(string: "https://account.formula1.com/#/en/login") ?? PitWallConstants.defaultF1TVURL,
                    backend: webBackend
                )
            }
            .navigationTitle("Sign in to F1 TV")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Check Login") {
                        Task {
                            if await auth.refreshFromWebCookies() {
                                finishLogin()
                            } else {
                                statusText = "Still waiting for F1 TV login cookie — finish signing in below."
                            }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 680, minHeight: 560)
        .task {
            if await auth.refreshFromWebCookies() {
                finishLogin()
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.0))
                if await auth.refreshFromWebCookies() {
                    finishLogin()
                    return
                }
            }
        }
    }

    private func finishLogin() {
        statusText = "Authenticated! Switching to native AVPlayer…"
        onAuthenticated()
        dismiss()
    }
}
