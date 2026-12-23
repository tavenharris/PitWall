import Foundation
import Testing
import PitWallShared
@testable import PitWallDataEngine

@Test("Las Vegas 11420 uses recorded P3 through a pass and backward seek")
func replayPositionHistory() throws {
    let data = Data("""
    [
      {"date":"2026-11-22T05:13:41.567000+00:00","driver_number":3,"position":1},
      {"date":"2026-11-22T05:13:41.567000+00:00","driver_number":12,"position":2},
      {"date":"2026-11-22T05:11:46.700000+00:00","driver_number":63,"position":3},
      {"date":"2026-11-22T05:10:36.466000+00:00","driver_number":1,"position":4},
      {"date":"2026-11-22T05:15:43.630000+00:00","driver_number":1,"position":3},
      {"date":"2026-11-22T05:15:43.630000+00:00","driver_number":63,"position":4}
    ]
    """.utf8)
    let history = try OpenF1DateParser.makeDecoder().decode([OpenF1Position].self, from: data)
    let drivers = [1, 3, 12, 63].map {
        DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "FFFFFF")
    }
    func order(_ time: Date) -> [Int] {
        TimingSnapshotBuilder.build(
            at: time, drivers: drivers, laps: [], stints: [], pitStops: [], raceControl: [],
            circuit: nil, ringBuffer: TelemetryRingBuffer(), positionHistory: history.reversed()
        ).positions.map(\.driverNumber)
    }
    let pass = history.last!.date
    #expect(order(pass.addingTimeInterval(-0.512)) == [3, 12, 63, 1])
    #expect(order(pass) == [3, 12, 1, 63])
    #expect(order(pass.addingTimeInterval(-10)) == [3, 12, 63, 1])
    #expect(order(pass.addingTimeInterval(-600)) == [1, 3, 12, 63])
}

@MainActor
@Test("Continuous sync updates telemetry without repeatedly seeking onboard windows")
func masterTelemetryTicks() {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let coordinator = PlaybackSyncCoordinator(defaults: defaults)
    var ticks: [TimeInterval] = []
    coordinator.onMasterClockTick = { _, elapsed, _ in ticks.append(elapsed) }
    func report(_ elapsed: TimeInterval) {
        coordinator.publishMasterState(elapsedSeconds: elapsed, isPlaying: true,
                                       wallClockTimestamp: nil, currentURL: nil, hasActiveVideo: true)
    }
    report(4849)
    let initial = coordinator.latestCommand
    report(4850)
    #expect(coordinator.latestCommand == initial)
    #expect(ticks == [4850])
    coordinator.autoSyncEnabled = false
    report(4851)
    #expect(ticks == [4850])
}

@Test("A failed drift correction does not create a six-second seek loop")
func followerDriftSuppression() {
    var control = FollowerDriftControl()
    let start = Date()
    func sample(_ seconds: Double, _ drift: Double, ready: Bool = true) -> Bool {
        control.shouldSeek(drift: drift, ready: ready, at: start.addingTimeInterval(seconds))
    }
    #expect(!sample(0, 600))
    #expect(!sample(0.5, 0))
    #expect(!sample(1, 9))
    #expect(!sample(2, 9, ready: false))
    #expect(!sample(3, 9))
    #expect(sample(4, 9))
    #expect(!sample(4.5, 0))
    for t in 5...50 {
        #expect(!sample(Double(t), 9))
    }
    #expect(!sample(51, 0))
    #expect(!sample(54, 0))
    #expect(!sample(55, -8))
    #expect(sample(56, -8))
    control.recordCommandSeek(at: start.addingTimeInterval(57))
    #expect(!sample(58, 9))
    #expect(!sample(62, 9))
    #expect(sample(63, 9))
}

