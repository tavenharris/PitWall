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

    @MainActor @Test func monacoRedFlagRestartAndInfringementNoteFlow() {
        let start = Date(timeIntervalSince1970: 1_780_837_200) // 2026-06-07T13:00:00Z
        let scheduledEnd = start.addingTimeInterval(7200)    // 15:00:00Z (scheduled 2h cutoff)
        let redFlagTime = start.addingTimeInterval(5707)     // 14:35:07Z
        let trackClearTime = start.addingTimeInterval(7248)  // 15:00:48Z
        let restartTime = start.addingTimeInterval(7920)     // 15:12:00Z
        let noteTime = start.addingTimeInterval(8375)        // 15:19:35Z (RED FLAG INFRINGEMENT)
        let finishTime = start.addingTimeInterval(8803)      // 15:26:43Z

        let ver = DriverInfo(driverNumber: 3, acronym: "VER", fullName: "Max Verstappen", teamColorHex: "3671C6")
        let rc = [
            OpenF1RaceControl(date: redFlagTime, lapNumber: 68, category: "SessionStatus", message: "SESSION ABORTED"),
            OpenF1RaceControl(date: redFlagTime, lapNumber: 68, category: "Other", message: "RED FLAG - RACE SUSPENDED"),
            OpenF1RaceControl(date: trackClearTime, lapNumber: 68, category: "Flag", flag: "CLEAR", message: "TRACK CLEAR"),
            OpenF1RaceControl(date: restartTime, lapNumber: 68, category: "SessionStatus", message: "SESSION STARTED"),
            OpenF1RaceControl(date: noteTime, lapNumber: 73, category: "Other", message: "INCIDENT INVOLVING CAR 6 (HAD) NOTED - RED FLAG INFRINGEMENT"),
            OpenF1RaceControl(date: finishTime, lapNumber: 78, category: "Flag", flag: "CHEQUERED", scope: "Track", message: "CHEQUERED FLAG")
        ]
        let laps = [
            OpenF1Lap(driverNumber: 3, lapNumber: 73, dateStart: noteTime.addingTimeInterval(-30), lapDuration: 78.0)
        ]

        // 1. Session end extends past the scheduled 2-hour cutoff.
        let resolvedEnd = LiveTelemetryStore.resolveActualSessionEnd(
            scheduledStart: start,
            scheduledEnd: scheduledEnd,
            laps: laps,
            positions: [],
            pitStops: [],
            raceControl: rc
        )
        #expect(resolvedEnd >= finishTime)

        let ring = TelemetryRingBuffer()
        // 2. Active red flag during stoppage.
        let duringRed = TimingSnapshotBuilder.build(
            at: redFlagTime.addingTimeInterval(60),
            drivers: [ver], laps: laps, stints: [], pitStops: [], raceControl: rc, circuit: nil, ringBuffer: ring
        )
        #expect(duringRed.flagStatus == .red)

        // 3. Green flag after restart even when steward notes a "RED FLAG INFRINGEMENT".
        let duringRestart = TimingSnapshotBuilder.build(
            at: noteTime.addingTimeInterval(5),
            drivers: [ver], laps: laps, stints: [], pitStops: [], raceControl: rc, circuit: nil, ringBuffer: ring
        )
        #expect(duringRestart.flagStatus == .green)

        // 4. Chequered flag after finish.
        let afterFinish = TimingSnapshotBuilder.build(
            at: finishTime.addingTimeInterval(10),
            drivers: [ver], laps: laps, stints: [], pitStops: [], raceControl: rc, circuit: nil, ringBuffer: ring
        )
        #expect(afterFinish.flagStatus == .chequered)
    }

    @Test func trackPositionInterpolatorHandlesWrapAndZeroPlaceholder() {
        #expect(TrackArcTable.isZeroPlaceholder(.zero))
        #expect(!TrackArcTable.isZeroPlaceholder(SIMD3<Float>(-1448, -197, 749)))

        let square = TrackPositionInterpolator(points: [
            SIMD3<Float>(0, 0, 0),
            SIMD3<Float>(100, 0, 0),
            SIMD3<Float>(100, 100, 0),
            SIMD3<Float>(0, 100, 0)
        ])
        let halfway = square.position(atFraction: 0.5)
        #expect(halfway != nil)
        #expect(abs((halfway?.x ?? 0) - 100) < 0.01)
        #expect(abs((halfway?.y ?? 0) - 100) < 0.01)
    }
}
