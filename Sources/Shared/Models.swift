import Foundation
import simd

// MARK: - Color Helper (Platform-Independent)

public struct RGBColor: Codable, Hashable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }

    public init(hex: String) {
        let cleaned = hex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        guard cleaned.count == 6, Scanner(string: cleaned).scanHexInt64(&value) else {
            self.red = 0.85
            self.green = 0.85
            self.blue = 0.88
            return
        }
        self.red = Double((value >> 16) & 0xFF) / 255.0
        self.green = Double((value >> 8) & 0xFF) / 255.0
        self.blue = Double(value & 0xFF) / 255.0
    }
}

// MARK: - Circuit Geometry

public struct CircuitCorner: Codable, Hashable, Sendable, Identifiable {
    public var id: String { "\(number)\(letter)" }
    public let number: Int
    public let letter: String
    /// Raw circuit coordinate (x, y horizontal, z elevation).
    public let position: SIMD3<Float>
    /// Direction angle in degrees from MultiViewer circuit metadata.
    public let angle: Float
    /// Track distance length marker if provided.
    public let length: Float

    public init(
        number: Int,
        letter: String = "",
        position: SIMD3<Float>,
        angle: Float = 0,
        length: Float = 0
    ) {
        self.number = number
        self.letter = letter
        self.position = position
        self.angle = angle
        self.length = length
    }

    public var label: String {
        "\(number)\(letter)"
    }
}

public struct MarshalSector: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { number }
    public let number: Int
    /// Raw circuit coordinate (x, y horizontal, z elevation).
    public let position: SIMD3<Float>
    public let angle: Float
    public let length: Float
    /// Start index (inclusive) in `CircuitLayout.trackPoints` mapped to this marshal sector.
    public let trackStartIndex: Int
    /// End index (inclusive) in `CircuitLayout.trackPoints` mapped to this marshal sector.
    public let trackEndIndex: Int
    /// Normalized spline fraction [0, 1] where this sector begins.
    public let trackFractionStart: Float
    /// Normalized spline fraction [0, 1] where this sector ends.
    public let trackFractionEnd: Float

    public init(
        number: Int,
        position: SIMD3<Float>,
        angle: Float = 0,
        length: Float = 0,
        trackStartIndex: Int = 0,
        trackEndIndex: Int = 0,
        trackFractionStart: Float = 0,
        trackFractionEnd: Float = 0
    ) {
        self.number = number
        self.position = position
        self.angle = angle
        self.length = length
        self.trackStartIndex = trackStartIndex
        self.trackEndIndex = trackEndIndex
        self.trackFractionStart = trackFractionStart
        self.trackFractionEnd = trackFractionEnd
    }
}

public struct CircuitLayout: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { circuitKey }
    public let circuitKey: Int
    public let year: Int
    public let name: String
    public let country: String
    public let location: String
    /// Map rotation in degrees (matches official F1TV / MultiViewer orientation).
    public let rotation: Float
    /// Ordered centerline points in raw circuit coordinates (x, y horizontal, z elevation).
    public let trackPoints: [SIMD3<Float>]
    public let estimatedLapKilometers: Double?
    public let corners: [CircuitCorner]
    public let marshalSectors: [MarshalSector]

    public init(
        circuitKey: Int,
        year: Int = 2025,
        name: String,
        country: String = "",
        location: String = "",
        rotation: Float = 0,
        trackPoints: [SIMD3<Float>],
        estimatedLapKilometers: Double? = nil,
        corners: [CircuitCorner] = [],
        marshalSectors: [MarshalSector] = []
    ) {
        self.circuitKey = circuitKey
        self.year = year
        self.name = name
        self.country = country
        self.location = location
        self.rotation = rotation
        self.trackPoints = trackPoints
        self.estimatedLapKilometers = estimatedLapKilometers
        self.corners = corners
        self.marshalSectors = marshalSectors
    }
}

// MARK: - Drivers