@MainActor
@Test("Paused scrubbing and Lights Out use the current race and require a World Feed signal")
func pausedCalibration() throws {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let coordinator = PlaybackSyncCoordinator(defaults: defaults)
    let start = Date()
    coordinator.activeSession = SessionSummary(
        sessionKey: 11420, meetingKey: 1300, sessionName: "Race", circuitKey: 152,
        circuitShortName: "Vegas", countryName: "USA", location: "Las Vegas", year: 2026,
        dateStart: start, dateEnd: start.addingTimeInterval(7200)
    )
    let lap = start.addingTimeInterval(226)
    #expect(coordinator.calibrateActiveOffset(to: lap, sessionStartTime: start) == nil)
    var times: [Double] = []
    coordinator.onMasterSyncTelemetry = { _, elapsed, _ in times.append(elapsed) }
    for time in [532.5, 533.25, 533.25] {
        coordinator.publishMasterState(elapsedSeconds: time, isPlaying: false, wallClockTimestamp: nil,
                                       currentURL: nil, hasActiveVideo: true)
    }
    #expect(times == [532.5, 533.25])
    #expect(PlaybackSyncCommand.needsFollowerSeek(drift: -0.75, isPlaying: false))
    #expect(!PlaybackSyncCommand.needsFollowerSeek(drift: -0.75, isPlaying: true))
    #expect(!PlaybackSyncCommand.needsFollowerSeek(drift: 0.02, isPlaying: false))
    #expect(coordinator.latestCommand?.targetElapsedSeconds == 533.25)
    #expect(coordinator.calibrateActiveOffset(to: lap, sessionStartTime: start) == -307.25)
    coordinator.adjustActiveVideoOffset(by: 1)
    #expect(coordinator.activeVideoToTelemetryOffset == -306.25)
    coordinator.clearMasterSignal()
    #expect(coordinator.calibrateActiveOffset(to: lap, sessionStartTime: start) == nil)
    #expect(coordinator.activeVideoToTelemetryOffset == -306.25)
}

@Test("OUT follows replay time and a temporary stop is not a retirement")
func replayRetirements() throws {
    let decoder = OpenF1DateParser.makeDecoder()
    let messages = try decoder.decode([OpenF1RaceControl].self, from: Data("""
    [
      {"date":"2026-01-01T00:00:10Z","message":"CAR 1 (VER) RETIRED"},
      {"date":"2026-01-01T00:00:12Z","driver_number":2,"message":"CAR 2 STOPPED"}
    ]
    """.utf8))
    let results = try decoder.decode([OpenF1Result].self, from: Data("""
    [{"driver_number":3,"dnf":false,"dns":true},{"driver_number":4,"dnf":true,"dns":false}]
    """.utf8))
    let laps = try decoder.decode([OpenF1Lap].self, from: Data("""
    [{"driver_number":4,"lap_number":2,"date_start":"2026-01-01T00:00:00Z","duration_sector_1":20}]
    """.utf8))
    let times = OpenF1Result.retirementTimes(results: results, laps: laps, messages: messages)
    let drivers = (1...4).map {
        DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "FFFFFF")
    }
    func retired(_ offset: Double) -> Set<Int> {
        let snapshot = TimingSnapshotBuilder.build(
            at: messages[0].date.addingTimeInterval(offset), drivers: drivers, laps: laps,
            stints: [], pitStops: [], raceControl: messages, circuit: nil,
            ringBuffer: TelemetryRingBuffer(), retirementTimes: times
        )
        return Set(snapshot.positions.filter(\.isRetired).map(\.driverNumber))
    }
    #expect(retired(0) == [1, 3])
    #expect(retired(40) == [1, 3, 4])
    #expect(retired(-1) == [3])
}

@Test("Mini-sectors fill on each driver's clock and reset independently across seeks")
func replayMiniSectors() {
    let start = Date(timeIntervalSince1970: 1000)
    let drivers = [1, 2].map {
        DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "FFFFFF")
    }
    func lap(_ number: Int, _ driver: Int, _ offset: Double) -> OpenF1Lap {
        OpenF1Lap(driverNumber: driver, lapNumber: number, dateStart: start.addingTimeInterval(offset),
                  lapDuration: 90, durationSector1: 20, durationSector2: 40, durationSector3: 30,
                  segmentsSector1: [2049, 2051], segmentsSector2: [2048, 2064], segmentsSector3: [2051, 2049])
    }
    let laps = [lap(1, 1, 0), lap(2, 1, 90), lap(1, 2, 5)]
    func bars(_ seconds: Double, _ driver: Int = 1) -> [[MiniSectorStatus]] {
        TimingSnapshotBuilder.build(at: start.addingTimeInterval(seconds), drivers: drivers, laps: laps,
                                    stints: [], pitStops: [], raceControl: [], circuit: nil,
                                    ringBuffer: TelemetryRingBuffer()).miniSectors[driver] ?? []
    }
    let blank = Array(repeating: [MiniSectorStatus.unknown, .unknown], count: 3)
    #expect(bars(0) == blank)
    #expect(bars(10)[0] == [.green, .unknown])
    #expect(bars(40) == [[.green, .purple], [.yellow, .unknown], blank[2]])
    #expect(bars(90) == blank)
    #expect(bars(90, 2)[2] == [.purple, .unknown])
    #expect(bars(100)[0] == [.green, .unknown])
    #expect(bars(75)[2] == [.purple, .unknown])
}

