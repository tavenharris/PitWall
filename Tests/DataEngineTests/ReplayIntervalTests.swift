import Foundation
import Testing
import PitWallShared
@testable import PitWallDataEngine

@Test("Abu Dhabi 11436 uses recorded intervals across seeks and position changes")
func replayIntervals() throws {
    let decoder = OpenF1DateParser.makeDecoder()
    let updates = try decoder.decode([OpenF1Interval].self, from: Data("""
    [
      {"date":"2026-12-06T13:43:43.622000+00:00","driver_number":1,"interval":5.252,"gap_to_leader":5.252},
      {"date":"2026-12-06T13:43:35.234000+00:00","driver_number":1,"interval":5.419,"gap_to_leader":5.419},
      {"date":"2026-12-06T13:43:35Z","driver_number":3,"interval":1.2,"gap_to_leader":6.619},
      {"date":"2026-12-06T13:43:42Z","driver_number":3,"interval":null,"gap_to_leader":"+1 LAP"}
    ]
    """.utf8))
    let positions = try decoder.decode([OpenF1Position].self, from: Data("""
    [
      {"date":"2026-12-06T13:43:00Z","driver_number":81,"position":1},
      {"date":"2026-12-06T13:43:00Z","driver_number":1,"position":2},
      {"date":"2026-12-06T13:43:00Z","driver_number":3,"position":3},
      {"date":"2026-12-06T13:43:46Z","driver_number":1,"position":3},
      {"date":"2026-12-06T13:43:46Z","driver_number":3,"position":2}
    ]
    """.utf8))
    let history = ReplayIntervals(updates)
    let drivers = [81, 1, 3].map {
        DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "FFFFFF")
    }
    func snapshot(_ offset: Double) -> TimingSnapshot {
        TimingSnapshotBuilder.build(
            at: positions[0].date.addingTimeInterval(offset), drivers: drivers,
            laps: [], stints: [], pitStops: [], raceControl: [], circuit: nil,
            ringBuffer: TelemetryRingBuffer(), positionHistory: positions, replayIntervals: history
        )
    }
    #expect(snapshot(44).positions[1].intervalText == "+5.252")
    #expect(snapshot(44).positions[2].gapToLeader == "+1 LAP")
    #expect(snapshot(44).positions[2].intervalText == "—")
    let earlier = snapshot(36.32)
    #expect(earlier.positions[1].intervalText == "+5.419")
    #expect(earlier.intervals[1] == 5.419)
    #expect(earlier.positions[2].intervalText == "+1.200")
    #expect(earlier.positions[2].gapToLeader == "+6.619")
    #expect(snapshot(35).positions[1].intervalText == "—")
    #expect(snapshot(46).positions[2].intervalText == "—")
}
