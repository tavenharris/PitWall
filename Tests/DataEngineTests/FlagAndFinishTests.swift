import Foundation
import Testing
@testable import PitWallDataEngine
@testable import PitWallShared

@Suite("Chequered flag and finished driver state")
struct FlagAndFinishTests {
    @Test func chequeredFlagNeverParsesAsRedFlag() {
        #expect(TrackFlagStatus.from(openF1Flag: "CHEQUERED", category: "Flag", message: "CHEQUERED FLAG") == .chequered)
        #expect(TrackFlagStatus.from(openF1Flag: "CHECKERED", category: "Flag", message: "CHECKERED FLAG") == .chequered)
        #expect(TrackFlagStatus.from(openF1Flag: "CLEAR", category: "Flag", message: "TRACK CLEAR") == .green)
        #expect(TrackFlagStatus.from(openF1Flag: "RED", category: "Flag", message: "RED FLAG") == .red)
        #expect(TrackFlagStatus.from(openF1Flag: nil, category: "Flag", message: "RED FLAG") == .red)
        #expect(TrackFlagStatus.from(openF1Flag: nil, category: "Flag", message: "CAR 1 RETIRED") == .green)
    }

    @Test func driversReceiveFinishedStateAsTheyCrossTheLine() {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let pia = DriverInfo(driverNumber: 81, acronym: "PIA", fullName: "Oscar Piastri", teamColorHex: "FF8000")
        let nor = DriverInfo(driverNumber: 4, acronym: "NOR", fullName: "Lando Norris", teamColorHex: "FF8000")
        let ring = TelemetryRingBuffer()

        let laps = [
            OpenF1Lap(driverNumber: 81, lapNumber: 50, dateStart: t0.addingTimeInterval(-80), lapDuration: 80.5),
            OpenF1Lap(driverNumber: 4, lapNumber: 50, dateStart: t0.addingTimeInterval(-80), lapDuration: 85.0)
        ]
        let rc = [
            OpenF1RaceControl(date: t0, lapNumber: 50, category: "Flag", flag: "CHEQUERED", scope: "Track", message: "CHEQUERED FLAG"),
            // Stray post-race red flag must not turn the track red after the chequered flag fell.
            OpenF1RaceControl(date: t0.addingTimeInterval(2), lapNumber: 50, category: "Flag", flag: "RED", scope: "Track", message: "RED FLAG")
        ]

        // At t0 + 1.0s: PIA has finished (t0 + 0.5s), NOR is still racing to the line (t0 + 5.0s).
        let midFinish = TimingSnapshotBuilder.build(
            at: t0.addingTimeInterval(1.0),
            drivers: [pia, nor],
            laps: laps,
            stints: [],
            pitStops: [],
            raceControl: rc,
            circuit: nil,
            ringBuffer: ring
        )
        #expect(midFinish.flagStatus == .chequered)
        #expect(midFinish.positions.first(where: { $0.driverNumber == 81 })?.isFinished == true)
        #expect(midFinish.positions.first(where: { $0.driverNumber == 4 })?.isFinished == false)

        // At t0 + 6.0s: both PIA and NOR have crossed the line and are finished.
        let allFinished = TimingSnapshotBuilder.build(
            at: t0.addingTimeInterval(6.0),
            drivers: [pia, nor],
            laps: laps,
            stints: [],
            pitStops: [],
            raceControl: rc,
            circuit: nil,
            ringBuffer: ring
        )
        #expect(allFinished.flagStatus == .chequered)
        #expect(allFinished.positions.allSatisfy { $0.isFinished })
    }

    @Test func qualifyingGreenLightResetsChequeredBetweenSegments() {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let ver = DriverInfo(driverNumber: 1, acronym: "VER", fullName: "Max Verstappen", teamColorHex: "3671C6")
        let rc = [
            OpenF1RaceControl(date: t0, lapNumber: 1, category: "Flag", flag: "CHEQUERED", scope: "Track", message: "CHEQUERED FLAG"),
            OpenF1RaceControl(date: t0.addingTimeInterval(300), lapNumber: 1, category: "Flag", flag: "GREEN", scope: "Track", message: "GREEN LIGHT - PIT EXIT OPEN")
        ]
        let snap = TimingSnapshotBuilder.build(
            at: t0.addingTimeInterval(305),
            drivers: [ver],
            laps: [],
            stints: [],
            pitStops: [],
            raceControl: rc,
            circuit: nil,
            ringBuffer: TelemetryRingBuffer()
        )
        #expect(snap.flagStatus == .green)
        #expect(snap.positions.first?.isFinished == false)
    }
}
