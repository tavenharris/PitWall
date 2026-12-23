import Foundation
import Observation
import PitWallShared
import SwiftUI

extension EnvironmentValues {
    @Entry var telemetryUnits: TelemetryUnits = .metric
}

extension Font {
    enum RaceFace: String {
        case display = "ChakraPetch-BoldItalic"
        case bold = "ChakraPetch-Bold"
        case medium = "ChakraPetch-SemiBold"
    }

    static func race(_ size: CGFloat, _ face: RaceFace = .bold, relativeTo style: TextStyle? = nil) -> Font {
        if let style { return .custom(face.rawValue, size: size, relativeTo: style) }
        return .custom(face.rawValue, fixedSize: size)
    }
}

// MARK: - Color Extensions

public extension Color {
    /// Creates an sRGB `Color` from a platform-independent `RGBColor`.
    init(pitWallRGB rgb: RGBColor) {
        self.init(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: 1.0)
    }

    /// Creates an sRGB `Color` from a 6-character hex string (with or without leading `#`).
    init(hex: String) {
        self.init(pitWallRGB: RGBColor(hex: hex))
    }
}

// MARK: - Pit Wall Design Tokens

public enum PitWallPalette {
    public static let liveRed = Color(hex: "FF3B30")
    public static let replayBlue = Color(hex: "38BDF8")
    public static let demoIndigo = Color(hex: "818CF8")
    public static let throttleGreen = Color(hex: "2FD158")
    public static let brakeRed = Color(hex: "FF3B30")
    public static let drsOpenGreen = Color(hex: "30D158")
    public static let drsAvailableAmber = Color(hex: "FFB800")
    public static let fastestPurple = Color(hex: "BF5AF2")
    public static let personalGreen = Color(hex: "30D158")
    public static let slowerYellow = Color(hex: "FFD60A")
    public static let pitCyan = Color(hex: "32ADE6")
    public static let unknownSegment = Color.white.opacity(0.18)
    public static let podiumGold = Color(hex: "FFD447")
    public static let podiumSilver = Color(hex: "E2E8F0")
    public static let podiumBronze = Color(hex: "D98E54")
    public static let cardStroke = Color.white.opacity(0.14)
    public static let cardFill = Color.white.opacity(0.06)
    public static let cardFillStrong = Color.white.opacity(0.11)
}

// MARK: - TrackFlagStatus Helpers

public extension TrackFlagStatus {
    var color: Color {
        switch self {
        case .green:
            Color(hex: "30D158")
        case .yellow:
            Color(hex: "FFD60A")
        case .doubleYellow:
            Color(hex: "FFA000")
        case .safetyCar:
            Color(hex: "FF9F0A")
        case .virtualSafetyCar:
            Color(hex: "FFB800")
        case .red:
            Color(hex: "FF3B30")
        case .chequered:
            Color(hex: "F2F4F8")
        }
    }

    var accentTint: Color {
        switch self {
        case .green:
            color.opacity(0.18)
        case .yellow, .doubleYellow:
            color.opacity(0.24)
        case .safetyCar, .virtualSafetyCar:
            color.opacity(0.28)
        case .red:
            color.opacity(0.32)
        case .chequered:
            Color.white.opacity(0.18)
        }
    }

    var label: String {
        switch self {
        case .green: "TRACK CLEAR"
        case .yellow: "YELLOW FLAG"
        case .doubleYellow: "DOUBLE YELLOW"
        case .safetyCar: "SAFETY CAR"
        case .virtualSafetyCar: "VIRTUAL SC"
        case .red: "RED FLAG"
        case .chequered: "CHEQUERED"
        }
    }

    var shortLabel: String {
        switch self {
        case .green: "GREEN"
        case .yellow: "YEL"
        case .doubleYellow: "2× YEL"
        case .safetyCar: "SC"
        case .virtualSafetyCar: "VSC"
        case .red: "RED"
        case .chequered: "FIN"
        }
    }

    var symbolName: String {
        switch self {
        case .green: "flag.fill"
        case .yellow: "exclamationmark.triangle.fill"
        case .doubleYellow: "exclamationmark.2"
        case .safetyCar: "car.fill"
        case .virtualSafetyCar: "timer"
        case .red: "octagon.fill"
        case .chequered: "flag.checkered"
        }
    }

    var isAlertActive: Bool {
        self != .green
    }

