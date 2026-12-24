import Foundation
import simd
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("OpenF1 Decoding, TimingSnapshotBuilder & LiveTelemetryStore")
struct OpenF1DecodingAndSnapshotTests {
    @Test("Replay listings exclude future, ongoing and cancelled sessions")
    func replayCalendar() throws {
        let data = Data("""
        [
          {"session_key":1,"date_start":"2027-03-01T10:00:00Z","date_end":"2027-03-01T12:00:00Z"},
          {"session_key":2,"date_start":"2027-03-01T10:00:00Z","date_end":"2027-03-01T12:00:00Z","is_cancelled":true}
        ]
        """.utf8)
        let sessions = try OpenF1DateParser.makeDecoder().decode([OpenF1Session].self, from: data)
        let end = sessions[0].dateEnd
        #expect(!sessions[0].eligibleForReplay(at: end - 86400))
        #expect(!sessions[0].eligibleForReplay(at: end - 1))
        #expect(sessions[0].eligibleForReplay(at: end))
        #expect(!sessions[1].eligibleForReplay(at: end + 86400))
    }

    @Test("OpenF1DateParser handles fractional seconds, whole seconds, and offsets")
    func flexibleDateParsing() {
        let d1 = OpenF1DateParser.parse("2025-07-27T13:04:00.250+00:00")
        let d2 = OpenF1DateParser.parse("2025-07-27T13:04:00.250000Z")
        let d3 = OpenF1DateParser.parse("2025-07-27T13:04:00Z")
        let d4 = OpenF1DateParser.parse("2025-07-27T15:04:00.250+02:00")

        #expect(d1 != nil && d2 != nil && d3 != nil && d4 != nil)
        #expect(abs(d1!.timeIntervalSince(d2!)) < 1e-6)
        #expect(abs(d1!.timeIntervalSince(d4!)) < 1e-6)
        #expect(abs(d1!.timeIntervalSince(d3!) - 0.25) < 1e-6)
        #expect(OpenF1DateParser.parse("not-a-date") == nil)
    }

