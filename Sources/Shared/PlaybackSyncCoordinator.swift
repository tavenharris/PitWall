import Foundation
import Observation

/// Command emitted by the World Feed master clock to align all follower onboard windows and telemetry.
public struct PlaybackSyncCommand: Equatable, Sendable {
    public let generation: Int
    public let targetElapsedSeconds: TimeInterval
    public let isPlaying: Bool
    public let wallClockTimestamp: Date?
    public let issuedAt: Date
    public let explicitSync: Bool

    /// A paused replay can be positioned precisely without interrupting moving video.
    public static func needsFollowerSeek(drift: TimeInterval, isPlaying: Bool) -> Bool {
        abs(drift) > (isPlaying ? 1 : 0.05)
    }

    public init(
        generation: Int,
        targetElapsedSeconds: TimeInterval,
        isPlaying: Bool,
        wallClockTimestamp: Date?,
        issuedAt: Date = Date(),
        explicitSync: Bool = false
    ) {
        self.generation = generation
        self.targetElapsedSeconds = max(0, targetElapsedSeconds)
        self.isPlaying = isPlaying
        self.wallClockTimestamp = wallClockTimestamp
        self.issuedAt = issuedAt
        self.explicitSync = explicitSync
    }
}

/// Shared `@Observable` coordinator linking the Race Hub, singleton World Feed (master clock),
/// driver onboard windows (followers), and telemetry replay clock.
@MainActor
@Observable
public final class PlaybackSyncCoordinator {
    private enum StorageKeys {
        static let raceVideoBookmarks = "pitwall.raceVideoBookmarks.v1"
        static let raceVideoOffsets = "pitwall.raceVideoOffsets.v1"
        static let openWorldFeed = "pitwall.hub.openWorldFeed"
        static let openTrackVolume = "pitwall.hub.openTrackVolume"
        static let openInspector = "pitwall.hub.openInspector"
        static let autoSyncEnabled = "pitwall.sync.autoSyncEnabled"
    }

    /// Active race session selected from the Race Hub.
    public var activeSession: SessionSummary?
    /// Active URL driving the singleton World Feed and newly spawned driver onboard windows.
    public var activeRaceVideoURL: URL
    /// Incremented whenever the user launches a race in the Hub so the singleton World Feed loads the new URL.
    public var activeRaceLoadGeneration: Int = 0
    /// Whether `activeRaceVideoURL` is a resolved/bookmarked direct race video (`/detail/...`).
    public var activeRaceURLIsDirect: Bool = false

    // MARK: - Companion Window Toggles (Race Hub)

    // Avoid bringing already-placed windows to the front on every race selection.
    @ObservationIgnored public var openCompanionIDs: Set<String> = []
    /// Uppercase driver acronyms that currently have an onboard video window open.
    public private(set) var openOnboardAcronyms: Set<String> = []
    @ObservationIgnored private var openOnboardCounts: [String: Int] = [:]

    public func registerOnboardOpen(acronym: String) {
        let key = acronym.uppercased()
        guard !key.isEmpty else { return }
        openOnboardCounts[key, default: 0] += 1
        openOnboardAcronyms.insert(key)
    }

    public func registerOnboardClosed(acronym: String) {
        let key = acronym.uppercased()
        guard let count = openOnboardCounts[key] else { return }
        if count <= 1 {
            openOnboardCounts.removeValue(forKey: key)
            openOnboardAcronyms.remove(key)
        } else {
            openOnboardCounts[key] = count - 1
        }
    }

    public func isOnboardOpen(for acronym: String) -> Bool {
        openOnboardAcronyms.contains(acronym.uppercased())
    }

    public func canResumeRace(_ key: Int, loadedSessionKey: Int?) -> Bool {
        activeRaceLoadGeneration > 0 && activeSession?.sessionKey == key && loadedSessionKey == key
    }

    public var openWorldFeedOnLaunch: Bool {
        didSet { defaults.set(openWorldFeedOnLaunch, forKey: StorageKeys.openWorldFeed) }
    }
    public var openTrackVolumeOnLaunch: Bool {
        didSet { defaults.set(openTrackVolumeOnLaunch, forKey: StorageKeys.openTrackVolume) }
    }
    public var openInspectorOnLaunch: Bool {
        didSet { defaults.set(openInspectorOnLaunch, forKey: StorageKeys.openInspector) }
    }

    // MARK: - Master Clock State (Driven by World Feed)

    public var autoSyncEnabled: Bool {
        didSet { defaults.set(autoSyncEnabled, forKey: StorageKeys.autoSyncEnabled) }
    }
    public private(set) var masterElapsedSeconds: TimeInterval = 0
    public private(set) var masterIsPlaying: Bool = false
    public private(set) var masterWallClockTimestamp: Date?
    public private(set) var masterLastUpdatedAt: Date = .distantPast
    public private(set) var latestCommand: PlaybackSyncCommand?
    public private(set) var hasMasterSignal: Bool = false