    var isCritical: Bool {
        switch self {
        case .doubleYellow, .safetyCar, .virtualSafetyCar, .red:
            true
        case .green, .yellow, .chequered:
            false
        }
    }
}

// MARK: - TireCompound Helpers

public extension TireCompound {
    var color: Color {
        switch self {
        case .soft: Color(hex: "FF2B2B")
        case .medium: Color(hex: "FFD426")
        case .hard: Color(hex: "F0F2F5")
        case .intermediate: Color(hex: "27C96F")
        case .wet: Color(hex: "1E90FF")
        case .unknown: Color.white.opacity(0.45)
        }
    }

    var label: String {
        switch self {
        case .soft: "SOFT"
        case .medium: "MEDIUM"
        case .hard: "HARD"
        case .intermediate: "INTER"
        case .wet: "WET"
        case .unknown: "UNKNOWN"
        }
    }

    var shortLabel: String {
        shortCode
    }
}

// MARK: - Sector & Mini-Sector Helpers

public extension MiniSectorStatus {
    var color: Color {
        switch self {
        case .completed: .white
        case .unknown: PitWallPalette.unknownSegment
        case .yellow: PitWallPalette.slowerYellow
        case .green: PitWallPalette.personalGreen
        case .purple: PitWallPalette.fastestPurple
        case .pitLane: PitWallPalette.pitCyan
        }
    }

    var label: String {
        switch self {
        case .completed: "Completed without a recorded color"
        case .unknown: "No Data"
        case .yellow: "Slower"
        case .green: "Personal Best"
        case .purple: "Overall Fastest"
        case .pitLane: "Pit Lane"
        }
    }
}

public extension SectorStatus {
    var color: Color {
        switch self {
        case .none: Color.white.opacity(0.78)
        case .yellow: PitWallPalette.slowerYellow
        case .green: PitWallPalette.personalGreen
        case .purple: PitWallPalette.fastestPurple
        }
    }

    var pillTint: Color {
        switch self {
        case .none: Color.white.opacity(0.06)
        case .yellow: PitWallPalette.slowerYellow.opacity(0.16)
        case .green: PitWallPalette.personalGreen.opacity(0.18)
        case .purple: PitWallPalette.fastestPurple.opacity(0.22)
        }
    }

    var shortTag: String? {
        switch self {
        case .none: nil
        case .yellow: "SLOW"
        case .green: "PB"
        case .purple: "FAST"
        }
    }
}

// MARK: - Time & Clock Formatters

public enum PitWallUIFormatter {
    public static func formatElapsed(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds.rounded(.down)))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public static func formatWallClock(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = components.second ?? 0
        return String(format: "%02d:%02d:%02d", hour, minute, second)
    }

    public static func formatPlaybackRate(_ rate: Double) -> String {
        if rate.rounded() == rate {
            return String(format: "%.0f×", rate)
        }
        return String(format: "%.1f×", rate)
    }

    public static func formatRPM(_ rpm: Int) -> String {
        guard rpm > 0 else { return "—" }
        return rpm.formatted(.number.grouping(.automatic))
    }
}

// MARK: - Reusable Micro Views

/// Subtle pulsing dot used for LIVE session badges and active critical indicators.
@MainActor
public struct PitWallPulseDot: View {
    private let color: Color
    private let diameter: CGFloat
    private let isActive: Bool
    @State private var isPulsing = false

    public init(color: Color, diameter: CGFloat = 8, isActive: Bool = true) {
        self.color = color
        self.diameter = diameter
        self.isActive = isActive
    }

    public var body: some View {
        ZStack {
            if isActive {
                Circle()
                    .fill(color.opacity(0.45))
                    .frame(width: diameter, height: diameter)
                    .scaleEffect(isPulsing ? 1.9 : 0.9)
                    .opacity(isPulsing ? 0.0 : 0.85)
            }
            Circle()
                .fill(color)
                .frame(width: diameter, height: diameter)
        }
        .frame(width: diameter * 1.9, height: diameter * 1.9)
        .onAppear {
            guard isActive else { return }
            withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: false)) {
                isPulsing = true
            }
        }
        .onChange(of: isActive) { _, active in
            if active {
                isPulsing = false
                withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: false)) {
                    isPulsing = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    isPulsing = false
                }
            }
        }
    }
}

/// Circular Pirelli-style tire compound ring badge.
@MainActor
public struct TireCompoundBadge: View {
    private let compound: TireCompound
    private let size: CGFloat