public struct DriverInfo: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { driverNumber }
    public let driverNumber: Int
    public let acronym: String
    public let fullName: String
    public let teamName: String
    public let teamColorHex: String
    public let headshotURL: URL?

    public init(
        driverNumber: Int,
        acronym: String,
        fullName: String,
        teamName: String = "",
        teamColorHex: String,
        headshotURL: URL? = nil
    ) {
        self.driverNumber = driverNumber
        self.acronym = acronym
        self.fullName = fullName
        self.teamName = teamName
        self.teamColorHex = teamColorHex
        self.headshotURL = headshotURL
    }

    public var normalizedHex: String {
        let stripped = teamColorHex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        return stripped.count == 6 ? stripped.uppercased() : "D8D8E0"
    }

    public var teamColorRGB: RGBColor {
        RGBColor(hex: normalizedHex)
    }
}

// MARK: - Telemetry Frame

public struct TelemetryFrame: Codable, Hashable, Sendable {
    public let timestamp: Date
    public let driverNumber: Int
    /// Raw F1 / circuit coordinate (x, y horizontal, z elevation).
    public let position: SIMD3<Float>
    /// Speed in km/h.
    public let speed: Int
    /// Gear 0 (Neutral) .. 8.
    public let gear: Int
    /// Throttle percentage 0 .. 100.
    public let throttle: Int
    /// Brake percentage / pressure 0 .. 100.
    public let brake: Int
    /// Raw F1 DRS status integer (0/1 off, 8 eligible, 10/12/14 active).
    public let drs: Int
    /// Engine RPM (0 when unavailable).
    public let rpm: Int

    public init(
        timestamp: Date,
        driverNumber: Int,
        position: SIMD3<Float>,
        speed: Int,
        gear: Int,
        throttle: Int,
        brake: Int,
        drs: Int,
        rpm: Int = 0
    ) {
        self.timestamp = timestamp
        self.driverNumber = driverNumber
        self.position = position
        self.speed = speed
        self.gear = gear
        self.throttle = throttle
        self.brake = brake
        self.drs = drs
        self.rpm = rpm
    }

    public var isDRSActive: Bool {
        drs >= 10
    }

    public var isDRSEligible: Bool {
        drs == 8
    }

    public var drsDisplayState: String {
        if isDRSActive { return "OPEN" }
        if isDRSEligible { return "AVAIL" }
        return "OFF"
    }
}

// MARK: - Flags, Tires, Mini-Sectors

public enum TrackFlagStatus: String, Codable, Hashable, Sendable {
    case green = "GREEN"
    case yellow = "YELLOW"
    case doubleYellow = "DOUBLE YELLOW"
    case safetyCar = "SAFETY CAR"
    case virtualSafetyCar = "VSC"
    case red = "RED"
    case chequered = "CHEQUERED"

    public static func from(flag flag: String?, category: String?, message: String? = nil) -> TrackFlagStatus {
        let f = (flag ?? "").uppercased()
        let c = (category ?? "").uppercased()
        let m = (message ?? "").uppercased()

        if c.contains("SAFETYCAR") || m.contains("SAFETY CAR") {
            if m.contains("VIRTUAL") || m.contains("VSC") {
                return .virtualSafetyCar
            }
            if m.contains("ENDING") || m.contains("IN THIS LAP") {
                return .yellow
            }
            return .safetyCar
        }
        let isStewardOrNote = m.contains("INFRINGEMENT")
            || m.contains("NOTED")
            || m.contains("INVESTIGATION")
            || m.contains("PENALTY")
            || m.contains("NO FURTHER")

        if f.contains("CHEQUERED") || f.contains("CHECKERED")
            || m.contains("CHEQUERED FLAG") || m.contains("CHECKERED FLAG") {
            return .chequered
        }
        if !isStewardOrNote {
            if m.contains("SESSION ABORTED") || m.contains("RACE SUSPENDED") { return .red }
            if f == "RED" || f.contains("RED FLAG") || m.contains("RED FLAG") { return .red }
        }
        if f.contains("DOUBLE") { return .doubleYellow }
        if f.contains("YELLOW") { return .yellow }
        return .green
    }
}

public enum TireCompound: String, Codable, Hashable, Sendable {
    case soft = "SOFT"
    case medium = "MEDIUM"
    case hard = "HARD"
    case intermediate = "INTERMEDIATE"
    case wet = "WET"
    case unknown = "UNKNOWN"

    public var shortCode: String {
        switch self {
        case .soft: "S"
        case .medium: "M"
        case .hard: "H"
        case .intermediate: "I"
        case .wet: "W"
        case .unknown: "?"
        }
    }

