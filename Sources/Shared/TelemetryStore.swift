import Foundation
import Observation
import simd

/// Shared `@Observable` store contract consumed by all RealityKit, SwiftUI, and VideoPlayer views.
@MainActor
public protocol TelemetryStore: AnyObject, Observable {
    var circuit: CircuitLayout? { get }
    var drivers: [DriverInfo] { get }
    var selectedDriverNumber: Int? { get set }
    var timingSnapshot: TimingSnapshot { get }
    var syncClock: SyncClockState { get set }
    var availableSessions: [SessionSummary] { get }
    var selectedSession: SessionSummary? { get }
    var isLoading: Bool { get }
    var statusMessage: String? { get }
    var errorMessage: String? { get }
    /// Additional alignment offset (in seconds) captured when user aligns clock to a video feed timestamp.
    var videoSyncOffset: TimeInterval { get set }
    /// Snapshot map of the latest frame per driver at the current effective timestamp (for UI gauges).
    var latestFramesByDriver: [Int: TelemetryFrame] { get }

    /// Smoothly interpolated raw OpenF1 `(x, y, z)` position at `timestamp`, safe to invoke at 90fps.
    func interpolatedPosition(for driverNumber: Int, at timestamp: Date) -> SIMD3<Float>?
    /// Nearest / interpolated telemetry frame (speed, gear, throttle, brake, DRS) at `timestamp`.
    func latestFrame(for driverNumber: Int, at timestamp: Date) -> TelemetryFrame?
    /// Looks up driver metadata by car number.
    func driver(for driverNumber: Int) -> DriverInfo?
    /// Selects (or deselects with `nil`) a driver across 3D track, timing tower, and telemetry inspector.
    func selectDriver(_ driverNumber: Int?)
    /// Toggles playback between playing and paused (in replay mode).
    func togglePlayPause()
    /// Seeks the replay clock to an absolute timestamp inside the active session window.
    func seek(to timestamp: Date)
    /// Adjusts `delayOffsetSeconds` (clamped to `-90.0 ... 0.0` in `0.5s` increments).
    func setDelayOffset(_ seconds: TimeInterval)
    /// Quick-sync action snapping `delayOffsetSeconds` to the broadcast sync preset (default `-45.0s`).
    func syncToBroadcast(delay: TimeInterval)
    /// Aligns the store's `syncClock` so its effective timestamp matches the given video feed timestamp.
    func alignToVideoTimestamp(_ videoTimestamp: Date)
    /// Loads a historical replay or demo session.
    func loadSession(_ session: SessionSummary) async
    /// Fetches available historical sessions for a season year (2024–2026).
    func refreshSessions(year: Int) async
    /// Connects the live ingestion adapter using an optional OpenF1 API token.
    func startLiveMode(apiToken: String?) async
    /// Advances replay clock and refreshes observable UI snapshots (driven by display/timer tick).
    func advanceClock(by deltaSeconds: TimeInterval)

    // MARK: - Strategy & Telemetry Graphs
    func circleOfDoomData(focusDriverNumber: Int?, pitLossSeconds: TimeInterval, at timestamp: Date?) -> CircleOfDoomData
    func raceTraceData(baseline: RaceTraceBaseline, referenceDriverNumber: Int?) -> RaceTraceData
    func positionTraceData() -> PositionTraceData
    func tyreStrategyData() -> TyreStrategyData
    func telemetryTrace(for driverNumber: Int, windowSeconds: TimeInterval, maxPoints: Int) -> [TelemetryTraceSample]
    var estimatedPitLossSeconds: TimeInterval { get }
}

public extension TelemetryStore {
    var selectedDriver: DriverInfo? {
        guard let selectedDriverNumber else { return nil }
        return driver(for: selectedDriverNumber)
    }

    var effectiveTimestamp: Date {
        syncClock.effectiveTimestamp()
    }

    var selectedDriverFrame: TelemetryFrame? {
        guard let selectedDriverNumber else { return nil }
        return latestFramesByDriver[selectedDriverNumber] ?? latestFrame(for: selectedDriverNumber, at: effectiveTimestamp)
    }

    func syncToBroadcast() {
        syncToBroadcast(delay: SyncClockState.defaultLiveDelaySeconds)
    }

    var estimatedPitLossSeconds: TimeInterval { 22.0 }
    func circleOfDoomData(focusDriverNumber: Int?, pitLossSeconds: TimeInterval) -> CircleOfDoomData {
        circleOfDoomData(focusDriverNumber: focusDriverNumber, pitLossSeconds: pitLossSeconds, at: nil)
    }
    func circleOfDoomData(focusDriverNumber: Int?, pitLossSeconds: TimeInterval, at timestamp: Date?) -> CircleOfDoomData { .empty }
    func raceTraceData(baseline: RaceTraceBaseline, referenceDriverNumber: Int?) -> RaceTraceData { .empty }
    func positionTraceData() -> PositionTraceData { .empty }
    func tyreStrategyData() -> TyreStrategyData { .empty }
    func telemetryTrace(for driverNumber: Int, windowSeconds: TimeInterval, maxPoints: Int) -> [TelemetryTraceSample] { [] }
}

/// Optional notification constants for coordinating window opens from SwiftUI / SpatialTrack taps.
public extension Notification.Name {
    static let pitWallOpenDriverInspector = Notification.Name("com.pitwallspatial.openDriverInspector")
    static let pitWallOpenVideoFeed = Notification.Name("com.pitwallspatial.openVideoFeed")
}

/// Lightweight read-only mock defaults used in previews and offline bootstrapping.
public enum PitWallConstants {
    public static let demoSessionKey = 999901
    public static let demoCircuitKey = 7 // Spa-Francorchamps (iconic elevation for 3D tabletop!)
    public static let defaultF1TVURL = URL(string: "https://f1tv.formula1.com")!
    public static let raceHubWindowID = "pitwall-race-hub"
    public static let cockpitWindowID = "pitwall-driver-cockpit"
    public static let volumetricWindowID = "pitwall-track-volume"
    public static let driverInspectorWindowID = "pitwall-driver-inspector"
    public static let graphsWindowID = "pitwall-race-graphs"
    public static let mainWorldFeedWindowID = "pitwall-world-feed"
    public static let videoFeedWindowID = "video-feed"
    public static let settingsWindowID = "pitwall-settings"
}