@MainActor
@Test("Lights Out restores each race independently, including an exact zero offset")
func raceCalibrationPersistence() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let url = try #require(URL(string: "https://example.com/replay"))
    func race(_ key: Int) -> SessionSummary {
        SessionSummary(sessionKey: key, meetingKey: key, sessionName: "Race", circuitKey: key,
                       circuitShortName: "Test", countryName: "Test", location: "Test", year: 2026,
                       dateStart: start, dateEnd: start.addingTimeInterval(7200))
    }
    let coordinator = PlaybackSyncCoordinator(defaults: defaults)
    for (key, time) in [(1, 507.687), (2, 507.662), (3, 200.0)] {
        coordinator.activateRace(race(key), videoURL: url, isDirectVideoURL: false)
        #expect(!coordinator.hasMasterSignal)
        coordinator.publishMasterState(elapsedSeconds: time, isPlaying: false, wallClockTimestamp: nil,
                                       currentURL: nil, hasActiveVideo: true)
        #expect(coordinator.calibrateActiveOffset(to: start.addingTimeInterval(200),
                                                  sessionStartTime: start) == 200 - time)
    }
    let restored = PlaybackSyncCoordinator(defaults: defaults)
    for (key, time) in [(2, 507.662), (1, 507.687), (3, 200.0)] {
        restored.activateRace(race(key), videoURL: url, isDirectVideoURL: false)
        #expect(restored.hasVideoCalibration(for: key))
        #expect(restored.activeVideoToTelemetryOffset == 200 - time)
    }
    restored.resetVideoToTelemetryOffset(for: 3)
    #expect(!restored.hasVideoCalibration(for: 3))
    #expect(restored.hasVideoCalibration(for: 1))
}

@Test("Missing first S1 color fills on schedule and resets on rewinds and new laps")
func missingFirstMiniSector() {
    let start = Date(timeIntervalSince1970: 1000)
    let driver = DriverInfo(driverNumber: 1, acronym: "NOR", fullName: "", teamColorHex: "FFFFFF")
    func lap(_ number: Int, _ codes: [Int?]) -> OpenF1Lap {
        OpenF1Lap(driverNumber: 1, lapNumber: number,
                  dateStart: start.addingTimeInterval(Double(number - 1) * 90),
                  lapDuration: 90, durationSector1: 20, segmentsSector1: codes)
    }
    let laps = [lap(1, [nil, 2048, 2048, 2048, 2048]), lap(2, [2051, 2049]), lap(3, [nil, nil])]
    func firstSector(_ elapsed: Double) -> [MiniSectorStatus] {
        TimingSnapshotBuilder.build(
            at: start.addingTimeInterval(elapsed), drivers: [driver], laps: laps, stints: [],
            pitStops: [], raceControl: [], circuit: nil, ringBuffer: TelemetryRingBuffer()
        ).miniSectors[1]?.first ?? []
    }
    #expect(firstSector(4) == [.completed, .unknown, .unknown, .unknown, .unknown])
    #expect(firstSector(20) == [.completed, .yellow, .yellow, .yellow, .yellow])
    #expect(firstSector(90) == [.unknown, .unknown])
    #expect(firstSector(100) == [.purple, .unknown])
    #expect(firstSector(200) == [.unknown, .unknown])
    #expect(firstSector(3.99) == Array(repeating: .unknown, count: 5))
}

@Test("Unchanged S1 opening color survives consecutive laps, seeks and independent drivers")
func firstMiniSectorDeltas() {
    let start = Date(timeIntervalSince1970: 1000)
    let drivers = [1, 81].map { DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "FFFFFF") }
    func lap(_ driver: Int, _ number: Int, _ code: Int?) -> OpenF1Lap {
        OpenF1Lap(driverNumber: driver, lapNumber: number,
                  dateStart: start.addingTimeInterval(Double(number - 1) * 90),
                  lapDuration: 90, durationSector1: 20, segmentsSector1: [code, 2048])
    }
    let laps = [lap(1, 1, 2049), lap(81, 1, 2048), lap(1, 2, nil), lap(81, 2, nil),
                lap(1, 3, nil), lap(1, 4, 2048), lap(1, 6, nil)]
    func first(_ seconds: Double, _ driver: Int = 1) -> MiniSectorStatus? {
        TimingSnapshotBuilder.build(
            at: start.addingTimeInterval(seconds), drivers: drivers, laps: laps.reversed(),
            stints: [], pitStops: [], raceControl: [], circuit: nil, ringBuffer: TelemetryRingBuffer()
        ).miniSectors[driver]?.first?.first
    }
    #expect(first(280) == .yellow)
    #expect(first(190) == .green)
    #expect(first(180) == .unknown)
    #expect(first(100) == .green)
    #expect(first(100, 81) == .yellow)
    #expect(first(460) == .completed)
}