    public static func from(compound raw: String?) -> TireCompound {
        switch (raw ?? "").uppercased() {
        case "SOFT", "S": .soft
        case "MEDIUM", "M": .medium
        case "HARD", "H": .hard
        case "INTERMEDIATE", "INTER", "I": .intermediate
        case "WET", "FULL WET", "W": .wet
        default: .unknown
        }
    }
}

public struct TireInfo: Codable, Hashable, Sendable {
    public let compound: TireCompound
    public let ageLaps: Int
    public let stintNumber: Int

    public init(compound: TireCompound, ageLaps: Int, stintNumber: Int = 1) {
        self.compound = compound
        self.ageLaps = max(0, ageLaps)
        self.stintNumber = max(1, stintNumber)
    }
}

public enum MiniSectorStatus: Int, Codable, Hashable, Sendable {
    case completed = -1 // Local display state when a split has no recorded color.
    case unknown = 0
    case yellow = 2048
    case green = 2049
    case purple = 2051
    case pitLane = 2064

    public static func from(segmentCode: Int?) -> MiniSectorStatus {
        guard let code = segmentCode else { return .unknown }
        switch code {
        case 2048: return .yellow
        case 2049: return .green
        case 2051: return .purple
        case 2064: return .pitLane
        default: return .unknown
        }
    }
}

public enum SectorStatus: String, Codable, Hashable, Sendable {
    case none
    case yellow
    case green
    case purple
}

public struct DriverSectorTimes: Codable, Hashable, Sendable {
    public let s1: TimeInterval?
    public let s2: TimeInterval?
    public let s3: TimeInterval?
    public let s1Status: SectorStatus
    public let s2Status: SectorStatus
    public let s3Status: SectorStatus

    public init(
        s1: TimeInterval? = nil,
        s2: TimeInterval? = nil,
        s3: TimeInterval? = nil,
        s1Status: SectorStatus = .none,
        s2Status: SectorStatus = .none,
        s3Status: SectorStatus = .none
    ) {
        self.s1 = s1
        self.s2 = s2
        self.s3 = s3
        self.s1Status = s1Status
        self.s2Status = s2Status
        self.s3Status = s3Status
    }
}

public struct DriverTimingEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { driverNumber }
    public let driverNumber: Int
    public let position: Int
    /// Formatted gap to leader (e.g., "LEADER", "+2.418", "+1 LAP").
    public let gapToLeader: String
    /// Formatted interval to car ahead (e.g., "—", "+0.842").
    public let intervalText: String
    public let lastLapTime: TimeInterval?
    public let bestLapTime: TimeInterval?
    public let isInPit: Bool
    public let isRetired: Bool
    public let isFinished: Bool
    public let pitStops: Int

    public init(
        driverNumber: Int,
        position: Int,
        gapToLeader: String = "—",
        intervalText: String = "—",
        lastLapTime: TimeInterval? = nil,
        bestLapTime: TimeInterval? = nil,
        isInPit: Bool = false,
        isRetired: Bool = false,
        isFinished: Bool = false,
        pitStops: Int = 0
    ) {
        self.driverNumber = driverNumber
        self.position = position
        self.gapToLeader = gapToLeader
        self.intervalText = intervalText
        self.lastLapTime = lastLapTime
        self.bestLapTime = bestLapTime
        self.isInPit = isInPit
        self.isRetired = isRetired
        self.isFinished = isFinished
        self.pitStops = pitStops
    }
}

// MARK: - Race Control

public struct RaceControlMessage: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let date: Date
    public let lapNumber: Int?
    public let category: String
    public let flag: TrackFlagStatus?
    public let scope: String?
    public let sector: Int?
    public let driverNumber: Int?
    public let message: String

    public init(
        id: String = UUID().uuidString,
        date: Date,
        lapNumber: Int? = nil,
        category: String,
        flag: TrackFlagStatus? = nil,
        scope: String? = nil,
        sector: Int? = nil,
        driverNumber: Int? = nil,
        message: String
    ) {
        self.id = id
        self.date = date
        self.lapNumber = lapNumber
        self.category = category
        self.flag = flag
        self.scope = scope
        self.sector = sector
        self.driverNumber = driverNumber
        self.message = message
    }
}

// MARK: - Timing Snapshot

public struct StewardStatus: Codable, Hashable, Sendable {
    public var investigations = Set<Int>()
    public var penalties = Set<Int>()