    @Test("BundledDemoSample round-trips cleanly with ISO-8601 dates and SIMD3 arrays")
    func bundledDemoRoundTrip() throws {
        let t0 = OpenF1DateParser.parse("2025-07-27T13:00:00.000Z")!
        let t1 = t0.addingTimeInterval(120)

        let sample = BundledDemoSample(
            session: SessionSummary(
                sessionKey: 999901,
                meetingKey: 1265,
                sessionName: "Race",
                circuitKey: 7,
                circuitShortName: "Spa",
                countryName: "Belgium",
                location: "Spa-Francorchamps",
                year: 2025,
                dateStart: t0,
                dateEnd: t1,
                isDemo: true
            ),
            circuit: CircuitLayout(
                circuitKey: 7,
                year: 2025,
                name: "Spa-Francorchamps",
                trackPoints: [SIMD3(0, 0, 400), SIMD3(100, 0, 410), SIMD3(100, 100, 450), SIMD3(0, 100, 420)],
                corners: [CircuitCorner(number: 1, position: SIMD3(0, 0, 400))],
                marshalSectors: [MarshalSector(number: 1, position: SIMD3(0, 0, 400), trackStartIndex: 0, trackEndIndex: 1, trackFractionStart: 0, trackFractionEnd: 0.5)]
            ),
            drivers: [
                DriverInfo(driverNumber: 1, acronym: "VER", fullName: "Max Verstappen", teamName: "Red Bull Racing", teamColorHex: "3671C6")
            ],
            locationSamples: [
                OpenF1Location(driverNumber: 1, date: t0, x: 0, y: 0, z: 400)
            ],
            carDataSamples: [
                OpenF1CarData(driverNumber: 1, date: t0, speed: 280, rpm: 11200, nGear: 7, throttle: 100, brake: 0, drs: 12)
            ],
            laps: [
                OpenF1Lap(
                    driverNumber: 1,
                    lapNumber: 1,
                    dateStart: t0,
                    lapDuration: 105.4,
                    durationSector1: 31.2,
                    durationSector2: 45.8,
                    durationSector3: 28.4,
                    segmentsSector1: [2048, 2049, 2051, 2064]
                )
            ],
            stints: [
                OpenF1Stint(driverNumber: 1, stintNumber: 1, lapStart: 1, compound: "MEDIUM", tyreAgeAtStart: 2)
            ],
            pitStops: [
                OpenF1Pit(driverNumber: 1, date: t0.addingTimeInterval(60), lapNumber: 1, pitDuration: 22.3)
            ],
            raceControl: [
                OpenF1RaceControl(date: t0.addingTimeInterval(10), lapNumber: 1, category: "Flag", flag: "YELLOW", scope: "Sector", sector: 2, message: "YELLOW IN SECTOR 2")
            ]
        )

        let encoder = OpenF1DateParser.makeEncoder()
        let jsonData = try encoder.encode(sample)
        let jsonString = String(data: jsonData, encoding: .utf8)!
        // Ensure SIMD3<Float> encoded as array `[x,y,z]`
        #expect(jsonString.contains("[0,0,400]") || jsonString.contains("[0.0,0.0,400.0]"))

        let decoded = try OpenF1DateParser.makeDecoder().decode(BundledDemoSample.self, from: jsonData)
        #expect(decoded.session.sessionKey == 999901)
        #expect(decoded.circuit.trackPoints.count == 4)
        #expect(decoded.drivers.count == 1)
        #expect(decoded.laps[0].decodedMiniSectors[0] == [.yellow, .green, .purple, .pitLane])
        #expect(decoded.stints[0].tyreAgeAtStart == 2)
        #expect(decoded.pitStops[0].pitDuration == 22.3)
        #expect(decoded.raceControl[0].sector == 2)
    }

