import SwiftUI
import WebKit

/// A single video surface with no website, login cookies or browser controls.
struct ShakaReplayView: UIViewRepresentable {
    let stream: URL
    let backend: WebViewVideoBackend
    let startTime: Double
    let playing: Bool
    let onFailure: @MainActor () -> Void

    private static let scripts: [String] = ["shaka-player.compiled", "PitWallReplay"].compactMap { name in
        guard let file = Bundle.main.url(forResource: name, withExtension: "js") else { return nil }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = false
        for script in Self.scripts {
            config.userContentController.addUserScript(WKUserScript(
                source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true
            ))
        }
        config.userContentController.add(context.coordinator, name: "replay")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        backend.attach(view)
        context.coordinator.watchStartup()
        // The HTTPS base lets WebKit attach media source blobs. No request goes to this origin.
        view.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <style>body{margin:0;background:black}video{width:100%;height:100%;object-fit:contain}</style>
            <video playsinline disableRemotePlayback></video>
            """, baseURL: URL(string: "https://pitwall.invalid/"))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.teardown()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "replay")
        view.evaluateJavaScript("window.__pitWallStop?.()", completionHandler: nil)
        view.stopLoading()
        let backend = coordinator.source.backend
        if backend.webView === view { backend.detach() }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let source: ShakaReplayView
        private var timeout: Task<Void, Never>?
        private var closed = false

        init(_ source: ShakaReplayView) { self.source = source }

        func watchStartup() {
            timeout = Task { [weak self] in
                for _ in 0..<80 {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    if self?.source.backend.hasActiveVideoElement == true { return }
                }
                self?.fail()
            }
        }

        func teardown() {
            closed = true
            timeout?.cancel()
        }

        private func fail() {
            guard !closed else { return }
            teardown()
            source.onFailure()
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard !closed else { return }
            view.callAsyncJavaScript(
                "await window.__pitWallStart(url, muted, startTime, playing); return true",
                arguments: ["url": source.stream.absoluteString, "muted": source.backend.isMuted,
                            "startTime": source.startTime, "playing": source.playing],
                in: nil, in: .page
            ) { [weak self] result in
                if case .failure = result { self?.fail() }
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.frameInfo.isMainFrame, message.body as? String == "failed" { fail() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }
    }
}
