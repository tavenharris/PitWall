import Foundation
import Observation
import os
import PitWallShared
import SwiftUI
import UIKit
import WebKit

private let webPlaybackLog = Logger(subsystem: "com.pitwallspatial.app", category: "WebPlayback")

/// `@Observable` WebKit backend driving HTML5 `<video>` playback inside a spatial `WKWebView`.
///
/// Uses `SharedWebDataStoreProvider.shared` so signing into F1 TV once authenticates every spawned
/// broadcast and driver onboard window.
@MainActor
@Observable
public final class WebViewVideoBackend: VideoPlayerBackend {
    public private(set) var currentPlaybackTime: TimeInterval = 0
    public private(set) var currentWallClockTimestamp: Date?
    public private(set) var isPlaying: Bool = false
    public var isMuted: Bool {
        didSet {
            guard !isSyncingMutedFromDOM else { return }
            userPreferredMuted = isMuted
            applyMutedState()
        }
    }
    public private(set) var isLoading: Bool = false
    public private(set) var errorDescription: String?
    public private(set) var currentURL: URL?
    public private(set) var pageTitle: String?
    public private(set) var hasActiveVideoElement: Bool = false
    public var isWaitingForVideo: Bool { waitReason != nil }
    private var waitReason: String?
    @ObservationIgnored private var pollInFlight = false
    @ObservationIgnored private var lastQualitySample: (total: Int, dropped: Int)?
    public private(set) var videoDuration: TimeInterval?
    /// Incremented each time `pollActiveVideoElement` observes an active `<video>` or URL change.
    public private(set) var stateUpdateTick: Int = 0
    public let backendName: String = "WebView"

    @ObservationIgnored
    public private(set) weak var webView: WKWebView?

    @ObservationIgnored
    private var pendingURL: URL?
    @ObservationIgnored
    private var userPreferredMuted: Bool
    @ObservationIgnored
    private var hasEnforcedInitialMuteOnCurrentVideo: Bool = false
    @ObservationIgnored
    private var isSyncingMutedFromDOM: Bool = false
    @ObservationIgnored
    private let pollingBox = PollingTaskBox()

    private let feedLabel: String

    public init(initialMuted: Bool = false, feedLabel: String = "Web") {
        self.feedLabel = feedLabel
        self.isMuted = initialMuted
        self.userPreferredMuted = initialMuted
    }

    deinit {
        pollingBox.cancel()
    }

    // MARK: - Attachment Lifecycle

    func attach(_ webView: WKWebView) {
        if self.webView !== webView {
            self.webView = webView
            hasEnforcedInitialMuteOnCurrentVideo = false
        }

        if let pending = pendingURL, webView.url == nil {
            pendingURL = nil
            load(url: pending)
        }

        startPollingIfNeeded()
    }

    func detach() {
        pollingBox.cancel()
        webView = nil
        pollInFlight = false
        waitReason = nil
        lastQualitySample = nil
        hasActiveVideoElement = false
        hasEnforcedInitialMuteOnCurrentVideo = false
    }

    // MARK: - VideoPlayerBackend

    public func load(url: URL) {
        currentURL = url
        errorDescription = nil
        isLoading = true
        currentPlaybackTime = 0
        currentWallClockTimestamp = nil
        videoDuration = nil
        hasActiveVideoElement = false
        hasEnforcedInitialMuteOnCurrentVideo = false

        guard let webView else {
            pendingURL = url
            return
        }

        pendingURL = nil
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        webView.load(request)
    }

    public func play() {
        errorDescription = nil
        let mutedLiteral = userPreferredMuted ? "true" : "false"
        let script = """
        (() => {
            const v = window.__pitWallFindActiveVideo ? window.__pitWallFindActiveVideo() : document.querySelector('video');
            if (!v) return false;
            v.muted = \(mutedLiteral);
            const result = v.play();
            if (result && typeof result.catch === 'function') { result.catch(() => {}); }
            return true;
        })();
        """
        evaluateControlScript(script) { [weak self] found in
            if found {
                self?.isPlaying = true
            }
        }
    }

    public func pause() {
        let script = """
        (() => {
            const v = window.__pitWallFindActiveVideo ? window.__pitWallFindActiveVideo() : document.querySelector('video');
            if (!v) return false;
            v.pause();
            return true;
        })();
        """
        evaluateControlScript(script) { [weak self] found in
            if found {
                self?.isPlaying = false
            }
        }
    }

