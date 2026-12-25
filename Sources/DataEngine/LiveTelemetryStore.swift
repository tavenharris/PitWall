import Foundation
import Observation
import os
import PitWallShared
import simd

private let dataEngineLogger = Logger(subsystem: "com.pitwallspatial.app", category: "DataEngine")

/// Concrete `@Observable` `@MainActor` telemetry store powering RealityKit, SwiftUI, and VideoPlayer views.
///
/// Supports:
/// - Instant offline playback via `loadBundledDemo(from:)` / `loadBundledDemo(data:)`
/// - F1 archive playback via `refreshSessions(year:)` and `loadSession(_:)`
/// - Live ingestion via F1 Live Timing with configurable `-90s...0s` broadcast delay buffer
/// - O(log n) lock-protected spline interpolation suitable for 90fps frame queries without SwiftUI churn
@MainActor
@Observable
public final class LiveTelemetryStore: TelemetryStore {
    @ObservationIgnored public var tabletopYaw: Float = 0
    public var circuit: CircuitLayout?
    public var drivers: [DriverInfo] = []
    public var selectedDriverNumber: Int?
    public var timingSnapshot: TimingSnapshot = .empty
    public var syncClock: SyncClockState
    public var availableSessions: [SessionSummary] = []
    public var selectedSession: SessionSummary?
    public var isLoading: Bool = false
    public var statusMessage: String?
    public var errorMessage: String?
    public var videoSyncOffset: TimeInterval = 0
    public var latestFramesByDriver: [Int: TelemetryFrame] = [:]

    /// When `true`, replay playback loops seamlessly back to `sessionStartTime` upon reaching `sessionEndTime`.
    @ObservationIgnored public var loopsReplay: Bool
    /// Minimum interval between `TimingSnapshotBuilder.build(...)` updates during tick advances (~5 Hz).
    @ObservationIgnored public var timingRebuildInterval: TimeInterval = 0.2

    @ObservationIgnored private let archive: F1Archive
    @ObservationIgnored private var replay: F1ArchiveReplay?
    @ObservationIgnored private var calendarGeneration = 0
    public private(set) var requestedYear = 2026
    @ObservationIgnored private let circuitClient: MultiViewerCircuitClient
    @ObservationIgnored private let replayBuffer: TelemetryRingBuffer
    @ObservationIgnored private var directTiming: F1LiveTiming?
    @ObservationIgnored private var directClock: Task<Void, Never>?
    private var ringBuffer: TelemetryRingBuffer {
        guard let directTiming, let start = directTiming.subscribedAt,
              syncClock.effectiveTimestamp() >= start else { return replayBuffer }
        return directTiming.buffer
    }

    @ObservationIgnored private var retirementTimes: [Int: Date] = [:]
    @ObservationIgnored private var positionHistory: [F1Position] = []
    @ObservationIgnored private var laps: [F1Lap] = []
    @ObservationIgnored private var stints: [F1Stint] = []
    @ObservationIgnored private var pitStops: [F1Pit] = []
    public private(set) var qualifyingPeriods: [QualifyingPeriod] = []
    @ObservationIgnored private var raceControl: [F1RaceControl] = []
    @ObservationIgnored private var cachedDemoSample: BundledDemoSample?
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    @ObservationIgnored private var windowFetchTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWindow: ClosedRange<Date>?
    @ObservationIgnored private var sessionGeneration: Int = 0
    @ObservationIgnored private var loadedWindow: ClosedRange<Date>?
    @ObservationIgnored private var switchingSession = false
    @ObservationIgnored private var lastPrefetchCheckTime: Date = .distantPast
    @ObservationIgnored private var timingRebuildAccumulator: TimeInterval = 0
    @ObservationIgnored private var driversByNumber: [Int: DriverInfo] = [:]
    @ObservationIgnored private var trackPositionInterpolator: TrackPositionInterpolator?
    @ObservationIgnored private var trackArcTable: TrackArcTable?
    @ObservationIgnored private var fallbackLapsByDriver: [Int: [F1Lap]] = [:]
    @ObservationIgnored private var fallbackMedianLapSeconds: TimeInterval = 90.0