    @Test("TimingSnapshotBuilder computes positions, sectors, tires, mini-sectors, and per-sector flags")
    func timingSnapshotBuilderAccuracy() {
        let t0 = OpenF1DateParser.parse("2025-07-27T13:00:00Z")!
        let queryTime = t0.addingTimeInterval(110)

        let circuit = CircuitLayout(
            circuitKey: 7,
            name: "Test Loop",
            trackPoints: [
                SIMD3(0, 0, 0),
                SIMD3(100, 0, 0),
                SIMD3(200, 0, 0),
                SIMD3(200, 100, 0),
                SIMD3(100, 100, 0),
                SIMD3(0, 100, 0)
            ],
            marshalSectors: [
                MarshalSector(number: 1, position: SIMD3(0, 0, 0), trackStartIndex: 0, trackEndIndex: 1, trackFractionStart: 0, trackFractionEnd: 0.33),
                MarshalSector(number: 2, position: SIMD3(200, 0, 0), trackStartIndex: 2, trackEndIndex: 3, trackFractionStart: 0.33, trackFractionEnd: 0.66),
                MarshalSector(number: 3, position: SIMD3(100, 100, 0), trackStartIndex: 4, trackEndIndex: 5, trackFractionStart: 0.66, trackFractionEnd: 1.0)
            ]
        )

        let drivers = [
            DriverInfo(driverNumber: 1, acronym: "VER", fullName: "Max Verstappen", teamColorHex: "3671C6"),
            DriverInfo(driverNumber: 4, acronym: "NOR", fullName: "Lando Norris", teamColorHex: "FF8000")
        ]

        let buffer = TelemetryRingBuffer()
        // Car #4 is further ahead along loop on lap 2 than Car #1
        buffer.appendLocation(driverNumber: 4, timestamp: queryTime, position: SIMD3(200, 100, 0))
        buffer.appendLocation(driverNumber: 1, timestamp: queryTime, position: SIMD3(100, 0, 0))

        let laps: [OpenF1Lap] = [
            OpenF1Lap(driverNumber: 1, lapNumber: 1, dateStart: t0, lapDuration: 90.0, durationSector1: 28.0, durationSector2: 34.0, durationSector3: 28.0, segmentsSector1: [2049, 2051]),
            OpenF1Lap(driverNumber: 1, lapNumber: 2, dateStart: t0.addingTimeInterval(90), durationSector1: 28.5),
            OpenF1Lap(driverNumber: 4, lapNumber: 1, dateStart: t0, lapDuration: 89.5, durationSector1: 28.2, durationSector2: 33.5, durationSector3: 27.8, segmentsSector1: [2051, 2048, 2064]),
            OpenF1Lap(driverNumber: 4, lapNumber: 2, dateStart: t0.addingTimeInterval(89.5), durationSector1: 27.9)
        ]

        let stints: [OpenF1Stint] = [
            OpenF1Stint(driverNumber: 1, stintNumber: 1, lapStart: 1, lapEnd: 10, compound: "MEDIUM", tyreAgeAtStart: 0),
            OpenF1Stint(driverNumber: 4, stintNumber: 1, lapStart: 1, lapEnd: 10, compound: "SOFT", tyreAgeAtStart: 3)
        ]

        let raceControl: [OpenF1RaceControl] = [
            OpenF1RaceControl(date: t0.addingTimeInterval(10), lapNumber: 1, category: "Flag", flag: "GREEN", scope: "Track", message: "GREEN LIGHT - PIT EXIT OPEN"),
            OpenF1RaceControl(date: t0.addingTimeInterval(50), lapNumber: 1, category: "Flag", flag: "YELLOW", scope: "Sector", sector: 2, message: "YELLOW IN SECTOR 2"),
            OpenF1RaceControl(date: t0.addingTimeInterval(80), lapNumber: 1, category: "Flag", flag: "DOUBLE YELLOW", scope: "Sector", sector: 3, message: "DOUBLE YELLOW IN SECTOR 3"),
            OpenF1RaceControl(date: t0.addingTimeInterval(95), lapNumber: 2, category: "Drs", message: "DRS ENABLED") // Must NOT clear flags!
        ]

        let snapshot = TimingSnapshotBuilder.build(
            at: queryTime,
            drivers: drivers,
            laps: laps,
            stints: stints,
            pitStops: [],
            raceControl: raceControl,
            circuit: circuit,
            ringBuffer: buffer,
            totalLapsOverride: 44
        )

        #expect(snapshot.lapNumber == 2)
        #expect(snapshot.totalLaps == 44)
        // #4 leads #1
        #expect(snapshot.positions[0].driverNumber == 4)
        #expect(snapshot.positions[0].position == 1)
        #expect(snapshot.positions[0].gapToLeader == "LEADER")
        #expect(snapshot.positions[1].driverNumber == 1)
        #expect(snapshot.positions[1].position == 2)
        #expect(snapshot.intervals[1] ?? nil != nil)

        // Sector statuses: #4 S1 = 27.9 (overall best -> purple), #1 S1 = 28.5 (slower than PB 28.0 -> yellow)
        #expect(snapshot.sectorTimes[4]?.s1Status == .purple)
        #expect(snapshot.sectorTimes[1]?.s1Status == .yellow)
        // S2 fallback from lap 1: #4 S2 = 33.5 (purple), #1 S2 = 34.0 (PB -> green)
        #expect(snapshot.sectorTimes[4]?.s2Status == .purple)
        #expect(snapshot.sectorTimes[1]?.s2Status == .green)

        // Tires: #1 on Medium age 1 (lap 2 - lap 1 + 0), #4 on Soft age 4 (lap 2 - lap 1 + 3)
        #expect(snapshot.tireCompound[1]?.compound == .medium)
        #expect(snapshot.tireCompound[1]?.ageLaps == 1)
        #expect(snapshot.tireCompound[4]?.compound == .soft)
        #expect(snapshot.tireCompound[4]?.ageLaps == 4)

        // Lap 2 has no segments. Never carry over lap 1 colors.
        #expect(snapshot.miniSectors[4] == [[], [], []])

        // Global flag remains green while sector 2 = yellow and sector 3 = doubleYellow (DRS message didn't reset them)
        #expect(snapshot.flagStatus == .green)
        #expect(snapshot.sectorFlags[1] == .green)
        #expect(snapshot.sectorFlags[2] == .yellow)
        #expect(snapshot.sectorFlags[3] == .doubleYellow)
        #expect(snapshot.activeMessages.count == 4)
        #expect(snapshot.activeMessages.first?.message == "DRS ENABLED")
    }

