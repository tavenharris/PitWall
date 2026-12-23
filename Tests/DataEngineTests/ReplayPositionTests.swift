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