    public init(
        f1Token: @escaping @MainActor @Sendable () async -> String? = { nil },
        circuitClient: MultiViewerCircuitClient = MultiViewerCircuitClient(),
        ringBuffer: TelemetryRingBuffer = TelemetryRingBuffer(),
        loopsReplay: Bool = true
    ) {
        self.archive = F1Archive(token: f1Token)
        self.circuitClient = circuitClient
        self.replayBuffer = ringBuffer
        self.loopsReplay = loopsReplay
        self.syncClock = SyncClockState(
            playbackMode: .replay(sessionKey: PitWallConstants.demoSessionKey),
            currentPlaybackTime: Date(),
            sessionStartTime: Date(),
            sessionEndTime: Date().addingTimeInterval(120),
            delayOffsetSeconds: 0.0,
            isPlaying: false,
            playbackRate: 1.0
        )
    }

    // MARK: - Offline Demo Loading

    /// Loads a bundled `BundledDemoSample` JSON file from disk and starts offline replay immediately.
    public func loadBundledDemo(from url: URL) throws {
        let data = try Data(contentsOf: url)
        try loadBundledDemo(data: data)
    }

    /// Decodes a `BundledDemoSample` JSON payload and populates the store for offline replay.
    public func loadBundledDemo(data: Data) throws {
        stopLiveMode()
        errorMessage = nil

        let decoder = F1DateParser.makeDecoder()
        let sample = try decoder.decode(BundledDemoSample.self, from: data)
        applyDemoSample(sample)
    }

    private func applyDemoSample(_ sample: BundledDemoSample) {
        cachedDemoSample = sample
        selectedSession = sample.session
        circuit = sample.circuit
        setDrivers(sample.drivers)

        if !availableSessions.contains(where: { $0.sessionKey == sample.session.sessionKey }) {
            availableSessions.insert(sample.session, at: 0)
        }

        retirementTimes = [:]
        replay = nil
        positionHistory = []
        laps = sample.laps
        stints = sample.stints
        pitStops = sample.pitStops
        qualifyingPeriods = []
        raceControl = sample.raceControl
        retirementTimes = RaceControlHistory.retirementTimes(messages: raceControl)
        rebuildPositionFallbackIndex()

        ringBuffer.clear()
        ringBuffer.appendLocations(sample.locationSamples)
        ringBuffer.appendCarData(sample.carDataSamples)
        sessionGeneration += 1
        windowFetchTask?.cancel()
        windowFetchTask = nil
        pendingWindow = nil

        let bufferRange = ringBuffer.timeRange
        let start = bufferRange?.lowerBound ?? sample.session.dateStart
        let end = max(bufferRange?.upperBound ?? sample.session.dateEnd, start.addingTimeInterval(1))
        loadedWindow = start...end
        switchingSession = false

        syncClock = SyncClockState(
            playbackMode: .replay(sessionKey: sample.session.sessionKey),
            currentPlaybackTime: start,
            sessionStartTime: start,
            sessionEndTime: end,
            delayOffsetSeconds: 0.0,
            isPlaying: true,
            playbackRate: 1.0
        )
        videoSyncOffset = 0
        timingRebuildAccumulator = 0

        if let current = selectedDriverNumber, driversByNumber[current] == nil {
            selectedDriverNumber = nil
        }

        statusMessage = "Demo loaded — \(sample.session.displayTitle)"
        refreshSnapshotsNow()
    }

    // MARK: - TelemetryStore Queries

    public func interpolatedPosition(for driverNumber: Int, at timestamp: Date) -> SIMD3<Float>? {
        if let raw = ringBuffer.interpolatedPosition(for: driverNumber, at: timestamp),
           !TrackArcTable.isZeroPlaceholder(raw) {
            return raw
        }
        return estimatedTrackPosition(for: driverNumber, at: timestamp)
    }

    public func latestFrame(for driverNumber: Int, at timestamp: Date) -> TelemetryFrame? {
        ringBuffer.frame(for: driverNumber, at: timestamp)
    }

    public func cockpitMotion(for driver: Int, at time: Date) -> CockpitMotion {
        let samples = ringBuffer.frames(for: driver, from: time.addingTimeInterval(-4), to: time)
        let points = [-0.8, -0.4, 0.0].compactMap {
            ringBuffer.interpolatedPosition(for: driver, at: time.addingTimeInterval($0))
        }
        let hasDRS = (selectedSession?.year ?? 2025) < 2026
        return CockpitMotion(
            samples: samples,
            points: points,
            at: time,
            rotationDegrees: circuit?.rotation ?? 0,
            hasDRS: hasDRS
        )
    }

    public func driver(for driverNumber: Int) -> DriverInfo? {
        driversByNumber[driverNumber]
    }