    @Test("TimingSnapshotBuilder handles Red Flag, Safety Car, and sector clear transitions")
    func flagTransitions() {
        let t0 = OpenF1DateParser.parse("2025-07-27T13:00:00Z")!
        let rc: [OpenF1RaceControl] = [
            OpenF1RaceControl(date: t0.addingTimeInterval(5), category: "Flag", flag: "RED", scope: "Track", message: "RED FLAG"),
            OpenF1RaceControl(date: t0.addingTimeInterval(30), category: "Flag", flag: "CLEAR", scope: "Track", message: "TRACK CLEAR"),
            OpenF1RaceControl(date: t0.addingTimeInterval(40), category: "SafetyCar", message: "VIRTUAL SAFETY CAR DEPLOYED"),
            OpenF1RaceControl(date: t0.addingTimeInterval(60), category: "SafetyCar", message: "SAFETY CAR DEPLOYED"),
            OpenF1RaceControl(date: t0.addingTimeInterval(70), category: "Flag", flag: "YELLOW", scope: "Sector", sector: 1, message: "YELLOW IN SECTOR 1"),
            OpenF1RaceControl(date: t0.addingTimeInterval(80), category: "Flag", flag: "CLEAR", scope: "Sector", sector: 1, message: "CLEAR IN SECTOR 1")
        ]
        let buf = TelemetryRingBuffer()

        let atRed = TimingSnapshotBuilder.build(at: t0.addingTimeInterval(10), drivers: [], laps: [], stints: [], pitStops: [], raceControl: rc, circuit: nil, ringBuffer: buf)
        #expect(atRed.flagStatus == .red)

        let atVSC = TimingSnapshotBuilder.build(at: t0.addingTimeInterval(45), drivers: [], laps: [], stints: [], pitStops: [], raceControl: rc, circuit: nil, ringBuffer: buf)
        #expect(atVSC.flagStatus == .virtualSafetyCar)

        let atSC = TimingSnapshotBuilder.build(at: t0.addingTimeInterval(85), drivers: [], laps: [], stints: [], pitStops: [], raceControl: rc, circuit: nil, ringBuffer: buf)
        #expect(atSC.flagStatus == .safetyCar)
        #expect(atSC.sectorFlags[1] == .green)
    }