    public init() {}
}

public enum QualifyingClock: Codable, Hashable, Sendable {
    case running(until: Date)
    case stopped(seconds: Int)

    public func secondsLeft(at date: Date) -> Int {
        switch self {
        case .running(let end): max(0, Int(ceil(end.timeIntervalSince(date))))
        case .stopped(let seconds): seconds
        }
    }
}

public struct TimingSnapshot: Codable, Hashable, Sendable {
    public let qualifyingClock: QualifyingClock?
    public let qualifyingPhase: String?
    public let qualifyingParticipants: Set<Int>?

    public func mapDrivers(from drivers: [DriverInfo]) -> [DriverInfo] {
        let retired = Set(positions.lazy.filter(\.isRetired).map(\.driverNumber))
        return drivers.filter {
            !retired.contains($0.driverNumber) && (qualifyingParticipants?.contains($0.driverNumber) ?? true)
        }
    }

    public let timestamp: Date
    public let lapNumber: Int
    public let totalLaps: Int
    /// Ordered classification entries (P1 .. PN).
    public let positions: [DriverTimingEntry]
    /// Map of `driverNumber` -> interval in seconds to the car directly ahead (`nil` for leader or lapped).
    public let intervals: [Int: TimeInterval?]
    /// Map of `driverNumber` -> sector 1/2/3 durations and best/slower statuses.
    public let sectorTimes: [Int: DriverSectorTimes]
    /// Map of `driverNumber` -> active tire compound and age.
    public let tireCompound: [Int: TireInfo]
    /// Map of `driverNumber` -> 3 sector arrays of mini-sector statuses `[S1, S2, S3]`.
    public let miniSectors: [Int: [[MiniSectorStatus]]]
    /// Global track flag status.
    public let flagStatus: TrackFlagStatus
    /// Map of marshal `sectorNumber` -> sector-specific flag status.
    public let sectorFlags: [Int: TrackFlagStatus]
    /// Recent FIA Race Control messages, newest first.
    public let activeMessages: [RaceControlMessage]
    public let stewards: StewardStatus

    public var fastestLapDriver: Int? {
        positions.filter { row in
            guard let time = row.bestLapTime, time.isFinite, time > 0 else { return false }
            return qualifyingParticipants?.contains(row.driverNumber) ?? true
        }.min { ($0.bestLapTime ?? .infinity) < ($1.bestLapTime ?? .infinity) }?.driverNumber
    }

    public init(
        qualifyingClock: QualifyingClock? = nil,
        qualifyingPhase: String? = nil,
        qualifyingParticipants: Set<Int>? = nil,
        timestamp: Date = .distantPast,
        lapNumber: Int = 0,
        totalLaps: Int = 0,
        positions: [DriverTimingEntry] = [],
        intervals: [Int: TimeInterval?] = [:],
        sectorTimes: [Int: DriverSectorTimes] = [:],
        tireCompound: [Int: TireInfo] = [:],
        miniSectors: [Int: [[MiniSectorStatus]]] = [:],
        flagStatus: TrackFlagStatus = .green,
        sectorFlags: [Int: TrackFlagStatus] = [:],
        activeMessages: [RaceControlMessage] = [],
        stewards: StewardStatus = .init()
    ) {
        self.qualifyingClock = qualifyingClock
        self.qualifyingPhase = qualifyingPhase
        self.qualifyingParticipants = qualifyingParticipants
        self.timestamp = timestamp
        self.lapNumber = lapNumber
        self.totalLaps = totalLaps
        self.positions = positions
        self.intervals = intervals
        self.sectorTimes = sectorTimes
        self.tireCompound = tireCompound
        self.miniSectors = miniSectors
        self.flagStatus = flagStatus
        self.sectorFlags = sectorFlags
        self.activeMessages = activeMessages
        self.stewards = stewards
    }

    public static let empty = TimingSnapshot()
}

// MARK: - Sync Clock State

public enum PlaybackMode: Equatable, Hashable, Codable, Sendable {
    case replay(sessionKey: Int)
    case live

    public var isLive: Bool {
        if case .live = self { return true }
        return false
    }

    public var sessionKey: Int? {
        if case .replay(let key) = self { return key }
        return nil
    }
}

