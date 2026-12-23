import Foundation
import simd
import Testing
@testable import PitWallDataEngine
@testable import PitWallShared

@Suite("Race graphs and onboard tracking")
struct RaceGraphBuilderTests {
    private let ver = DriverInfo(driverNumber: 1, acronym: "VER", fullName: "Max Verstappen", teamColorHex: "3671C6")
    private let nor = DriverInfo(driverNumber: 4, acronym: "NOR", fullName: "Lando Norris", teamColorHex: "FF8000")
    private let lec = DriverInfo(driverNumber: 16, acronym: "LEC", fullName: "Charles Leclerc", teamColorHex: "E8002D")

    private func makeCircularCircuit() -> CircuitLayout {
        let count = 100
        let pts = (0..<count).map { i -> SIMD3<Float> in
            let theta = Float(i) / Float(count) * 2.0 * .pi
            return SIMD3<Float>(cos(theta) * 1000, sin(theta) * 1000, 0)
        }
        return CircuitLayout(circuitKey: 99, name: "Test Ring", trackPoints: pts)
    }

    @Test func circleOfDoomDetectsRejoinTraffic() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let circuit = makeCircularCircuit()
        let ring = TelemetryRingBuffer()

        // 100s lap, pit loss 20s -> VER at 0.50 rejoins at 0.30.
        // NOR at 0.31 is ~1.0s ahead of rejoin -> IN traffic (±2.5s).
        // LEC at 0.70 is far away -> NOT in traffic.
        let pVer = circuit.trackPoints[50]
        let pNor = circuit.trackPoints[31]
        let pLec = circuit.trackPoints[70]
        ring.appendLocation(driverNumber: 1, timestamp: base, position: pVer)
        ring.appendLocation(driverNumber: 4, timestamp: base, position: pNor)
        ring.appendLocation(driverNumber: 16, timestamp: base, position: pLec)

        let laps = [
            OpenF1Lap(driverNumber: 1, lapNumber: 5, dateStart: base.addingTimeInterval(-50), lapDuration: 100),
            OpenF1Lap(driverNumber: 4, lapNumber: 5, dateStart: base.addingTimeInterval(-31), lapDuration: 100),
            OpenF1Lap(driverNumber: 16, lapNumber: 5, dateStart: base.addingTimeInterval(-70), lapDuration: 100)
        ]
        let snapshot = TimingSnapshot(
            timestamp: base,
            lapNumber: 5,
            totalLaps: 50,
            positions: [
                DriverTimingEntry(driverNumber: 16, position: 1),
                DriverTimingEntry(driverNumber: 1, position: 2),
                DriverTimingEntry(driverNumber: 4, position: 3)
            ]
        )

        let result = RaceGraphBuilder.buildCircleOfDoom(
            at: base,
            focusDriverNumber: 1,
            pitLossSeconds: 20,
            trafficWindowSeconds: 2.5,
            snapshot: snapshot,
            drivers: [ver, nor, lec],
            laps: laps,
            circuit: circuit,
            ringBuffer: ring
        )

