import Foundation
import Testing
import PitWallShared
@testable import PitWallDataEngine

@Test("Qualifying joins red flag restarts and respects delayed periods")
func qualifyingPeriods() {
    let start = Date(timeIntervalSince1970: 1000)
    let events: [OpenF1RaceControl] = [
        .init(date: start, message: "SESSION STARTED"),
        .init(date: start, message: "GREEN LIGHT - PIT EXIT OPEN"),
        .init(date: start + 100, message: "SESSION ABORTED"),
        .init(date: start + 300, message: "SESSION STARTED"),
        .init(date: start + 1280, message: "SESSION FINISHED"),
        .init(date: start + 1280, flag: "CHEQUERED"),
        .init(date: start + 2100, message: "SESSION STARTED")
    ]
    let periods = QualifyingPeriod.periods(messages: events.reversed(), scheduledStart: start, sprint: true)
    #expect(periods.map(\.name) == ["SQ1", "SQ2"])
    #expect(periods.map(\.start) == [start, start + 2100])
    #expect(periods.first?.finish == start + 1280)
    #expect(periods.last?.finish == nil)
}

@Test("Qualifying counts completed flying laps, handles deletions and resets on seek")
func qualifyingTiming() {
    let start = Date(timeIntervalSince1970: 1000)
    let events: [OpenF1RaceControl] = [
        .init(date: start, message: "SESSION STARTED"),
        .init(date: start + 100, message: "CAR 3 (VER) TIME 1:20.000 DELETED - TRACK LIMITS AT TURN 8 LAP 3"),
        .init(date: start + 150, flag: "CHEQUERED"),
        .init(date: start + 400, message: "SESSION STARTED")
    ]
    let laps: [OpenF1Lap] = [
        .init(driverNumber: 3, lapNumber: 1, dateStart: start, lapDuration: 80),
        .init(driverNumber: 1, lapNumber: 1, dateStart: start, lapDuration: 80.25),
        .init(driverNumber: 3, lapNumber: 2, dateStart: start + 80, lapDuration: 79),
        .init(driverNumber: 1, lapNumber: 2, dateStart: start + 151, lapDuration: 77),
        .init(driverNumber: 3, lapNumber: 3, dateStart: start + 410, lapDuration: 78, isPitOutLap: true)
    ]
    let periods = QualifyingPeriod.periods(messages: events, scheduledStart: start, sprint: false)
    func at(_ seconds: Double) -> TimingSnapshot {
        let time = start + seconds
        return TimingSnapshotBuilder.build(
            at: time, drivers: [1, 3].map { DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "") },
            laps: laps, stints: [], pitStops: [], raceControl: events, circuit: nil,
            ringBuffer: TelemetryRingBuffer(), qualifying: periods.last { $0.start <= time }
        )
    }
    #expect(at(79).positions.allSatisfy { $0.bestLapTime == nil })
    #expect(at(90).positions.map(\.gapToLeader) == ["1:20.000", "+0.250"])
    #expect(at(101).positions.last?.bestLapTime == nil)
    #expect(at(250).positions.map(\.bestLapTime) == [79, 80.25])
    #expect(at(500).qualifyingPhase == "Q2")
    #expect(at(500).positions.allSatisfy { $0.bestLapTime == nil })
    #expect(at(90).positions.first?.bestLapTime == 80)
}

@Test("Qualifying and sprint shootout offer only telemetry graphs")
func qualifyingGraphs() {
    func graphs(_ name: String) -> [RaceGraphKind] {
        RaceGraphKind.available(for: SessionSummary(
            sessionKey: 1, meetingKey: 1, sessionName: name, circuitKey: 1,
            circuitShortName: "", countryName: "", location: "", year: 2026,
            dateStart: .distantPast, dateEnd: .distantFuture
        ))
    }
    #expect(graphs("Qualifying") == [.telemetry])
    #expect(graphs("Sprint Qualifying") == [.telemetry])
    #expect(graphs("Sprint Shootout") == [.telemetry])
    #expect(graphs("Sprint") == RaceGraphKind.allCases)
    #expect(graphs("Race") == RaceGraphKind.allCases)
}

@Test("Map follows period participation before flying laps and after rewinding")
func qualifyingMapRoster() {
    let start = Date(timeIntervalSince1970: 1000)
    let drivers = (1...22).map { DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "") }
    var events: [OpenF1RaceControl] = []
    var laps: [OpenF1Lap] = []
    for (index, count) in [22, 16, 10].enumerated() {
        let green = start + Double(index * 1500)
        events.append(.init(date: green, message: "SESSION STARTED"))
        events.append(.init(date: green + 900, flag: "CHEQUERED"))
        for number in 1...count {
            laps.append(.init(driverNumber: number, lapNumber: index + 1, dateStart: green + 120, isPitOutLap: true))
        }
    }
    let periods = QualifyingPeriod.periods(messages: events, scheduledStart: start, sprint: false, laps: laps)
    func visible(_ seconds: Double) -> [Int] {
        let time = start + seconds
        let snapshot = TimingSnapshotBuilder.build(
            at: time, drivers: drivers, laps: laps, stints: [], pitStops: [], raceControl: events,
            circuit: nil, ringBuffer: TelemetryRingBuffer(), retirementTimes: [1: start + 3100],
            qualifying: periods.last { $0.start <= time }
        )
        return snapshot.mapDrivers(from: drivers).map(\.driverNumber)
    }
    #expect(visible(3000) == Array(1...10))
    #expect(visible(3150) == Array(2...10))
    #expect(visible(1500) == Array(1...16))
    #expect(visible(100) == Array(1...22))
    #expect(visible(3001) == Array(1...10))
}

