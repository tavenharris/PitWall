import Foundation
import PitWallShared
import SwiftUI

/// Selects which playback engine drives a `SpatialVideoPlayerView` window.
public enum VideoBackendMode: String, CaseIterable, Sendable, Identifiable {
    case webView
    case avPlayer

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .webView: "WebView"
        case .avPlayer: "AVPlayer"
        }
    }

    public var shortLabel: String {
        switch self {
        case .webView: "Web"
        case .avPlayer: "AV"
        }
    }

    public var systemImageName: String {
        switch self {
        case .webView: "globe"
        case .avPlayer: "play.rectangle"
        }
    }
}

/// Unified main-actor contract implemented by both web (`WKWebView`) and native (`AVPlayer`) video backends.
@MainActor
public protocol VideoPlayerBackend: AnyObject {
    /// Current media playback offset in seconds.
    var currentPlaybackTime: TimeInterval { get }
    /// Absolute wall-clock timestamp embedded in the stream (e.g. HLS `EXT-X-PROGRAM-DATE-TIME`), if available.
    var currentWallClockTimestamp: Date? { get }
    /// Whether the underlying player is actively playing media.
    var isPlaying: Bool { get }
    /// Whether audio output is muted.
    var isMuted: Bool { get set }
    /// Whether the backend is actively loading or buffering the initial frame.
    var isLoading: Bool { get }
    /// Human-readable error message when navigation or playback fails.
    var errorDescription: String? { get }
    /// Display identifier for the backend implementation.
    var backendName: String { get }

    func load(url: URL)
    func play()
    func pause()
    func seek(to seconds: TimeInterval)
    func reload()
}

/// Utilities for classifying stream URLs and normalizing user-entered links.
public enum VideoStreamURLClassifier: Sendable {
    /// File extensions best handled natively by `AVPlayer` instead of `WKWebView`.
    public static let directMediaExtensions: Set<String> = [
        "mp4", "mov", "m3u8", "m4v", "m3u"
    ]

    /// Public Apple sample HLS stream for verifying `AVPlayer` playback and timeline sync.
    public static let sampleHLSStreamURL = URL(
        string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8"
    )!

    /// Returns `true` when the URL targets a direct media asset or local file playable by `AVPlayer`.
    public static func isDirectMediaURL(_ url: URL) -> Bool {
        if url.isFileURL {
            return true
        }
        let ext = url.pathExtension.lowercased()
        if directMediaExtensions.contains(ext) {
            return true
        }
        // Catch HLS URLs where `.m3u8` sits inside query parameters or path segments without extension.
        let lowerPath = url.path.lowercased()
        return lowerPath.contains(".m3u8") || lowerPath.contains(".mp4")
    }

    /// Chooses the default backend mode for a given `VideoFeedConfig`.
    public static func recommendedBackend(for config: VideoFeedConfig) -> VideoBackendMode {
        if config.isLocalFallback || isDirectMediaURL(config.url) {
            return .avPlayer
        }
        return .webView
    }

    /// Parses and validates a user-entered stream URL (prepending `https://` when scheme is omitted).
    public static func normalizedURL(from rawString: String) -> URL? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let parsed = URL(string: trimmed), let scheme = parsed.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                return parsed.host?.isEmpty == false ? parsed : nil
            case "file":
                return parsed
            default:
                return nil
            }
        }

        // Fall back to prepending HTTPS for convenience when users paste bare domains (e.g. f1tv.formula1.com).
        let candidate = "https://\(trimmed)"
        guard let parsed = URL(string: candidate), parsed.host?.isEmpty == false else {
            return nil
        }
        return parsed
    }
}

/// Shared file-local helper mapping platform-independent `RGBColor` to SwiftUI `Color`.
enum VideoPlayerTheme {
    static func color(from rgb: RGBColor) -> Color {
        Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    static func accentColor(for feedType: VideoFeedType, drivers: [DriverInfo]) -> Color {
        switch feedType {
        case .mainBroadcast:
            return Color(red: 0.90, green: 0.16, blue: 0.18) // F1 broadcast red
        case .driverOnboard(let driverNumber, _):
            if let driver = drivers.first(where: { $0.driverNumber == driverNumber }) {
                return color(from: driver.teamColorRGB)
            }
            return Color(red: 0.22, green: 0.68, blue: 0.98)
        case .timingChannel:
            return Color(red: 0.18, green: 0.80, blue: 0.72)
        case .customURL:
            return Color(red: 0.56, green: 0.62, blue: 0.96)
        }
    }

    static func formatClock(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func formatClockWithHours(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
}