        #expect(result.focusDriverNumber == 1)
        #expect(result.trafficCars.map(\.driverNumber) == [4])
        #expect(result.predictedRejoinPosition == 3) // NOR passes VER during 20s pit stop (gap was 19s)
    }

    @Test func raceTraceVsDriverZeroesReferenceAndMarksPitAndSC() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let laps = [
            OpenF1Lap(driverNumber: 1, lapNumber: 1, dateStart: base, lapDuration: 90),
            OpenF1Lap(driverNumber: 1, lapNumber: 2, dateStart: base.addingTimeInterval(90), lapDuration: 90),
            OpenF1Lap(driverNumber: 1, lapNumber: 3, dateStart: base.addingTimeInterval(180), lapDuration: 90),
            OpenF1Lap(driverNumber: 4, lapNumber: 1, dateStart: base, lapDuration: 91),
            OpenF1Lap(driverNumber: 4, lapNumber: 2, dateStart: base.addingTimeInterval(91), lapDuration: 112, isPitOutLap: true),
            OpenF1Lap(driverNumber: 4, lapNumber: 3, dateStart: base.addingTimeInterval(203), lapDuration: 89)
        ]
        let rc = [
            OpenF1RaceControl(date: base.addingTimeInterval(95), lapNumber: 2, category: "SafetyCar", flag: nil, message: "SAFETY CAR DEPLOYED"),
            OpenF1RaceControl(date: base.addingTimeInterval(190), lapNumber: 3, category: "Flag", flag: "GREEN", message: "TRACK CLEAR")
        ]

        let trace = RaceGraphBuilder.buildRaceTrace(
            baseline: .selectedDriver,
            referenceDriverNumber: 1,
            currentLap: 3,
            drivers: [ver, nor],
            laps: laps,
            stints: [OpenF1Stint(driverNumber: 1, stintNumber: 1, lapStart: 1, lapEnd: 3, compound: "MEDIUM")],
            pitStops: [OpenF1Pit(driverNumber: 4, date: base.addingTimeInterval(92), lapNumber: 2, pitDuration: 22.5)],
            raceControl: rc
        )

        #expect(trace.referenceDriverNumber == 1)
        let verPts = trace.pointsByDriver[1] ?? []
        let norPts = trace.pointsByDriver[4] ?? []
        #expect(verPts.allSatisfy { abs($0.deltaSeconds) < 1e-6 })
        #expect(norPts.count == 3)
        #expect(abs(norPts[0].deltaSeconds - (-1.0)) < 1e-6)
        #expect(norPts[1].isPitLap)
        #expect(trace.neutralizations.count == 1)
        #expect(trace.neutralizations[0].flag == .safetyCar)
    }

    @Test func ringBufferFramesSliceDownsamplesCorrectly() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let ring = TelemetryRingBuffer()
        for i in 0..<100 {
            ring.appendCarData(
                driverNumber: 1,
                timestamp: base.addingTimeInterval(Double(i)),
                speed: 200 + i,
                gear: 6,
                throttle: 80,
                brake: 0,
                drs: 12
            )
        }
        let sliced = ring.frames(for: 1, from: base.addingTimeInterval(10), to: base.addingTimeInterval(69), maxPoints: 20)
        #expect(sliced.count == 20)
        #expect(sliced.first?.speed == 210)
        #expect(sliced.last?.speed == 269)
    }

    @MainActor @Test func onboardOpenCloseTrackingIsRefCounted() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = PlaybackSyncCoordinator(defaults: defaults)

        #expect(!coordinator.isOnboardOpen(for: "VER"))
        coordinator.registerOnboardOpen(acronym: "ver")
        #expect(coordinator.isOnboardOpen(for: "VER"))
        coordinator.registerOnboardOpen(acronym: "VER")
        coordinator.registerOnboardClosed(acronym: "VER")
        #expect(coordinator.isOnboardOpen(for: "VER"))
        coordinator.registerOnboardClosed(acronym: "ver")
        #expect(!coordinator.isOnboardOpen(for: "VER"))
    }

    @Test func estimatedPitLossUsesStopsThenCircuitFallback() {
        #expect(RaceGraphBuilder.estimatedPitLoss(from: [], circuitKey: 61) == 28.5) // Singapore
        #expect(RaceGraphBuilder.estimatedPitLoss(from: [], circuitKey: 22) == 19.5) // Monaco
        #expect(RaceGraphBuilder.estimatedPitLoss(from: [], circuitKey: 9999) == 22.0) // default

        let stops = [
            OpenF1Pit(driverNumber: 1, date: Date(), lapNumber: 15, pitDuration: 23.1),
            OpenF1Pit(driverNumber: 4, date: Date(), lapNumber: 16, pitDuration: 23.7),
            OpenF1Pit(driverNumber: 16, date: Date(), lapNumber: 17, pitDuration: 24.1)
        ]
        #expect(RaceGraphBuilder.estimatedPitLoss(from: stops, circuitKey: 61) == 23.5)
    }
}