    public func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        let clampedSeconds = max(0, seconds)
        let script = """
        (() => {
            const v = window.__pitWallFindActiveVideo ? window.__pitWallFindActiveVideo() : document.querySelector('video');
            if (!v) return false;
            const elapsed = \(String(format: "%.3f", clampedSeconds));
            const target = window.__pitWallMediaTarget ? window.__pitWallMediaTarget(v, elapsed) : elapsed;
            if (target === null) return false;
            v.currentTime = target;
            return true;
        })();
        """
        evaluateControlScript(script) { [weak self] found in
            if found {
                self?.currentPlaybackTime = clampedSeconds
            }
        }
    }

    public func reload() {
        errorDescription = nil
        isLoading = true
        hasEnforcedInitialMuteOnCurrentVideo = false

        guard let webView else {
            if let currentURL {
                pendingURL = currentURL
            }
            return
        }

        if webView.url != nil {
            webView.reload()
        } else if let target = currentURL ?? pendingURL {
            load(url: target)
        } else {
            isLoading = false
        }
    }

    // MARK: - Navigation Delegate Callbacks

    func handleNavigationStarted(url: URL?) {
        if let url {
            currentURL = url
        }
        errorDescription = nil
        isLoading = true
        hasEnforcedInitialMuteOnCurrentVideo = false
    }

    func handleNavigationFinished(url: URL?, title: String?) {
        if let url {
            currentURL = url
        }
        if let title, !title.isEmpty {
            pageTitle = title
        }
        isLoading = false
        errorDescription = nil
        applyMutedState()
        pollActiveVideoElement()
    }

    func handleNavigationFailed(error: Error) {
        let nsError = error as NSError
        // Ignore normal cancellation errors caused by rapid redirects or user-initiated reloads.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        // Ignore WebKit frame load interruptions triggered by media downloads/redirects.
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        isLoading = false
        isPlaying = false
        errorDescription = nsError.localizedDescription
    }

    func handleContentProcessTerminated() {
        isLoading = false
        isPlaying = false
        hasActiveVideoElement = false
        errorDescription = "The web player process stopped unexpectedly. Tap Retry to reload."
    }

    /// Attempts to switch F1 TV's authenticated web player camera rail to the specified driver onboard.
    public func selectDriverOnboard(
        acronym: String,
        driverNumber: Int,
        lastName: String,
        completion: @escaping @MainActor (String) -> Void
    ) {
        guard let webView else {
            completion("noWebView")
            return
        }
        let escAcronym = Self.escapeJSString(acronym.uppercased())
        let escLastName = Self.escapeJSString(lastName.lowercased())
        let script = """
        window.__pitWallSelectDriverOnboard
            ? window.__pitWallSelectDriverOnboard('\(escAcronym)', \(driverNumber), '\(escLastName)')
            : 'missingHelper';
        """
        webView.evaluateJavaScript(script) { result, _ in
            let status = (result as? String) ?? "unknown"
            Task { @MainActor in
                completion(status)
            }
        }
    }

    private static func escapeJSString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: - Polling & JavaScript Injection

    static func makeChromeMinimalUserScript() -> WKUserScript {
        let source = """
        (() => {
            if (window.__pitWallInjected) return;
            window.__pitWallInjected = true;

            const style = document.createElement('style');
            style.id = 'pitwall-spatial-style';
            style.textContent = `
                html, body {
                    background-color: #0b0d12 !important;
                    overflow-x: hidden !important;
                    overscroll-behavior: none !important;
                    -webkit-tap-highlight-color: transparent;
                }
                ::-webkit-scrollbar {
                    width: 4px;
                    height: 4px;
                }
                ::-webkit-scrollbar-thumb {
                    background: rgba(255, 255, 255, 0.22);
                    border-radius: 999px;
                }
                video {
                    background-color: #000 !important;
                }
            `;
            const appendStyle = () => {
                if (!document.getElementById('pitwall-spatial-style')) {
                    (document.head || document.documentElement).appendChild(style);
                }
            };
            appendStyle();
            document.addEventListener('DOMContentLoaded', appendStyle, { once: true });

            // Avoid walking the entire document and shadow trees on every sync tick.
            let selectedVideo = null;
            let nextVideoScan = 0;
            window.__pitWallFindActiveVideo = () => {
                const now = performance.now();
                if (selectedVideo?.isConnected && !selectedVideo.ended &&
                    !selectedVideo.paused && now < nextVideoScan) return selectedVideo;
                const videos = window.__pitWallCollectElements ? window.__pitWallCollectElements('video') : Array.from(document.querySelectorAll('video'));
                if (videos.length === 0) return null;
                // Prefer the visible player over hidden preload and ad elements.
                const scored = videos.map(v => {
                    const r = v.getBoundingClientRect();
                    const area = r.width * r.height;
                    const dur = Number.isFinite(v.duration) && v.duration > 0 ? v.duration : 0;
                    const active = (!v.paused && !v.ended && v.readyState >= 1) ? 1 : 0;
                    return { v, dur, area, active };
                });
                scored.sort((a, b) => {
                    if (a.area > 0 && b.area === 0) return -1;
                    if (b.area > 0 && a.area === 0) return 1;
                    if (Math.abs(a.dur - b.dur) > 60) return b.dur - a.dur;
                    if (a.active !== b.active) return b.active - a.active;
                    return b.area - a.area;
                });
                selectedVideo = scored[0].v;
                nextVideoScan = now + 4000;
                return selectedVideo;
            };

            window.__pitWallParseClockText = (raw) => {
                if (!raw) return null;
                const m = String(raw).trim().match(/^(?:(\\d{1,2}):)?(\\d{1,2}):(\\d{2})$/);
                if (!m) return null;
                const hrs = m[1] ? parseInt(m[1], 10) : 0;
                const mins = parseInt(m[2], 10);
                const secs = parseInt(m[3], 10);
                return hrs * 3600 + mins * 60 + secs;
            };

            window.__pitWallReadPlayerUITime = () => {
                // Bitmovin / F1 TV exposes accurate elapsed stream time via playback time labels and seekbar slider.
                const timeEls = document.querySelectorAll('.bmpui-ui-playbacktimelabel, [class*="playbacktime"], [class*="current-time"], [data-testid*="time"]');
                for (const el of timeEls) {
                    const text = (el.textContent || '').trim();
                    const parsed = window.__pitWallParseClockText(text);
                    if (parsed !== null && parsed >= 0) return parsed;
                }
                const sliders = document.querySelectorAll('[role="slider"], input[type="range"]');
                for (const s of sliders) {
                    const maxVal = parseFloat(s.getAttribute('aria-valuemax') || s.max || '0');
                    const curVal = parseFloat(s.getAttribute('aria-valuenow') || s.value || 'NaN');
                    if (Number.isFinite(curVal) && maxVal > 300) {
                        return curVal;
                    }
                }
                return null;
            };

            // The displayed replay clock may use a different origin than video.currentTime.
            // Retain the last offset through brief player-control redraws during scrubbing.
            const clocks = new WeakMap();
            const elapsedTime = (v, raw, ui) => {
                const now = performance.now();
                const previous = clocks.get(v);
                if (ui !== null && (ui > raw + 5 || (previous && Math.abs(ui - raw) > 5))) {
                    clocks.set(v, { offset: ui - raw, at: now });
                    return ui;
                }
                if (ui === null && previous && now - previous.at <= 2000) {
                    return Math.max(0, raw + previous.offset);
                }
                clocks.delete(v);
                return raw;
            };

            window.__pitWallMediaTarget = (v, elapsed) => {
                const raw = v.currentTime;
                const display = elapsedTime(v, raw, window.__pitWallReadPlayerUITime());
                const target = raw + (elapsed - display);
                if (!Number.isFinite(target) || target < 0 ||
                    (Number.isFinite(v.duration) && target > v.duration)) return null;
                return target;
            };

            window.__pitWallReadVideoState = () => {
                const v = window.__pitWallFindActiveVideo();
                if (!v) {
                    return { found: false };
                }
                const videoTime = Number.isFinite(v.currentTime) ? v.currentTime : 0;
                const uiTime = window.__pitWallReadPlayerUITime ? window.__pitWallReadPlayerUITime() : null;
                const bestTime = elapsedTime(v, videoTime, uiTime);
                let wallClockMs = null;
                if (typeof v.getStartDate === 'function') {
                    const startDate = v.getStartDate();
                    if (startDate instanceof Date && Number.isFinite(startDate.getTime())) {
                        wallClockMs = startDate.getTime() + (videoTime * 1000);
                    }
                }
                const quality = v.getVideoPlaybackQuality?.();
                return {
                    seeking: Boolean(v.seeking),
                    buffering: Boolean(!v.seeking && !v.paused && v.readyState < 3),
                    totalFrames: quality?.totalVideoFrames ?? null,
                    droppedFrames: quality?.droppedVideoFrames ?? null,
                    found: true,
                    href: window.location.href,
                    currentTime: bestTime,
                    rawVideoTime: videoTime,
                    uiTime,
                    duration: Number.isFinite(v.duration) && v.duration > 0 ? v.duration : null,
                    paused: Boolean(v.paused),
                    muted: Boolean(v.muted),
                    wallClockMs
                };
            };

            window.__pitWallCollectElements = (selector) => {
                const results = [];
                const visit = (root) => {
                    try {
                        root.querySelectorAll(selector).forEach(el => results.push(el));
                        root.querySelectorAll('*').forEach(el => {
                            if (el.shadowRoot) visit(el.shadowRoot);
                        });
                    } catch (_) {}
                };
                visit(document);
                return results;
            };

            window.__pitWallSelectDriverOnboard = (acronym, number, lastName) => {
                const candidates = window.__pitWallCollectElements('button, [role="button"], [role="menuitem"], [role="option"], [data-testid*="channel"], [data-testid*="camera"], [data-testid*="driver"], li');
                const isVisible = (el) => {
                    const r = el.getBoundingClientRect();
                    return r.width >= 16 && r.height >= 16;
                };
                const labelOf = (el) => {
                    const parts = [
                        el.getAttribute('aria-label') || '',
                        el.getAttribute('title') || '',
                        el.getAttribute('data-testid') || '',
                        el.getAttribute('data-channel-name') || '',
                        el.textContent || ''
                    ];
                    return parts.join(' ').replace(/\\s+/g, ' ').trim();
                };
                const numStr = String(number);
                const matchesDriver = (text) => {
                    if (!text || text.length > 90) return false;
                    const lower = text.toLowerCase();
                    if (lastName && lastName.length >= 3 && lower.includes(lastName)) return true;
                    const words = text.toUpperCase().split(/[^A-Z0-9#]+/).filter(Boolean);
                    if (words.includes(acronym) && (words.includes(numStr) || words.includes('#' + numStr))) return true;
                    if (words.length <= 4 && words.includes(acronym)) return true;
                    return false;
                };

                // 1. Direct match inside visible camera rail/menu.
                for (const el of candidates) {
                    if (!isVisible(el)) continue;
                    const label = labelOf(el);
                    if (matchesDriver(label)) {
                        // Prefer clicking the inner button if present.
                        const target = (el.tagName === 'LI' && el.querySelector('button, [role="button"]')) || el;
                        target.click();
                        return 'switched:' + label.slice(0, 60);
                    }
                }

                // 2. Otherwise open the collapsed F1 TV camera/channel switcher toggle (once per cycle).
                if (!window.__pitWallOpenedCameraMenu) {
                    const toggles = candidates.filter(el => {
                        if (!isVisible(el)) return false;
                        const l = labelOf(el).toLowerCase();
                        return l.includes('onboard') || l.includes('camera') || l.includes('channels') || l.includes('driver') || l.includes('perspectives') || l.includes('obc');
                    });
                    if (toggles.length > 0) {
                        window.__pitWallOpenedCameraMenu = true;
                        toggles[0].click();
                        return 'openedMenu:' + labelOf(toggles[0]).slice(0, 60);
                    }
                }

                return 'notFound';
            };
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
    }

    private func startPollingIfNeeded() {
        guard !pollingBox.isRunning else { return }
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                self.pollActiveVideoElement()
                try? await Task.sleep(for: .milliseconds(500)) // 2 Hz lightweight sync poll
            }
        }
        pollingBox.replace(with: task)
    }

    /// Immediately queries the live HTML5 `<video>` element so Sync actions never read a stale cached timestamp.
    public func readLiveVideoState() async -> (found: Bool, elapsed: TimeInterval, isPlaying: Bool, wallClock: Date?) {
        guard let webView else {
            return (false, currentPlaybackTime, isPlaying, currentWallClockTimestamp)
        }
        let script = "window.__pitWallReadVideoState ? window.__pitWallReadVideoState() : { found: false };"
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                let dict = result as? [String: Any]
                let found = (dict?["found"] as? Bool) ?? false
                let elapsed = (dict?["currentTime"] as? NSNumber)?.doubleValue
                let paused = dict?["paused"] as? Bool
                let wallClockMs = (dict?["wallClockMs"] as? NSNumber)?.doubleValue
                let wallClock = wallClockMs.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000.0) : nil }
                Task { @MainActor [weak self] in
                    if found, let elapsed, elapsed.isFinite, elapsed >= 0 {
                        self?.currentPlaybackTime = elapsed
                        self?.hasActiveVideoElement = true
                        if let paused { self?.isPlaying = !paused }
                        self?.currentWallClockTimestamp = wallClock
                        self?.stateUpdateTick += 1
                    }
                    continuation.resume(returning: (
                        found,
                        found ? (elapsed ?? self?.currentPlaybackTime ?? 0) : (self?.currentPlaybackTime ?? 0),
                        found ? !(paused ?? true) : (self?.isPlaying ?? false),
                        wallClock
                    ))
                }
            }
        }
    }

    private func pollActiveVideoElement() {
        guard let webView, !pollInFlight else { return }
        pollInFlight = true
        let script = "window.__pitWallReadVideoState ? window.__pitWallReadVideoState() : { found: false, href: window.location.href };"
        webView.evaluateJavaScript(script) { [weak self, weak webView] result, _ in
            guard let webView, self?.webView === webView else { return }
            self?.pollInFlight = false
            guard let dict = result as? [String: Any] else { return }
            let seeking = dict["seeking"] as? Bool ?? false
            let buffering = dict["buffering"] as? Bool ?? false
            let reason: String? = seeking ? "seeking" : (buffering ? "buffering" : nil)
            let total = (dict["totalFrames"] as? NSNumber)?.intValue
            let dropped = (dict["droppedFrames"] as? NSNumber)?.intValue
            let found = (dict["found"] as? Bool) ?? false
            let hrefString = dict["href"] as? String
            let currentTime = (dict["currentTime"] as? NSNumber)?.doubleValue
            let duration = (dict["duration"] as? NSNumber)?.doubleValue
            let paused = dict["paused"] as? Bool
            let muted = dict["muted"] as? Bool
            let wallClockMs = (dict["wallClockMs"] as? NSNumber)?.doubleValue

            Task { @MainActor [weak self] in
                guard let self, self.webView === webView else { return }
                if self.waitReason != reason {
                    self.waitReason = reason
                    webPlaybackLog.notice("\(self.feedLabel, privacy: .public) wait state: \(reason ?? "clear", privacy: .public)")
                }
                if let total, let dropped {
                    if let last = self.lastQualitySample, total >= last.total + 600, dropped >= last.dropped {
                        webPlaybackLog.notice("\(self.feedLabel, privacy: .public) Web video frames: \(total - last.total, privacy: .public), dropped: \(dropped - last.dropped, privacy: .public)")
                        self.lastQualitySample = (total, dropped)
                    } else if self.lastQualitySample == nil || total < (self.lastQualitySample?.total ?? 0) {
                        self.lastQualitySample = (total, dropped)
                    }
                }
                if let hrefString, let parsedURL = URL(string: hrefString), parsedURL != self.currentURL {
                    self.currentURL = parsedURL
                }
                self.hasActiveVideoElement = found
                guard found else {
                    self.currentWallClockTimestamp = nil
                    self.videoDuration = nil
                    self.stateUpdateTick += 1
                    return
                }

                if let currentTime, currentTime.isFinite, currentTime >= 0 {
                    self.currentPlaybackTime = currentTime
                }
                if let duration, duration.isFinite, duration > 0 {
                    self.videoDuration = duration
                } else {
                    self.videoDuration = nil
                }
                if let paused {
                    self.isPlaying = !paused
                }
                if let wallClockMs, wallClockMs.isFinite, wallClockMs > 0 {
                    self.currentWallClockTimestamp = Date(timeIntervalSince1970: wallClockMs / 1000.0)
                } else {
                    self.currentWallClockTimestamp = nil
                }

                self.stateUpdateTick += 1

                // Enforce initial mute state once per discovered video (important for muted onboard windows),
                // then mirror user toggles made inside the web player's native controls without fighting them.
                if !self.hasEnforcedInitialMuteOnCurrentVideo {
                    self.hasEnforcedInitialMuteOnCurrentVideo = true
                    self.applyMutedState()
                } else if let muted, muted != self.isMuted {
                    self.isSyncingMutedFromDOM = true
                    self.userPreferredMuted = muted
                    self.isMuted = muted
                    self.isSyncingMutedFromDOM = false
                }
            }
        }
    }

    private func applyMutedState() {
        guard let webView else { return }
        let mutedLiteral = userPreferredMuted ? "true" : "false"
        let script = """
        (() => {
            const videos = document.querySelectorAll('video');
            videos.forEach(v => { v.muted = \(mutedLiteral); });
            return videos.length > 0;
        })();
        """
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    private func evaluateControlScript(_ script: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard let webView else {
            completion?(false)
            return
        }
        webView.evaluateJavaScript(script) { result, _ in
            let success = (result as? Bool) ?? false
            guard let completion else { return }
            Task { @MainActor in
                completion(success)
            }
        }
    }
}

/// Thread-safe handle allowing nonisolated `deinit` to cancel the polling task under Swift 6.0.
private final class PollingTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return task != nil && task?.isCancelled == false
    }

    func replace(with newTask: Task<Void, Never>) {
        lock.lock()
        let previous = task
        task = newTask
        lock.unlock()
        previous?.cancel()
    }

    func cancel() {
        lock.lock()
        let previous = task
        task = nil
        lock.unlock()
        previous?.cancel()
    }
}

/// Minimal chrome-free `WKWebView` wrapper configured with the shared persistent F1 TV data store.
public struct F1WebViewWrapper: UIViewRepresentable {
    public let url: URL
    public let backend: WebViewVideoBackend
    public let onOpenPopup: ((URL) -> Void)?

    public init(
        url: URL,
        backend: WebViewVideoBackend,
        onOpenPopup: ((URL) -> Void)? = nil
    ) {
        self.url = url
        self.backend = backend
        self.onOpenPopup = onOpenPopup
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(backend: backend, onOpenPopup: onOpenPopup)
    }

    public func makeUIView(context: Context) -> WKWebView {
        let configuration = SharedWebDataStoreProvider.shared.makeWebViewConfiguration(
            allowsInlinePlayback: true
        )
        configuration.userContentController.addUserScript(
            WebViewVideoBackend.makeChromeMinimalUserScript()
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = SharedWebDataStoreProvider.desktopSafariUserAgent
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        backend.attach(webView)
        context.coordinator.lastRequestedURL = url
        backend.load(url: url)

        return webView
    }

    public func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.backend = backend
        context.coordinator.onOpenPopup = onOpenPopup
        backend.attach(webView)

        if context.coordinator.lastRequestedURL != url {
            context.coordinator.lastRequestedURL = url
            backend.load(url: url)
        }
    }

    public static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        coordinator.backend.detach()
    }

    // MARK: - Coordinator

    @MainActor
    public final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var backend: WebViewVideoBackend
        var onOpenPopup: ((URL) -> Void)?
        var lastRequestedURL: URL?

        init(backend: WebViewVideoBackend, onOpenPopup: ((URL) -> Void)?) {
            self.backend = backend
            self.onOpenPopup = onOpenPopup
            super.init()
        }

        // MARK: WKNavigationDelegate

        public func webView(
            _ webView: WKWebView,
            didStartProvisionalNavigation navigation: WKNavigation!
        ) {
            backend.handleNavigationStarted(url: webView.url)
        }

        public func webView(
            _ webView: WKWebView,
            didFinish navigation: WKNavigation!
        ) {
            backend.handleNavigationFinished(url: webView.url, title: webView.title)
        }

        public func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            backend.handleNavigationFailed(error: error)
        }

        public func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            backend.handleNavigationFailed(error: error)
        }

        public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            backend.handleContentProcessTerminated()
        }

        public func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let targetURL = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let scheme = targetURL.scheme?.lowercased() ?? ""
            let allowedSchemes: Set<String> = ["http", "https", "about", "blob", "data", "file"]
            if allowedSchemes.contains(scheme) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        // MARK: WKUIDelegate

        public func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                if let onOpenPopup {
                    onOpenPopup(url)
                } else {
                    // Load popups/SSO redirects inline when no separate window handler is attached.
                    webView.load(navigationAction.request)
                }
            }
            return nil
        }
    }
}