    @ObservationIgnored
    private let defaults: UserDefaults
    @ObservationIgnored
    private var bookmarkedURLsBySessionKey: [String: String] = [:]
    private var videoOffsetsBySessionKey: [String: TimeInterval] = [:]
    /// Active offset (seconds) added to `session.dateStart + videoElapsed` to align F1 TV's pre-race intro
    /// with OpenF1 telemetry (negative when the F1 TV video includes a pre-race build-up).
    public private(set) var activeVideoToTelemetryOffset: TimeInterval = 0
    @ObservationIgnored
    private var commandGeneration: Int = 0
    @ObservationIgnored
    private var lastReportedElapsed: TimeInterval = 0
    @ObservationIgnored
    private var lastReportedPlaying: Bool = false
    @ObservationIgnored
    private var lastReportedAt: Date = .distantPast
    @ObservationIgnored
    public var onMasterClockTick: (@MainActor (Date?, TimeInterval, Bool) -> Void)?
    @ObservationIgnored
    public var onMasterSyncTelemetry: (@MainActor (Date?, TimeInterval, Bool) -> Void)?

    public init(
        defaultURL: URL = PitWallConstants.defaultF1TVURL,
        defaults: UserDefaults = .standard
    ) {
        self.activeRaceVideoURL = defaultURL
        self.defaults = defaults
        self.bookmarkedURLsBySessionKey = (defaults.dictionary(forKey: StorageKeys.raceVideoBookmarks) as? [String: String]) ?? [:]
        self.videoOffsetsBySessionKey = (defaults.dictionary(forKey: StorageKeys.raceVideoOffsets) as? [String: TimeInterval]) ?? [:]
        // Remove any stale bookmark previously captured against the offline demo session key.
        if self.bookmarkedURLsBySessionKey.removeValue(forKey: "\(PitWallConstants.demoSessionKey)") != nil {
            defaults.set(self.bookmarkedURLsBySessionKey, forKey: StorageKeys.raceVideoBookmarks)
        }
        self.openWorldFeedOnLaunch = defaults.object(forKey: StorageKeys.openWorldFeed) as? Bool ?? true
        self.openTrackVolumeOnLaunch = defaults.object(forKey: StorageKeys.openTrackVolume) as? Bool ?? true
        self.openInspectorOnLaunch = defaults.object(forKey: StorageKeys.openInspector) as? Bool ?? false
        self.autoSyncEnabled = defaults.object(forKey: StorageKeys.autoSyncEnabled) as? Bool ?? true
    }

    // MARK: - Race Selection & Bookmarking

    /// Activates a race session and routes the singleton World Feed to `videoURL`.
    public func activateRace(_ session: SessionSummary, videoURL: URL, isDirectVideoURL: Bool) {
        activeSession = session
        activeRaceVideoURL = videoURL
        activeRaceURLIsDirect = isDirectVideoURL
        activeVideoToTelemetryOffset = session.isDemo ? 0 : (videoOffsetsBySessionKey["\(session.sessionKey)"] ?? 0)
        activeRaceLoadGeneration += 1

        // Reset master clock for the newly launched race until World Feed reports video playback.
        masterElapsedSeconds = 0
        masterIsPlaying = false
        masterWallClockTimestamp = nil
        hasMasterSignal = false
        latestCommand = nil
        lastReportedElapsed = 0
        lastReportedPlaying = false
        lastReportedAt = .distantPast

        if isDirectVideoURL {
            rememberVideoURL(videoURL, for: session.sessionKey)
        }
    }

    public func savedVideoURL(for sessionKey: Int) -> URL? {
        guard let raw = bookmarkedURLsBySessionKey["\(sessionKey)"],
              let url = URL(string: raw) else {
            return nil
        }
        return url
    }

    public func savedVideoURL(for session: SessionSummary) -> URL? {
        guard let url = savedVideoURL(for: session.sessionKey),
              ReplayIdentity(session).matchesReplayURL(url) else { return nil }
        return url
    }

    public func rememberVideoURL(_ url: URL, for sessionKey: Int) {
        bookmarkedURLsBySessionKey["\(sessionKey)"] = url.absoluteString
        defaults.set(bookmarkedURLsBySessionKey, forKey: StorageKeys.raceVideoBookmarks)

        if activeSession?.sessionKey == sessionKey {
            activeRaceVideoURL = url
            activeRaceURLIsDirect = Self.isDirectF1TVDetailURL(url)
        }
    }

    public func clearSavedVideoURL(for sessionKey: Int) {
        bookmarkedURLsBySessionKey.removeValue(forKey: "\(sessionKey)")
        defaults.set(bookmarkedURLsBySessionKey, forKey: StorageKeys.raceVideoBookmarks)
        if activeSession?.sessionKey == sessionKey {
            activeRaceURLIsDirect = false
        }
    }