    // MARK: - Strategy & Telemetry Graphs

    public var estimatedPitLossSeconds: TimeInterval {
        RaceGraphBuilder.estimatedPitLoss(from: pitStops, circuitKey: circuit?.circuitKey ?? selectedSession?.circuitKey)
    }

    public func circleOfDoomData(focusDriverNumber: Int?, pitLossSeconds: TimeInterval, at timestamp: Date? = nil) -> CircleOfDoomData {
        let queryTime = timestamp ?? syncClock.effectiveTimestamp()
        return RaceGraphBuilder.buildCircleOfDoom(
            at: queryTime,
            focusDriverNumber: focusDriverNumber ?? selectedDriverNumber,
            pitLossSeconds: pitLossSeconds,
            snapshot: timingSnapshot,
            drivers: drivers,
            laps: laps,
            circuit: circuit,
            ringBuffer: ringBuffer,
            cachedArcTable: trackArcTable,
            cachedLapSeconds: fallbackMedianLapSeconds,
            positionLookup: { [weak self] driverNum, t in
                self?.interpolatedPosition(for: driverNum, at: t)
            }
        )
    }

    public func raceTraceData(baseline: RaceTraceBaseline, referenceDriverNumber: Int?) -> RaceTraceData {
        RaceGraphBuilder.buildRaceTrace(
            baseline: baseline,
            referenceDriverNumber: referenceDriverNumber ?? selectedDriverNumber,
            currentLap: timingSnapshot.lapNumber,
            drivers: drivers,
            laps: laps,
            stints: stints,
            pitStops: pitStops,
            raceControl: raceControl
        )
    }

    public func positionTraceData() -> PositionTraceData {
        RaceGraphBuilder.buildPositionTrace(
            currentLap: timingSnapshot.lapNumber,
            drivers: drivers,
            laps: laps,
            positionHistory: positionHistory
        )
    }

    public func tyreStrategyData() -> TyreStrategyData {
        RaceGraphBuilder.buildTyreStrategy(
            currentLap: timingSnapshot.lapNumber,
            totalLaps: timingSnapshot.totalLaps,
            laps: laps,
            stints: stints,
            pitStops: pitStops
        )
    }

    public func telemetryTrace(for driverNumber: Int, windowSeconds: TimeInterval, maxPoints: Int) -> [TelemetryTraceSample] {
        RaceGraphBuilder.buildTelemetryTrace(
            for: driverNumber,
            at: syncClock.effectiveTimestamp(),
            windowSeconds: windowSeconds,
            maxPoints: maxPoints,
            ringBuffer: ringBuffer
        )
    }

    /// Use the official start marker for lights out and the leader’s lap starts thereafter.
    public func lapStartTimestamp(for lapNumber: Int) -> Date? {
        if lapNumber == 1, let replay { return replay.start }
        return laps
            .filter { $0.lapNumber == lapNumber }
            .compactMap(\.dateStart)
            .min()
    }

    // MARK: - Playback & Selection Controls

    public func selectDriver(_ driverNumber: Int?) {
        if let driverNumber, driversByNumber[driverNumber] == nil {
            selectedDriverNumber = nil
            return
        }
        selectedDriverNumber = driverNumber
    }

    public func togglePlayPause() {
        syncClock.isPlaying.toggle()
    }

    public func seek(to timestamp: Date) {
        seek(to: timestamp, prioritizeCancelExisting: true)
    }

    public func seek(to timestamp: Date, prioritizeCancelExisting: Bool) {
        let clamped: Date
        if syncClock.sessionEndTime > syncClock.sessionStartTime {
            clamped = min(max(timestamp, syncClock.sessionStartTime), syncClock.sessionEndTime)
        } else {
            clamped = timestamp
        }
        syncClock.currentPlaybackTime = clamped
        refreshSnapshotsNow()
        if case .replay = syncClock.playbackMode, selectedSession?.isDemo != true {
            let effectiveTarget = syncClock.effectiveTimestamp()
            scheduleWindowBufferingIfNeeded(around: effectiveTarget, prioritizeCancelExisting: prioritizeCancelExisting)
        }
    }

    public func setDelayOffset(_ seconds: TimeInterval) {
        syncClock.delayOffsetSeconds = SyncClockState.clampDelay(seconds)
        refreshSnapshotsNow()
    }