    @Test("LiveTelemetryStore loads demo, advances/loops replay, seeks, adjusts delay, and aligns to video")
    @MainActor
    func liveTelemetryStoreWorkflow() throws {
        let t0 = OpenF1DateParser.parse("2025-07-27T13:00:00Z")!
        let sample = BundledDemoSample(
            session: SessionSummary(
                sessionKey: 999901,
                meetingKey: 1,
                sessionName: "Demo Race",
                circuitKey: 7,
                circuitShortName: "Spa",
                countryName: "Belgium",
                location: "Spa",
                year: 2025,
                dateStart: t0,
                dateEnd: t0.addingTimeInterval(10),
                isDemo: true
            ),
            circuit: CircuitLayout(
                circuitKey: 7,
                name: "Spa",
                trackPoints: [SIMD3(0, 0, 0), SIMD3(100, 0, 0), SIMD3(100, 100, 0), SIMD3(0, 100, 0)]
            ),
            drivers: [
                DriverInfo(driverNumber: 1, acronym: "VER", fullName: "Max Verstappen", teamColorHex: "3671C6")
            ],
            locationSamples: [
                OpenF1Location(driverNumber: 1, date: t0, x: 0, y: 0, z: 0),
                OpenF1Location(driverNumber: 1, date: t0.addingTimeInterval(10), x: 100, y: 0, z: 0)
            ],
            carDataSamples: [
                OpenF1CarData(driverNumber: 1, date: t0, speed: 200, nGear: 5, throttle: 80, brake: 0, drs: 8),
                OpenF1CarData(driverNumber: 1, date: t0.addingTimeInterval(2), speed: 220, nGear: 6, throttle: 90, brake: 0, drs: 8),
                OpenF1CarData(driverNumber: 1, date: t0.addingTimeInterval(4), speed: 240, nGear: 6, throttle: 95, brake: 0, drs: 10),
                OpenF1CarData(driverNumber: 1, date: t0.addingTimeInterval(6), speed: 260, nGear: 7, throttle: 100, brake: 0, drs: 12),
                OpenF1CarData(driverNumber: 1, date: t0.addingTimeInterval(8), speed: 280, nGear: 7, throttle: 100, brake: 0, drs: 12),
                OpenF1CarData(driverNumber: 1, date: t0.addingTimeInterval(10), speed: 300, nGear: 8, throttle: 100, brake: 0, drs: 12)
            ],
            laps: [
                OpenF1Lap(driverNumber: 1, lapNumber: 1, dateStart: t0, durationSector1: 28.0)
            ],
            stints: [
                OpenF1Stint(driverNumber: 1, stintNumber: 1, lapStart: 1, compound: "SOFT", tyreAgeAtStart: 0)
            ],
            pitStops: [],
            raceControl: []
        )

        let data = try OpenF1DateParser.makeEncoder().encode(sample)
        let mockTransport = MockLiveTransport()
        let store = LiveTelemetryStore(liveTransport: mockTransport, loopsReplay: true)
        try store.loadBundledDemo(data: data)

        #expect(store.circuit?.name == "Spa")
        #expect(store.drivers.count == 1)
        #expect(store.syncClock.isPlaying == true)

        // Advance halfway
        store.advanceClock(by: 5.0)
        let midPos = store.interpolatedPosition(for: 1, at: store.effectiveTimestamp)!
        #expect(abs(midPos.x - 50.0) < 1e-2)
        #expect(store.latestFramesByDriver[1]?.speed == 250)

        // Loop past end (5 + 7 = 12 -> wraps to 2s)
        store.advanceClock(by: 7.0)
        #expect(abs(store.syncClock.currentPlaybackTime.timeIntervalSince(t0) - 2.0) < 1e-3)

        // Seek & align to video timestamp
        store.setDelayOffset(-3.0)
        store.alignToVideoTimestamp(t0.addingTimeInterval(4.0))
        #expect(abs(store.effectiveTimestamp.timeIntervalSince(t0) - 4.0) < 1e-3)

        // Select driver & play/pause
        store.selectDriver(1)
        #expect(store.selectedDriver?.acronym == "VER")
        store.togglePlayPause()
        #expect(store.syncClock.isPlaying == false)

        // Sync to broadcast snaps delay to -45.0s
        store.syncToBroadcast()
        #expect(store.syncClock.delayOffsetSeconds == -45.0)
    }
}

private final class MockLiveTransport: LiveTelemetryTransport, @unchecked Sendable {
    func connect(sessionKey: Int?, apiToken: String?) -> AsyncStream<LiveTelemetryPacket> {
        AsyncStream { continuation in
            continuation.yield(.status("Mock connected"))
            continuation.finish()
        }
    }

    func disconnect() {}
}
