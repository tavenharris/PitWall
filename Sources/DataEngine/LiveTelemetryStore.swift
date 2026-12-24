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
/// - Historical replay (2024–2026) via `refreshSessions(year:)` and `loadSession(_:)`
/// - Live ingestion via `LiveTelemetryTransport` with configurable `-90s...0s` broadcast delay buffer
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

    @ObservationIgnored private let openF1Client: OpenF1Client
    @ObservationIgnored private let circuitClient: MultiViewerCircuitClient
    @ObservationIgnored private let liveTransport: LiveTelemetryTransport
    @ObservationIgnored private let ringBuffer: TelemetryRingBuffer

    @ObservationIgnored private var retirementTimes: [Int: Date] = [:]
    @ObservationIgnored private var intervalTask: Task<Void, Never>?
    @ObservationIgnored private var replayIntervals: ReplayIntervals?
    @ObservationIgnored private var positionHistory: [OpenF1Position] = []
    @ObservationIgnored private var laps: [OpenF1Lap] = []
    @ObservationIgnored private var stints: [OpenF1Stint] = []
    @ObservationIgnored private var pitStops: [OpenF1Pit] = []
    public private(set) var qualifyingPeriods: [QualifyingPeriod] = []
    @ObservationIgnored private var raceControl: [OpenF1RaceControl] = []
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
    @ObservationIgnored private var fallbackLapsByDriver: [Int: [OpenF1Lap]] = [:]
    @ObservationIgnored private var fallbackMedianLapSeconds: TimeInterval = 90.0

    public init(
        openF1Client: OpenF1Client = OpenF1Client(),
        circuitClient: MultiViewerCircuitClient = MultiViewerCircuitClient(),
        liveTransport: LiveTelemetryTransport = OpenF1LiveClient(),
        ringBuffer: TelemetryRingBuffer = TelemetryRingBuffer(),
        loopsReplay: Bool = true
    ) {
        self.openF1Client = openF1Client
        self.circuitClient = circuitClient
        self.liveTransport = liveTransport
        self.ringBuffer = ringBuffer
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

        let decoder = OpenF1DateParser.makeDecoder()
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
        intervalTask?.cancel()
        replayIntervals = nil
        positionHistory = []
        laps = sample.laps
        stints = sample.stints
        pitStops = sample.pitStops
        qualifyingPeriods = []
        raceControl = sample.raceControl
        retirementTimes = OpenF1Result.retirementTimes(results: [], laps: [], messages: raceControl)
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
        return CockpitMotion(samples: samples, points: points, at: time, rotationDegrees: circuit?.rotation ?? 0)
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

    /// Returns the earliest recorded `date_start` across drivers for `lapNumber` (useful for
    /// calibrating F1 TV's pre-race intro offset via "Lights Out" or "Match Lap X").
    public func lapStartTimestamp(for lapNumber: Int) -> Date? {
        laps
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
        isLoading = true
        errorMessage = nil
        statusMessage = "Fetching \(year) sessions..."
        defer { isLoading = false }

        do {
            let fetched = try await openF1Client.fetchSessions(year: year)
            let now = Date()
            var summaries = fetched
                .filter { $0.eligibleForReplay(at: now) }
                .map { $0.toSessionSummary() }
                .sorted { $0.dateStart > $1.dateStart }

            if let demo = cachedDemoSample?.session,
               !summaries.contains(where: { $0.sessionKey == demo.sessionKey }) {
                summaries.insert(demo, at: 0)
            }
            availableSessions = summaries
            statusMessage = "Loaded \(summaries.count) sessions"
            dataEngineLogger.notice("Loaded \(summaries.count, privacy: .public) OpenF1 sessions for \(year, privacy: .public).")
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Failed to fetch sessions"
            dataEngineLogger.error("Failed to fetch \(year, privacy: .public) sessions: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func loadSession(_ session: SessionSummary) async {
        stopLiveMode()
        intervalTask?.cancel()
        windowFetchTask?.cancel()
        windowFetchTask = nil
        pendingWindow = nil
        sessionGeneration += 1
        let activeGeneration = sessionGeneration
        switchingSession = true
        defer { if activeGeneration == sessionGeneration { switchingSession = false } }
        errorMessage = nil

        if session.isDemo, let demo = cachedDemoSample, demo.session.sessionKey == session.sessionKey {
            applyDemoSample(demo)
            return
        }

        isLoading = true
        statusMessage = "Loading \(session.displayTitle)..."
        dataEngineLogger.notice("loadSession start: key=\(session.sessionKey, privacy: .public) circuit=\(session.circuitKey, privacy: .public) title=\(session.displayTitle, privacy: .public)")
        defer { isLoading = false }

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
                throw lastCircuitError ?? OpenF1Error.missingData("No circuit geometry for key \(session.circuitKey)")
            }

            let fetchedDrivers = try await openF1Client.fetchDrivers(sessionKey: session.sessionKey)
            let fetchedLaps = try await openF1Client.fetchLaps(sessionKey: session.sessionKey)
            let fetchedPositions: [OpenF1Position]
            do {
                fetchedPositions = try await openF1Client.fetchPositions(sessionKey: session.sessionKey)
                dataEngineLogger.notice("Loaded \(fetchedPositions.count, privacy: .public) position updates for \(session.sessionKey, privacy: .public)")
            } catch {
                dataEngineLogger.warning("Using estimated order: \(error.localizedDescription, privacy: .public)")
                fetchedPositions = []
            }
            let fetchedStints = try await openF1Client.fetchStints(sessionKey: session.sessionKey)
            let fetchedPits = try await openF1Client.fetchPitStops(sessionKey: session.sessionKey)
            var results: [OpenF1Result] = []
            let isRace = session.sessionType.lowercased() == "race" || session.sessionName.lowercased() == "sprint"
            if isRace {
                do {
                    results = try await openF1Client.fetchResults(sessionKey: session.sessionKey)
                } catch {
                    dataEngineLogger.warning("Results unavailable, using race control for retirements")
                }
            }
            let fetchedRC = try await openF1Client.fetchRaceControl(sessionKey: session.sessionKey)

            guard activeGeneration == sessionGeneration else { return }

            let fullStart = session.dateStart
            let fullEnd = Self.resolveActualSessionEnd(
                scheduledStart: fullStart,
                scheduledEnd: session.dateEnd,
                laps: fetchedLaps,
                positions: fetchedPositions,
                pitStops: fetchedPits,
                raceControl: fetchedRC
            )
            let fullDuration = fullEnd.timeIntervalSince(fullStart)
            let initialSpan = min(fullDuration, 120.0)

            // Prefer starting at green-flag racing (lap 2, or first valid lap start) so cars are immediately moving,
            // while exposing the FULL session timeline (0:00 ... 2:00:00+) for scrubbing and video sync!
            let lapStartCandidate = fetchedLaps
                .compactMap { lap -> (Int, Date)? in
                    guard let date = lap.dateStart, date >= fullStart, date <= fullEnd else { return nil }
                    return (lap.lapNumber, date)
                }
                .sorted { $0.0 < $1.0 }
            let periods = session.isQualifying ? QualifyingPeriod.periods(
                messages: fetchedRC, scheduledStart: fullStart,
                sprint: session.sessionName.localizedCaseInsensitiveContains("sprint"), laps: fetchedLaps
            ) : []
            let preferredStart = periods.first?.start ?? lapStartCandidate.first(where: { $0.0 >= 2 })?.1
                ?? lapStartCandidate.first?.1
                ?? fullStart
            let windowStart = min(preferredStart, max(fullStart, fullEnd.addingTimeInterval(-initialSpan)))
            let windowEnd = min(fullEnd, windowStart.addingTimeInterval(initialSpan))

            var fetchedLocations = try await openF1Client.fetchChunkedLocations(
                sessionKey: session.sessionKey,
                from: windowStart,
                to: windowEnd,
                chunkDurationSeconds: 60.0
            )
            var activeStart = windowStart
            var activeEnd = windowEnd

            // Fall back to raw session start if the lap-aligned slice returned no location packets.
            if fetchedLocations.isEmpty && windowStart != fullStart {
                activeStart = fullStart
                activeEnd = min(fullEnd, fullStart.addingTimeInterval(initialSpan))
                fetchedLocations = try await openF1Client.fetchChunkedLocations(
                    sessionKey: session.sessionKey,
                    from: activeStart,
                    to: activeEnd,
                    chunkDurationSeconds: 60.0
                )
            }

            let fetchedCarData = try await openF1Client.fetchChunkedCarData(
                sessionKey: session.sessionKey,
                from: activeStart,
                to: activeEnd,
                chunkDurationSeconds: 60.0
            )

            guard activeGeneration == sessionGeneration else { return }

            selectedSession = session
            circuit = loadedCircuit
            setDrivers(fetchedDrivers.map { $0.toDriverInfo() })
            positionHistory = fetchedPositions
            // Race replays show a dash while waiting for recorded times, never a distance estimate.
            replayIntervals = isRace ? ReplayIntervals([]) : nil
            if isRace {
                intervalTask = Task { [weak self, openF1Client] in
                    do {
                        let history = try await openF1Client.fetchIntervals(sessionKey: session.sessionKey)
                        guard let self, !Task.isCancelled, self.sessionGeneration == activeGeneration else { return }
                        self.replayIntervals = history
                        self.rebuildTimingSnapshot(at: self.syncClock.effectiveTimestamp())
                        dataEngineLogger.notice("Loaded recorded intervals for \(session.sessionKey, privacy: .public)")
                    } catch {
                        guard !Task.isCancelled else { return }
                        dataEngineLogger.warning("Race intervals unavailable: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
            laps = fetchedLaps
            stints = fetchedStints
            pitStops = fetchedPits
            qualifyingPeriods = periods
            raceControl = fetchedRC
            retirementTimes = OpenF1Result.retirementTimes(results: results, laps: fetchedLaps, messages: fetchedRC)
            rebuildPositionFallbackIndex()

            loadedWindow = nil
            installWindow(activeStart...activeEnd, locations: fetchedLocations, cars: fetchedCarData)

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
            dataEngineLogger.notice("loadSession success: key=\(session.sessionKey, privacy: .public) drivers=\(fetchedDrivers.count, privacy: .public) laps=\(fetchedLaps.count, privacy: .public) locs=\(fetchedLocations.count, privacy: .public) cars=\(fetchedCarData.count, privacy: .public) fullDuration=\(fullDuration, format: .fixed(precision: 0))s")
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Failed to load session"
            dataEngineLogger.error("loadSession FAILED for \(session.sessionKey, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - On-Demand Sliding-Window Telemetry Buffering

    /// Ensures OpenF1 telemetry (`location` + `car_data`) is buffered around `timestamp`
    /// so scrubbing anywhere inside a full 2-hour race works smoothly without fetching the whole race upfront.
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
            let locs = try await openF1Client.fetchChunkedLocations(
                sessionKey: session.sessionKey,
                from: desiredStart,
                to: desiredEnd,
                chunkDurationSeconds: 60.0
            )
            guard generation == sessionGeneration, !Task.isCancelled else { return }
            let cars = try await openF1Client.fetchChunkedCarData(
                sessionKey: session.sessionKey,
                from: desiredStart,
                to: desiredEnd,
                chunkDurationSeconds: 60.0
            )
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

    func installWindow(_ range: ClosedRange<Date>, locations: [OpenF1Location], cars: [OpenF1CarData]) {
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

    public func startLiveMode(apiToken: String?) async {
        stopLiveMode()
        errorMessage = nil

        await openF1Client.setAPIToken(apiToken)

        retirementTimes = [:]
        intervalTask?.cancel()
        replayIntervals = nil
        positionHistory = []
        syncClock.playbackMode = .live
        syncClock.delayOffsetSeconds = SyncClockState.defaultLiveDelaySeconds
        syncClock.isPlaying = true
        statusMessage = "Connecting to live telemetry..."

        let stream = liveTransport.connect(
            sessionKey: selectedSession?.sessionKey,
            apiToken: apiToken
        )

        liveTask = Task { [weak self] in
            for await packet in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleLivePacket(packet)
            }
        }
    }

    /// Cancels any active live streaming connection.
    public func stopLiveMode() {
        liveTask?.cancel()
        liveTask = nil
        liveTransport.disconnect()
    }

    private func handleLivePacket(_ packet: LiveTelemetryPacket) {
        switch packet {
        case .location(let loc):
            ringBuffer.appendLocation(loc)
        case .carData(let car):
            ringBuffer.appendCarData(car)
        case .raceControl(let rc):
            raceControl.append(rc)
            retirementTimes.merge(OpenF1Result.retirementTimes(results: [], laps: [], messages: [rc]), uniquingKeysWith: min)
            refreshSnapshotsNow()
        case .lap(let lap):
            if let idx = laps.firstIndex(where: { $0.driverNumber == lap.driverNumber && $0.lapNumber == lap.lapNumber }) {
                laps[idx] = lap
            } else {
                laps.append(lap)
            }
            rebuildTimingSnapshot(at: syncClock.effectiveTimestamp())
        case .stint(let stint):
            if let idx = stints.firstIndex(where: { $0.driverNumber == stint.driverNumber && $0.stintNumber == stint.stintNumber }) {
                stints[idx] = stint
            } else {
                stints.append(stint)
            }
        case .pit(let pit):
            pitStops.append(pit)
        case .status(let text):
            statusMessage = text
        }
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
        timingSnapshot = TimingSnapshotBuilder.build(
            at: target,
            drivers: drivers,
            laps: laps,
            stints: stints,
            pitStops: pitStops,
            raceControl: raceControl,
            circuit: circuit,
            ringBuffer: ringBuffer,
            positionHistory: positionHistory,
            replayIntervals: replayIntervals,
            retirementTimes: retirementTimes,
            qualifying: qualifyingPeriods.last { $0.start <= target } ?? qualifyingPeriods.first
        )
    }

    // MARK: - Actual Session End & Lap-Progress Position Fallback

    /// Extends OpenF1's scheduled `date_end` (often fixed at 2 hours) to cover red-flag delays,
    /// restarts, and late finishes using actual lap, position, pit, and flag timestamps.
    static func resolveActualSessionEnd(
        scheduledStart: Date,
        scheduledEnd: Date,
        laps: [OpenF1Lap],
        positions: [OpenF1Position],
        pitStops: [OpenF1Pit],
        raceControl: [OpenF1RaceControl]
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

        var byDriver: [Int: [OpenF1Lap]] = [:]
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
        var matched: OpenF1Lap?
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