public struct SyncClockState: Codable, Hashable, Sendable {
    public static let defaultLiveDelaySeconds: TimeInterval = -45.0
    public static let minDelaySeconds: TimeInterval = -90.0
    public static let maxDelaySeconds: TimeInterval = 0.0
    public static let delayStepSeconds: TimeInterval = 0.5

    public var playbackMode: PlaybackMode
    public var currentPlaybackTime: Date
    public var sessionStartTime: Date
    public var sessionEndTime: Date
    /// Negative offset relative to real-time broadcast / live clock (default `-45.0` = 45s behind).
    public var delayOffsetSeconds: TimeInterval
    public var isPlaying: Bool
    public var playbackRate: Double

    public init(
        playbackMode: PlaybackMode = .replay(sessionKey: 999901),
        currentPlaybackTime: Date = Date(),
        sessionStartTime: Date = Date(),
        sessionEndTime: Date = Date().addingTimeInterval(120),
        delayOffsetSeconds: TimeInterval = SyncClockState.defaultLiveDelaySeconds,
        isPlaying: Bool = true,
        playbackRate: Double = 1.0
    ) {
        self.playbackMode = playbackMode
        self.currentPlaybackTime = currentPlaybackTime
        self.sessionStartTime = sessionStartTime
        self.sessionEndTime = sessionEndTime
        self.delayOffsetSeconds = Self.clampDelay(delayOffsetSeconds)
        self.isPlaying = isPlaying
        self.playbackRate = playbackRate
    }

    public static func clampDelay(_ value: TimeInterval) -> TimeInterval {
        let clamped = min(max(value, minDelaySeconds), maxDelaySeconds)
        return (clamped / delayStepSeconds).rounded() * delayStepSeconds
    }

    /// Computes the target data timestamp after applying `delayOffsetSeconds`.
    /// Because `delayOffsetSeconds` is negative (e.g. `-45.0`), adding it looks 45s into the past.
    public func effectiveTimestamp(referenceNow: Date = Date()) -> Date {
        switch playbackMode {
        case .live:
            return referenceNow.addingTimeInterval(delayOffsetSeconds)
        case .replay:
            let delayed = currentPlaybackTime.addingTimeInterval(delayOffsetSeconds)
            if sessionEndTime > sessionStartTime {
                return min(max(delayed, sessionStartTime), sessionEndTime)
            }
            return delayed
        }
    }

    /// Normalized progress [0, 1] across the current replay session window.
    public var replayProgress: Double {
        let duration = sessionEndTime.timeIntervalSince(sessionStartTime)
        guard duration > 0 else { return 0 }
        return min(max(currentPlaybackTime.timeIntervalSince(sessionStartTime) / duration, 0), 1)
    }
}

// MARK: - Sessions

public struct SessionSummary: Codable, Hashable, Sendable, Identifiable {
    public var isQualifying: Bool {
        [sessionType, sessionName].contains {
            $0.localizedCaseInsensitiveContains("qualifying") || $0.localizedCaseInsensitiveContains("shootout")
        }
    }

    public var id: Int { sessionKey }
    public let sessionKey: Int
    public let meetingKey: Int
    public let sessionName: String
    public let sessionType: String
    public let circuitKey: Int
    public let circuitShortName: String
    public let countryName: String
    public let location: String
    public let year: Int
    public let dateStart: Date
    public let dateEnd: Date
    public let isDemo: Bool

    public init(
        sessionKey: Int,
        meetingKey: Int,
        sessionName: String,
        sessionType: String = "Race",
        circuitKey: Int,
        circuitShortName: String,
        countryName: String,
        location: String,
        year: Int,
        dateStart: Date,
        dateEnd: Date,
        isDemo: Bool = false
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.sessionName = sessionName
        self.sessionType = sessionType
        self.circuitKey = circuitKey
        self.circuitShortName = circuitShortName
        self.countryName = countryName
        self.location = location
        self.year = year
        self.dateStart = dateStart
        self.dateEnd = dateEnd
        self.isDemo = isDemo
    }

    public var displayTitle: String {
        "\(year) \(countryName) — \(sessionName)"
    }
}

// MARK: - Multi-Window Video Player Config

public enum VideoFeedType: Codable, Hashable, Sendable {
    case mainBroadcast
    case driverOnboard(driverNumber: Int, acronym: String)
    case timingChannel
    case customURL(URL)