    // MARK: - Per-Race Video ↔ Telemetry Offset Calibration

    public func hasVideoCalibration(for sessionKey: Int) -> Bool {
        videoOffsetsBySessionKey[String(sessionKey)] != nil
    }

    public func videoToTelemetryOffset(for sessionKey: Int) -> TimeInterval {
        videoOffsetsBySessionKey["\(sessionKey)"] ?? 0
    }

    public func setVideoToTelemetryOffset(_ offsetSeconds: TimeInterval, for sessionKey: Int) {
        saveVideoOffset(offsetSeconds, for: sessionKey)
    }

    public func resetVideoToTelemetryOffset(for sessionKey: Int) {
        saveVideoOffset(nil, for: sessionKey)
    }

    // An exact zero is a valid calibration. Only Reset restores automatic wall-clock alignment.
    private func saveVideoOffset(_ offsetSeconds: TimeInterval?, for sessionKey: Int) {
        videoOffsetsBySessionKey[String(sessionKey)] = offsetSeconds
        defaults.set(videoOffsetsBySessionKey, forKey: StorageKeys.raceVideoOffsets)
        if activeSession?.sessionKey == sessionKey {
            activeVideoToTelemetryOffset = offsetSeconds ?? 0
            syncTelemetryToCurrentMaster()
        }
    }

    public func syncTelemetryToCurrentMaster() {
        guard hasMasterSignal else { return }
        onMasterSyncTelemetry?(masterWallClockTimestamp, estimatedMasterElapsed(), masterIsPlaying)
    }

    public func clearMasterSignal() {
        hasMasterSignal = false
        masterIsPlaying = false
        latestCommand = nil
    }

    public func adjustActiveVideoOffset(by deltaSeconds: TimeInterval) {
        guard let session = activeSession, !session.isDemo else { return }
        let updated = videoToTelemetryOffset(for: session.sessionKey) + deltaSeconds
        setVideoToTelemetryOffset(updated, for: session.sessionKey)
    }

    /// Calibrates the saved offset so the current World Feed `videoElapsed` aligns directly to `targetTelemetryTime`.
    @discardableResult
    public func calibrateActiveOffset(to targetTelemetryTime: Date, sessionStartTime: Date) -> TimeInterval? {
        guard let session = activeSession, !session.isDemo, hasMasterSignal,
              !masterIsPlaying || Date().timeIntervalSince(masterLastUpdatedAt) < 2 else { return nil }
        let videoElapsed = estimatedMasterElapsed()
        let rawOffset = targetTelemetryTime.timeIntervalSince(sessionStartTime) - videoElapsed
        setVideoToTelemetryOffset(rawOffset, for: session.sessionKey)
        return rawOffset
    }