    public init(compound: TireCompound, size: CGFloat = 24) {
        self.compound = compound
        self.size = size
    }

    public var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.28))
            Circle()
                .strokeBorder(compound.color, lineWidth: max(2.0, size * 0.12))
            Text(compound.shortCode)
                .font(.race(size * 0.48))
                .foregroundStyle(compound.color)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("\(compound.label) tire")
    }
}

// MARK: - App Settings Store

/// Persistent `UserDefaults`-backed configuration store for OpenF1, F1 TV, and default sync delay.
@MainActor
@Observable
public final class AppSettingsStore {
    public enum Keys {
        public static let telemetryUnits = "com.pitwallspatial.settings.telemetryUnits"
        public static let openF1APIToken = "com.pitwallspatial.settings.openF1APIToken"
        public static let openF1WebSocketURL = "com.pitwallspatial.settings.openF1WebSocketURL"
        public static let preferredDelayOffset = "com.pitwallspatial.settings.preferredDelayOffset"
        public static let f1TVBaseURL = "com.pitwallspatial.settings.f1TVBaseURL"
    }

    public var telemetryUnits: TelemetryUnits {
        didSet { defaults.set(telemetryUnits.rawValue, forKey: Keys.telemetryUnits) }
    }

    public var openF1APIToken: String {
        didSet {
            defaults.set(openF1APIToken, forKey: Keys.openF1APIToken)
        }
    }

    public var openF1WebSocketURL: String {
        didSet {
            defaults.set(openF1WebSocketURL, forKey: Keys.openF1WebSocketURL)
        }
    }

    public var preferredDelayOffset: TimeInterval {
        didSet {
            let clamped = SyncClockState.clampDelay(preferredDelayOffset)
            defaults.set(clamped, forKey: Keys.preferredDelayOffset)
            if clamped != preferredDelayOffset {
                preferredDelayOffset = clamped
            }
        }
    }

    public var f1TVBaseURL: String {
        didSet {
            defaults.set(f1TVBaseURL, forKey: Keys.f1TVBaseURL)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.telemetryUnits = TelemetryUnits(rawValue: defaults.string(forKey: Keys.telemetryUnits) ?? "") ?? .metric
        self.openF1APIToken = defaults.string(forKey: Keys.openF1APIToken) ?? ""
        self.openF1WebSocketURL = defaults.string(forKey: Keys.openF1WebSocketURL) ?? ""
        if defaults.object(forKey: Keys.preferredDelayOffset) != nil {
            self.preferredDelayOffset = SyncClockState.clampDelay(defaults.double(forKey: Keys.preferredDelayOffset))
        } else {
            self.preferredDelayOffset = SyncClockState.defaultLiveDelaySeconds
        }
        let savedF1URL = defaults.string(forKey: Keys.f1TVBaseURL) ?? ""
        self.f1TVBaseURL = savedF1URL.isEmpty ? PitWallConstants.defaultF1TVURL.absoluteString : savedF1URL
    }

    /// Trimmed API token, returning `nil` when empty.
    public var sanitizedAPIToken: String? {
        let trimmed = openF1APIToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Convenience lookup for views that trigger live mode without holding an `AppSettingsStore` reference.
    public static func storedAPIToken(defaults: UserDefaults = .standard) -> String? {
        let trimmed = (defaults.string(forKey: Keys.openF1APIToken) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Parsed custom WebSocket/MQTT URL when valid.
    public var resolvedWebSocketURL: URL? {
        let trimmed = openF1WebSocketURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            return nil
        }
        let allowedSchemes: Set<String> = ["ws", "wss", "http", "https", "mqtt", "mqtts"]
        guard allowedSchemes.contains(scheme), url.host != nil else {
            return nil
        }
        return url
    }

    /// Parsed F1 TV base URL falling back to `PitWallConstants.defaultF1TVURL`.
    public var resolvedF1TVURL: URL {
        let trimmed = f1TVBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"), url.host != nil else {
            return PitWallConstants.defaultF1TVURL
        }
        return url
    }

    public func resetToDefaults() {
        telemetryUnits = .metric
        openF1APIToken = ""
        openF1WebSocketURL = ""
        preferredDelayOffset = SyncClockState.defaultLiveDelaySeconds
        f1TVBaseURL = PitWallConstants.defaultF1TVURL.absoluteString
    }
}