    public var badgeText: String {
        switch self {
        case .mainBroadcast: "MAIN FEED"
        case .driverOnboard(_, let acronym): "\(acronym) ONBOARD"
        case .timingChannel: "DATA CHANNEL"
        case .customURL: "STREAM"
        }
    }
}

public struct VideoFeedConfig: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let feedType: VideoFeedType
    public let url: URL
    public let isLocalFallback: Bool
    public let isMuted: Bool

    public init(
        id: UUID = UUID(),
        title: String,
        feedType: VideoFeedType,
        url: URL,
        isLocalFallback: Bool = false,
        isMuted: Bool = false
    ) {
        self.id = id
        self.title = title
        self.feedType = feedType
        self.url = url
        self.isLocalFallback = isLocalFallback
        self.isMuted = isMuted
    }

    public var isOnboard: Bool {
        if case .driverOnboard = feedType { return true }
        return false
    }

    public static let defaultMainBroadcastURL = URL(string: "https://f1tv.formula1.com")!
    public static let mainBroadcastID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    public static func driverOnboardID(for driverNumber: Int) -> UUID {
        let clamped = max(0, min(driverNumber, 999))
        return UUID(uuidString: String(format: "00000000-0000-4000-8001-%012d", clamped)) ?? UUID()
    }

    public static func mainBroadcast(url: URL = defaultMainBroadcastURL) -> VideoFeedConfig {
        VideoFeedConfig(
            id: mainBroadcastID,
            title: "F1 TV — Main Feed",
            feedType: .mainBroadcast,
            url: url,
            isLocalFallback: false,
            isMuted: false
        )
    }

    public static func driverOnboard(driver: DriverInfo, url: URL = defaultMainBroadcastURL) -> VideoFeedConfig {
        VideoFeedConfig(
            id: driverOnboardID(for: driver.driverNumber),
            title: "\(driver.acronym) — #\(driver.driverNumber) Onboard",
            feedType: .driverOnboard(driverNumber: driver.driverNumber, acronym: driver.acronym),
            url: url,
            isLocalFallback: false,
            isMuted: true
        )
    }
}

/// Scene identity stays stable when a driver changes number or the race URL changes.
public enum FollowerWindow: Codable, Hashable, Sendable {
    case onboard(String)
    case stream(VideoFeedConfig)

    public init?(_ config: VideoFeedConfig) {
        switch config.feedType {
        case .mainBroadcast: return nil
        case .driverOnboard(_, let acronym): self = .onboard(acronym.uppercased())
        case .customURL, .timingChannel: self = .stream(config)
        }
    }

    public func resolve(drivers: [DriverInfo], raceURL: URL) -> VideoFeedConfig? {
        switch self {
        case .onboard(let code):
            guard let driver = drivers.first(where: { $0.acronym.uppercased() == code }) else { return nil }
            return .driverOnboard(driver: driver, url: raceURL)
        case .stream(let config): return config
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.onboard(a), .onboard(b)): a == b
        case let (.stream(a), .stream(b)): a.url == b.url
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .onboard(let code): hasher.combine(code)
        case .stream(let config): hasher.combine(config.url)
        }
    }
}

// MARK: - Formatting Helpers

public enum TimingFormatter {
    public static func formatElapsed(_ seconds: TimeInterval, alwaysShowHours: Bool = false) -> String {
        let totalSeconds = max(0, Int(exactly: seconds.rounded(.down)) ?? 0)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if alwaysShowHours || hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public static func formatLapTime(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "—:—.———" }
        let totalMillis = Int((seconds * 1000).rounded())
        let minutes = totalMillis / 60_000
        let secs = (totalMillis % 60_000) / 1000
        let millis = totalMillis % 1000
        return String(format: "%d:%02d.%03d", minutes, secs, millis)
    }

    public static func formatSectorTime(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "—.—" }
        return String(format: "%.3f", seconds)
    }

    public static func formatInterval(_ seconds: TimeInterval?, isLeader: Bool = false) -> String {
        if isLeader { return "LEADER" }
        guard let seconds, seconds.isFinite else { return "—" }
        return String(format: "+%.3f", abs(seconds))
    }

    public static func formatDelay(_ seconds: TimeInterval) -> String {
        if abs(seconds) < 0.05 { return "LIVE 0.0s" }
        return String(format: "%.1fs", seconds)
    }
}