    public func syncToBroadcast(delay: TimeInterval) {
        setDelayOffset(delay)
        statusMessage = "Synced to broadcast (\(TimingFormatter.formatDelay(syncClock.delayOffsetSeconds)))"
    }

    public func alignToVideoTimestamp(_ videoTimestamp: Date) {
        switch syncClock.playbackMode {
        case .live:
            let rawOffset = videoTimestamp.timeIntervalSince(Date())
            videoSyncOffset = rawOffset
            syncClock.delayOffsetSeconds = SyncClockState.clampDelay(rawOffset)
            refreshSnapshotsNow()
        case .replay:
            videoSyncOffset = videoTimestamp.timeIntervalSince(syncClock.currentPlaybackTime)
            let desiredPlayback = videoTimestamp.addingTimeInterval(-syncClock.delayOffsetSeconds)
            if syncClock.sessionEndTime > syncClock.sessionStartTime,
               desiredPlayback >= syncClock.sessionStartTime,
               desiredPlayback <= syncClock.sessionEndTime {
                syncClock.currentPlaybackTime = desiredPlayback
            } else {
                syncClock.delayOffsetSeconds = 0.0
                seek(to: videoTimestamp)
                return
            }
            refreshSnapshotsNow()
        }
        statusMessage = "Aligned telemetry clock to video feed"
    }

    public func advanceClock(by deltaSeconds: TimeInterval) {
        guard deltaSeconds.isFinite, deltaSeconds > 0 else { return }

        switch syncClock.playbackMode {
        case .replay:
            if syncClock.isPlaying {
                let duration = syncClock.sessionEndTime.timeIntervalSince(syncClock.sessionStartTime)
                var next = syncClock.currentPlaybackTime.addingTimeInterval(deltaSeconds * syncClock.playbackRate)
                if duration > 0 && next > syncClock.sessionEndTime {
                    if loopsReplay {
                        let overflow = next.timeIntervalSince(syncClock.sessionStartTime)
                            .truncatingRemainder(dividingBy: duration)
                        next = syncClock.sessionStartTime.addingTimeInterval(overflow)
                    } else {
                        next = syncClock.sessionEndTime
                        syncClock.isPlaying = false
                    }
                }
                syncClock.currentPlaybackTime = next
            }
        case .live:
            break
        }

        let target = syncClock.effectiveTimestamp()
        latestFramesByDriver = ringBuffer.frames(at: target)

        timingRebuildAccumulator += deltaSeconds
        if timingRebuildAccumulator >= timingRebuildInterval {
            timingRebuildAccumulator = 0
            rebuildTimingSnapshot(at: target)
        }

        // Continuously pre-buffer upcoming telemetry chunks for full-length historical replays.
        if case .replay = syncClock.playbackMode,
           syncClock.isPlaying,
           selectedSession?.isDemo != true {
            let now = Date()
            if now.timeIntervalSince(lastPrefetchCheckTime) >= 1.5 {
                lastPrefetchCheckTime = now
                scheduleWindowBufferingIfNeeded(around: target, lookaheadSeconds: 45.0, prioritizeCancelExisting: false)
            }
        }
    }

    // MARK: - Historical Session Loading