    /// Returns true if `url` points to a specific F1 TV video detail page (e.g. `/detail/1000009...`).
    public static func isDirectF1TVDetailURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        return host.contains("formula1.com") && path.contains("/detail/")
    }

    /// Returns the URL that newly opened Driver Onboard windows should start on.
    public func onboardLaunchURL(fallback: URL) -> URL {
        if let session = activeSession, let saved = savedVideoURL(for: session) {
            return saved
        }
        if activeRaceURLIsDirect {
            return activeRaceVideoURL
        }
        return activeRaceVideoURL.host != nil ? activeRaceVideoURL : fallback
    }

    // MARK: - Master Clock Publishing (World Feed -> Followers)

    /// Publishes continuous playback telemetry from the singleton World Feed window.
    ///
    /// Automatically detects:
    /// - SPA navigation to an F1 TV `/detail/...` video page and bookmarks it for the active race.
    /// - Play/pause changes and user seeks (> 1.75s jump vs expected real-time progression).
    /// When `autoSyncEnabled` is `true`, emits a `PlaybackSyncCommand` to align all open onboard
    /// windows and forwards updates to `onMasterSyncTelemetry`.
    public func publishMasterState(
        elapsedSeconds: TimeInterval,
        isPlaying: Bool,
        wallClockTimestamp: Date?,
        currentURL: URL?,
        hasActiveVideo: Bool
    ) {
        let now = Date()

        // The previous player can report one last tick after a race switch.
        // Only an archive launch may discover a new detail URL from the player.
        if let currentURL, Self.isDirectF1TVDetailURL(currentURL),
           let active = activeSession, !active.isDemo {
            if activeRaceURLIsDirect {
                guard currentURL.pathComponents.prefix(3) == activeRaceVideoURL.pathComponents.prefix(3) else { return }
            } else {
                guard hasActiveVideo, ReplayIdentity(active).matchesReplayURL(currentURL) else { return }
                rememberVideoURL(currentURL, for: active.sessionKey)
            }
        }

        guard hasActiveVideo else {
            if hasMasterSignal { clearMasterSignal() }
            return
        }

        let safeElapsed = elapsedSeconds.isFinite ? max(0, elapsedSeconds) : 0
        let previousValid = hasMasterSignal
        let expectedElapsed: TimeInterval
        if previousValid && lastReportedPlaying {
            let wallDelta = max(0, now.timeIntervalSince(lastReportedAt))
            expectedElapsed = lastReportedElapsed + wallDelta
        } else {
            expectedElapsed = lastReportedElapsed
        }

        let playStateChanged = !previousValid || (isPlaying != lastReportedPlaying)
        // Paused scrubbing has no continuous ticks to correct small seeks later.
        let seekDetected = previousValid && abs(safeElapsed - expectedElapsed) > (isPlaying ? 3.0 : 0.05)

        masterElapsedSeconds = safeElapsed
        masterIsPlaying = isPlaying
        masterWallClockTimestamp = wallClockTimestamp
        masterLastUpdatedAt = now
        hasMasterSignal = true

        lastReportedElapsed = safeElapsed
        lastReportedPlaying = isPlaying
        lastReportedAt = now

        if autoSyncEnabled && (playStateChanged || seekDetected) {
            emitCommand(
                elapsedSeconds: safeElapsed,
                isPlaying: isPlaying,
                wallClockTimestamp: wallClockTimestamp,
                now: now
            )
            onMasterSyncTelemetry?(wallClockTimestamp, safeElapsed, isPlaying)
        } else if autoSyncEnabled && isPlaying {
            onMasterClockTick?(wallClockTimestamp, safeElapsed, isPlaying)
        }
    }

    /// Manually broadcasts the current master timestamp to every open Driver Onboard window and telemetry store.
    @discardableResult
    public func triggerManualSyncAll() -> PlaybackSyncCommand? {
        guard hasMasterSignal else { return nil }
        let now = Date()
        let elapsed = estimatedMasterElapsed(at: now)
        let cmd = emitCommand(
            elapsedSeconds: elapsed,
            isPlaying: masterIsPlaying,
            wallClockTimestamp: masterWallClockTimestamp,
            now: now, explicitSync: true
        )
        onMasterSyncTelemetry?(masterWallClockTimestamp, elapsed, masterIsPlaying)
        return cmd
    }

    /// Extrapolated target time accounting for wall-clock elapsed since the last master poll.
    public func estimatedMasterElapsed(at referenceDate: Date = Date()) -> TimeInterval {
        guard hasMasterSignal else { return 0 }
        guard masterIsPlaying else { return masterElapsedSeconds }
        let delta = max(0, referenceDate.timeIntervalSince(masterLastUpdatedAt))
        return masterElapsedSeconds + min(delta, 5.0)
    }

    @discardableResult
    private func emitCommand(
        elapsedSeconds: TimeInterval,
        isPlaying: Bool,
        wallClockTimestamp: Date?,
        now: Date,
        explicitSync: Bool = false
    ) -> PlaybackSyncCommand {
        commandGeneration += 1
        let command = PlaybackSyncCommand(
            generation: commandGeneration,
            targetElapsedSeconds: elapsedSeconds,
            isPlaying: isPlaying,
            wallClockTimestamp: wallClockTimestamp,
            issuedAt: now, explicitSync: explicitSync
        )
        latestCommand = command
        return command
    }
}

/// Limit disruptive automatic seeks when a player cannot reach the requested time.
/// Master commands and explicit sync actions are handled separately and always take priority.
public struct FollowerDriftControl: Sendable {
    private var lastSeek = Date.distantPast
    private var driftStart: Date?
    private var alignedStart: Date?
    private var attemptedCorrection = false

    public init() {}

    public mutating func recordCommandSeek(at now: Date) {
        lastSeek = now
        driftStart = nil
        alignedStart = nil
        attemptedCorrection = false
    }

    public mutating func shouldSeek(drift: TimeInterval, ready: Bool, at now: Date) -> Bool {
        guard ready, drift.isFinite else {
            driftStart = nil
            alignedStart = nil
            return false
        }
        if abs(drift) <= 5 {
            driftStart = nil
            // A seek can briefly report its target even when the stream jumps back.
            if alignedStart == nil { alignedStart = now }
            if now.timeIntervalSince(alignedStart ?? now) >= 3 { attemptedCorrection = false }
            return false
        }
        alignedStart = nil
        guard !attemptedCorrection else { return false }
        guard let start = driftStart else {
            driftStart = now
            return false
        }
        guard now.timeIntervalSince(start) >= 1, now.timeIntervalSince(lastSeek) >= 6 else { return false }
        lastSeek = now
        attemptedCorrection = true
        return true
    }
}