@Test("Vegas Q3 badges persist through cooldown laps and exclude eliminated drivers")
func qualifyingFinishBadges() {
    let zero = Date(timeIntervalSince1970: 10000)
    let events: [OpenF1RaceControl] = [
        .init(date: zero - 780, message: "SESSION STARTED"),
        .init(date: zero, flag: "CHEQUERED")
    ]
    let laps: [OpenF1Lap] = [
        .init(driverNumber: 3, lapNumber: 20, dateStart: zero - 18.844, lapDuration: 94.834),
        .init(driverNumber: 3, lapNumber: 21, dateStart: zero + 75.967, lapDuration: 134.625),
        .init(driverNumber: 12, lapNumber: 25, dateStart: zero - 2.187, lapDuration: 93.893),
        .init(driverNumber: 12, lapNumber: 26, dateStart: zero + 91.805, lapDuration: 142.414),
        .init(driverNumber: 6, lapNumber: 19, dateStart: zero - 500, lapDuration: 94.592),
        .init(driverNumber: 6, lapNumber: 21, dateStart: zero - 129.77, lapDuration: 286.328, isPitOutLap: true),
        .init(driverNumber: 6, lapNumber: 22, dateStart: zero - 22.375, durationSector1: 26.848, durationSector2: 32.03),
        .init(driverNumber: 16, lapNumber: 17, dateStart: zero - 1200, lapDuration: 95)
    ]
    let period = QualifyingPeriod.periods(messages: events, scheduledStart: zero - 780, sprint: false, laps: laps).first
    func finished(_ seconds: Double) -> [Int] {
        let snapshot = TimingSnapshotBuilder.build(
            at: zero + seconds, drivers: [3, 6, 12, 16].map { DriverInfo(driverNumber: $0, acronym: "", fullName: "", teamColorHex: "") },
            laps: laps, stints: [], pitStops: [], raceControl: events, circuit: nil,
            ringBuffer: TelemetryRingBuffer(), qualifying: period
        )
        return snapshot.positions.filter(\.isFinished).map(\.driverNumber).sorted()
    }
    #expect(finished(0).isEmpty)
    #expect(finished(76) == [3])
    #expect(finished(91.72) == [3, 12])
    #expect(finished(95) == [3, 12])
    #expect(finished(300) == [3, 12])
    #expect(finished(60).isEmpty)
}

@Test("Missing qualifying times require a recorded forward crossing on the track")
func qualifyingPositionFinish() {
    let zero = Date(timeIntervalSince1970: 10000)
    let events = [OpenF1RaceControl(date: zero, flag: "CHEQUERED")]
    let laps = [OpenF1Lap(driverNumber: 3, lapNumber: 20, dateStart: zero - 19)]
    let period = QualifyingPeriod.periods(messages: events, scheduledStart: zero - 780, sprint: false, laps: laps).first
    let circuit = CircuitLayout(circuitKey: 152, name: "Las Vegas", trackPoints: [
        [2105, -575, 0], [2155, -516, 0], [2273, -380, 0]
    ])
    let ring = TelemetryRingBuffer()
    func finished(_ seconds: Double) -> Bool {
        TimingSnapshotBuilder.build(
            at: zero + seconds, drivers: [], laps: laps, stints: [], pitStops: [], raceControl: events,
            circuit: circuit, ringBuffer: ring, qualifying: period
        ).positions.first?.isFinished == true
    }
    #expect(!finished(300))
    ring.appendLocation(driverNumber: 3, timestamp: zero + 75.904, position: [2076, -609, 0])
    ring.appendLocation(driverNumber: 3, timestamp: zero + 76.164, position: [2204, -458, 0])
    #expect(!finished(75.95))
    #expect(finished(76.2))
    #expect(!finished(70))
    ring.clear()
    for (i, point) in [SIMD3<Float>(2076, -609, 0), [2204, -458, 0], [2076, -609, 0],
                       [2204, -458, 0], [1876, -409, 0], [2004, -258, 0]].enumerated() {
        ring.appendLocation(driverNumber: 3, timestamp: zero + [-0.5, 0.1, 0.5, 4, 7, 7.3][i], position: point)
    }
    #expect(!finished(10))
}