    public func refreshSessions(year: Int) async {
        requestedYear = year
        calendarGeneration += 1
        let generation = calendarGeneration
        isLoading = true
        errorMessage = nil
        statusMessage = "Fetching \(year) sessions..."
        defer { if generation == calendarGeneration { isLoading = false } }

        do {
            var summaries = try await archive.calendar(year: year)
            guard generation == calendarGeneration else { return }
            if let demo = cachedDemoSample?.session,
               !summaries.contains(where: { $0.sessionKey == demo.sessionKey }) {
                summaries.insert(demo, at: 0)
            }
            availableSessions = summaries
            statusMessage = "Loaded \(summaries.count) sessions"
            dataEngineLogger.notice("Loaded \(summaries.count, privacy: .public) F1 sessions for \(year, privacy: .public).")
        } catch {
            guard generation == calendarGeneration else { return }
            errorMessage = error.localizedDescription
            statusMessage = "Failed to fetch sessions"
            dataEngineLogger.error("Failed to fetch \(year, privacy: .public) sessions: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func loadSession(_ session: SessionSummary) async {
        stopLiveMode()
        windowFetchTask?.cancel()
        windowFetchTask = nil
        pendingWindow = nil
        sessionGeneration += 1
        let activeGeneration = sessionGeneration
        switchingSession = true
        defer {
            if activeGeneration == sessionGeneration {
                switchingSession = false
                isLoading = false
            }
        }
        errorMessage = nil

        if session.isDemo, let demo = cachedDemoSample, demo.session.sessionKey == session.sessionKey {
            applyDemoSample(demo)
            return
        }

        isLoading = true
        statusMessage = "Loading \(session.displayTitle)..."
        dataEngineLogger.notice("loadSession start: key=\(session.sessionKey, privacy: .public) circuit=\(session.circuitKey, privacy: .public) title=\(session.displayTitle, privacy: .public)")

        do {
            // Load circuit geometry (cached on disk after first fetch), falling back across nearby years.
            var loadedCircuit: CircuitLayout?
            var candidateYears: [Int] = []
            for y in [session.year, max(session.year - 1, 2023), 2024] where !candidateYears.contains(y) {
                candidateYears.append(y)
            }
            var lastCircuitError: Error?
            for candidateYear in candidateYears {
                do {
                    loadedCircuit = try await circuitClient.fetchCircuit(
                        circuitKey: session.circuitKey,
                        year: candidateYear
                    )
                    dataEngineLogger.notice("Loaded circuit \(session.circuitKey, privacy: .public) (\(candidateYear, privacy: .public)): \(loadedCircuit?.trackPoints.count ?? 0, privacy: .public) pts")
                    break
                } catch {
                    lastCircuitError = error
                    dataEngineLogger.warning("Circuit fetch failed (\(session.circuitKey, privacy: .public)/\(candidateYear, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                }
            }
            guard let loadedCircuit else {
                throw lastCircuitError ?? CircuitDataError.missingData("No circuit geometry for key \(session.circuitKey)")
            }

            let result = try await archive.replay(session)
            guard activeGeneration == sessionGeneration else { return }
            let fullStart = session.dateStart
            let fullEnd = result.end
            let activeStart = max(fullStart, min(result.start, fullEnd - 1))
            let activeEnd = min(fullEnd, activeStart + 150)
            let (locations, cars) = try await result.samples.window(activeStart...activeEnd)
            guard activeGeneration == sessionGeneration else { return }
            replay = result
            selectedSession = session
            circuit = loadedCircuit
            setDrivers(result.drivers)
            positionHistory = result.positions
            laps = result.laps
            stints = result.stints
            pitStops = result.pits
            raceControl = result.control
            qualifyingPeriods = session.isQualifying ? QualifyingPeriod.periods(
                messages: raceControl, scheduledStart: fullStart,
                sprint: session.sessionName.localizedCaseInsensitiveContains("sprint"), laps: laps
            ) : []
            retirementTimes = RaceControlHistory.retirementTimes(messages: raceControl)
            rebuildPositionFallbackIndex()
            loadedWindow = nil
            installWindow(activeStart...activeEnd, locations: locations, cars: cars)

            syncClock = SyncClockState(
                playbackMode: .replay(sessionKey: session.sessionKey),
                currentPlaybackTime: activeStart,
                sessionStartTime: fullStart,
                sessionEndTime: fullEnd,
                delayOffsetSeconds: 0.0,
                isPlaying: true,
                playbackRate: 1.0
            )
            videoSyncOffset = 0
            timingRebuildAccumulator = 0

            if let current = selectedDriverNumber, driversByNumber[current] == nil {
                selectedDriverNumber = nil
            }

            refreshSnapshotsNow()
            statusMessage = "Loaded \(session.displayTitle) (full timeline ready)"
            dataEngineLogger.notice("F1 replay loaded: \(session.sessionKey) with \(result.drivers.count) drivers")
        } catch {
            guard activeGeneration == sessionGeneration else { return }
            errorMessage = error.localizedDescription
            statusMessage = "Failed to load session"
            dataEngineLogger.error("loadSession FAILED for \(session.sessionKey, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - On-Demand Sliding-Window Telemetry Buffering

    /// Expand only the requested slice of the compressed F1 archive.
    public func ensureWindowLoaded(around timestamp: Date, radiusBefore: TimeInterval = 30.0, radiusAfter: TimeInterval = 150.0) async {
        guard let session = selectedSession, !session.isDemo else { return }
        guard case .replay = syncClock.playbackMode else { return }

        let generation = sessionGeneration
        guard !switchingSession, !Task.isCancelled else { return }
        let clampedCenter = min(max(timestamp, syncClock.sessionStartTime), syncClock.sessionEndTime)
        let desiredStart = max(syncClock.sessionStartTime, clampedCenter.addingTimeInterval(-radiusBefore))
        let desiredEnd = min(syncClock.sessionEndTime, clampedCenter.addingTimeInterval(radiusAfter))
        guard desiredEnd > desiredStart else { return }
        guard !isWindowCovered(desiredStart...desiredEnd) else { return }

        let elapsedMin = Int(desiredStart.timeIntervalSince(syncClock.sessionStartTime)) / 60
        let elapsedSec = Int(desiredStart.timeIntervalSince(syncClock.sessionStartTime)) % 60
        statusMessage = String(format: "Buffering telemetry %02d:%02d…", elapsedMin, elapsedSec)

        do {
            guard let replay else { return }
            let (locs, cars) = try await replay.samples.window(desiredStart...desiredEnd)
            guard generation == sessionGeneration, !Task.isCancelled else { return }
            installWindow(desiredStart...desiredEnd, locations: locs, cars: cars)
            refreshSnapshotsNow()
            statusMessage = "Loaded \(session.displayTitle)"
            dataEngineLogger.notice("Buffered session \(session.sessionKey, privacy: .public) from \(elapsedMin, privacy: .public)m \(elapsedSec, privacy: .public)s: +\(locs.count, privacy: .public) locs, +\(cars.count, privacy: .public) car samples")
        } catch {
            guard generation == sessionGeneration, !Task.isCancelled else { return }
            statusMessage = "Telemetry buffer failed: \(error.localizedDescription)"
            dataEngineLogger.error("Telemetry buffer failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func scheduleWindowBufferingIfNeeded(
        around target: Date,
        lookaheadSeconds: TimeInterval = 15.0,
        prioritizeCancelExisting: Bool
    ) {
        guard !switchingSession, let session = selectedSession, !session.isDemo else { return }
        let checkRange = target...min(syncClock.sessionEndTime, target.addingTimeInterval(lookaheadSeconds))
        // Repeated video sync events in the same slice should share the download.
        if let pendingWindow, pendingWindow.contains(target) { return }
        if prioritizeCancelExisting {
            windowFetchTask?.cancel()
            windowFetchTask = nil
            pendingWindow = nil
        }
        guard windowFetchTask == nil, !isWindowCovered(checkRange) else { return }

        let before: TimeInterval = 25
        let after: TimeInterval = 155
        pendingWindow = target.addingTimeInterval(-before)...target.addingTimeInterval(after)
        windowFetchTask = Task { @MainActor [weak self] in
            // A cancelled request must never clear its replacement's busy state.
            defer {
                if !Task.isCancelled {
                    self?.windowFetchTask = nil
                    self?.pendingWindow = nil
                }
            }
            if prioritizeCancelExisting {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard !Task.isCancelled, let self else { return }
            await self.ensureWindowLoaded(around: target, radiusBefore: before, radiusAfter: after)
        }
    }

    func isWindowCovered(_ range: ClosedRange<Date>) -> Bool {
        guard let loadedWindow else { return false }
        return loadedWindow.contains(range.lowerBound) && loadedWindow.contains(range.upperBound)
    }

    func installWindow(_ range: ClosedRange<Date>, locations: [F1Location], cars: [F1CarData]) {
        // The ring drops oldest samples first. A backward refill into a full ring
        // would immediately evict itself. Start fresh on rewinds and disjoint jumps.
        var coverage = range
        if let previous = loadedWindow, previous.contains(range.lowerBound) {
            coverage = previous.lowerBound...max(previous.upperBound, range.upperBound)
        } else {
            ringBuffer.clear()
        }
        ringBuffer.appendLocations(locations)
        ringBuffer.appendCarData(cars)
        let start = max(coverage.lowerBound, ringBuffer.retentionBoundary ?? coverage.lowerBound)
        loadedWindow = start <= coverage.upperBound ? start...coverage.upperBound : nil
    }

    // MARK: - Live Mode Ingestion

    /// Keep the current replay intact until F1 confirms a current session.
    public func connectF1Timing(token: String, delay: TimeInterval) async throws -> SessionSummary {
        let connection = F1TimingConnection().messages(token: token)
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            connection.cancel()
        }
        let board = F1LiveTiming()
        let generation = sessionGeneration
        var installed = false
        defer {
            timeout.cancel()
            if !installed { connection.cancel() }
        }
        for try await message in connection.stream {
            try board.receive(message)
            guard board.subscribedAt != nil else { continue }
            timeout.cancel()
            let session = try board.activeSession()
            var layout: CircuitLayout?
            for year in [session.year, session.year - 1, session.year - 2] {
                try Task.checkCancellation()
                if let found = try? await circuitClient.fetchCircuit(circuitKey: session.circuitKey, year: year) {
                    layout = found
                    break
                }
            }
            try Task.checkCancellation()
            guard generation == sessionGeneration, !switchingSession else { throw CancellationError() }
            stopLiveMode()
            sessionGeneration += 1
            windowFetchTask?.cancel()
            replay = nil
            windowFetchTask = nil
            pendingWindow = nil
            loadedWindow = nil
            positionHistory = []
            retirementTimes = [:]
            laps = []
            stints = []
            pitStops = []
            qualifyingPeriods = []
            raceControl = []
            replayBuffer.clear()
            directTiming = board
            selectedSession = session
            selectedDriverNumber = nil
            circuit = layout
            rebuildPositionFallbackIndex()
            setDrivers(board.drivers)
            errorMessage = layout == nil ? "Live timing connected. Track geometry unavailable." : nil
            statusMessage = "Connected to F1 Live Timing"
            syncClock = SyncClockState(playbackMode: .live, sessionStartTime: session.dateStart,
                                       sessionEndTime: session.dateEnd, delayOffsetSeconds: delay)
            refreshSnapshotsNow()
            installed = true
            liveTask = Task { [weak self] in
                defer { connection.cancel() }
                do {
                    for try await packet in connection.stream {
                        guard !Task.isCancelled, let self, self.directTiming === board else { return }
                        try board.receive(packet)
                        if board.lastStatus == "Ends" || board.lastStatus == "Finalised" {
                            self.statusMessage = "F1 session ended"
                            self.errorMessage = "F1 timing has ended. Return to Race Hub to select another session."
                            return
                        }
                        if board.drivers != self.drivers { self.setDrivers(board.drivers) }
                    }
                } catch {}
                guard !Task.isCancelled, let self, self.directTiming === board else { return }
                self.errorMessage = F1TimingConnection.Failure.disconnected.localizedDescription
                self.statusMessage = "F1 timing disconnected"
            }
            // Timing continues even with both 3D windows closed.
            directClock = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled, let self, self.directTiming === board else { return }
                    self.refreshSnapshotsNow()
                }
            }
            return session
        }
        throw F1TimingConnection.Failure.disconnected
    }

    /// Cancels any active live streaming connection.
    public func stopLiveMode() {
        directClock?.cancel()
        directClock = nil
        directTiming = nil
        liveTask?.cancel()
        liveTask = nil
    }

    // MARK: - Private Snapshot Helpers

    private func setDrivers(_ newDrivers: [DriverInfo]) {
        drivers = newDrivers.sorted { $0.driverNumber < $1.driverNumber }
        driversByNumber = Dictionary(uniqueKeysWithValues: drivers.map { ($0.driverNumber, $0) })
    }

    private func refreshSnapshotsNow() {
        let target = syncClock.effectiveTimestamp()
        latestFramesByDriver = ringBuffer.frames(at: target)
        rebuildTimingSnapshot(at: target)
        timingRebuildAccumulator = 0
    }

    private func rebuildTimingSnapshot(at target: Date) {
        if let directTiming {
            timingSnapshot = directTiming.snapshot(at: target)
            return
        }
        let period = qualifyingPeriods.last { $0.start <= target } ?? qualifyingPeriods.first
        let base = TimingSnapshotBuilder.build(
            at: target,
            drivers: drivers,
            laps: laps,
            stints: stints,
            pitStops: pitStops,
            raceControl: raceControl,
            circuit: circuit,
            ringBuffer: ringBuffer,
            positionHistory: positionHistory,
            retirementTimes: retirementTimes,
            qualifying: period
        )
        timingSnapshot = replay?.snapshot(at: target, base: base, period: period) ?? base
    }

    // MARK: - Actual Session End & Lap-Progress Position Fallback

    /// Extends the scheduled session end (often fixed at 2 hours) to cover red-flag delays,
    /// restarts, and late finishes using actual lap, position, pit, and flag timestamps.
    static func resolveActualSessionEnd(
        scheduledStart: Date,
        scheduledEnd: Date,
        laps: [F1Lap],
        positions: [F1Position],
        pitStops: [F1Pit],
        raceControl: [F1RaceControl]
    ) -> Date {
        var actualEnd = max(scheduledEnd, scheduledStart.addingTimeInterval(120.0))
        for lap in laps {
            if let start = lap.dateStart {
                let dur = (lap.lapDuration ?? 0).isFinite && (lap.lapDuration ?? 0) > 0 ? (lap.lapDuration ?? 0) : 0
                actualEnd = max(actualEnd, start.addingTimeInterval(dur))
            }
        }
        for pos in positions {
            actualEnd = max(actualEnd, pos.date)
        }
        for pit in pitStops {
            actualEnd = max(actualEnd, pit.date)
        }
        for msg in raceControl {
            let upperCat = (msg.category ?? "").uppercased()
            let hasFlag = !(msg.flag ?? "").isEmpty
            if hasFlag || upperCat.contains("SESSIONSTATUS") || upperCat.contains("SAFETYCAR") || upperCat.contains("FLAG") {
                actualEnd = max(actualEnd, msg.date)
            }
        }
        return actualEnd
    }

    private func rebuildPositionFallbackIndex() {
        trackPositionInterpolator = circuit.map { TrackPositionInterpolator(points: $0.trackPoints) }
        trackArcTable = circuit.map { TrackArcTable(points: $0.trackPoints) }

        var byDriver: [Int: [F1Lap]] = [:]
        var validDurs: [TimeInterval] = []
        for lap in laps {
            if lap.dateStart != nil {
                byDriver[lap.driverNumber, default: []].append(lap)
            }
            if let d = lap.lapDuration, d.isFinite, d > 10.0, d < 600.0 {
                validDurs.append(d)
            }
        }
        for key in byDriver.keys {
            byDriver[key]?.sort {
                if let a = $0.dateStart, let b = $1.dateStart, a != b { return a < b }
                return $0.lapNumber < $1.lapNumber
            }
        }
        fallbackLapsByDriver = byDriver
        if !validDurs.isEmpty {
            let sorted = validDurs.sorted()
            let mid = sorted.count / 2
            fallbackMedianLapSeconds = sorted.count.isMultiple(of: 2)
                ? (sorted[mid - 1] + sorted[mid]) * 0.5
                : sorted[mid]
        } else {
            fallbackMedianLapSeconds = 90.0
        }
    }

    private func estimatedTrackPosition(for driverNumber: Int, at timestamp: Date) -> SIMD3<Float>? {
        guard let interpolator = trackPositionInterpolator else { return nil }
        if let retiredAt = retirementTimes[driverNumber], retiredAt <= timestamp {
            return nil
        }

        // During a red flag stoppage, keep cars neatly queued along start/finish instead of hiding them.
        if timingSnapshot.flagStatus == .red {
            let slot = timingSnapshot.positions.firstIndex(where: { $0.driverNumber == driverNumber })
                ?? drivers.firstIndex(where: { $0.driverNumber == driverNumber })
                ?? 0
            let queuedFrac = 0.992 - Double(slot) * 0.004
            return interpolator.position(atFraction: queuedFrac)
        }

        guard let driverLaps = fallbackLapsByDriver[driverNumber], !driverLaps.isEmpty else {
            return nil
        }
        // Binary search latest lap with dateStart <= timestamp.
        var low = 0
        var high = driverLaps.count - 1
        var matched: F1Lap?
        while low <= high {
            let mid = (low + high) / 2
            if let start = driverLaps[mid].dateStart, start <= timestamp {
                matched = driverLaps[mid]
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard let lap = matched, let start = lap.dateStart else {
            return nil
        }

        let lapDuration: TimeInterval = {
            if let d = lap.lapDuration, d.isFinite, d > 10.0, d < 600.0 { return d }
            let s1 = lap.durationSector1 ?? 0
            let s2 = lap.durationSector2 ?? 0
            let s3 = lap.durationSector3 ?? 0
            if s1 > 0 && s2 > 0 && s3 > 0 { return s1 + s2 + s3 }
            return fallbackMedianLapSeconds
        }()

        let elapsed = max(0, timestamp.timeIntervalSince(start))
        // If the lap ran far longer than normal (e.g. sitting stopped before restart), park cleanly at start/finish.
        let fraction = elapsed > lapDuration * 1.1 ? 0.995 : min(max(elapsed / lapDuration, 0.0), 0.999)
        return interpolator.position(atFraction: fraction)
    }
}
