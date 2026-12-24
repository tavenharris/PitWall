import Foundation
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("Direct F1 timing")
@MainActor struct F1LiveTimingTests {
    let now = F1DateParser.parse("2026-11-21T04:01:00Z")!
    let initial = """
    {"type":3,"invocationId":"1","result":{
      "SessionInfo":{"Key":11416,"Name":"Qualifying","Type":"Qualifying","StartDate":"2026-11-20T20:00:00",
        "EndDate":"2026-11-20T21:00:00","GmtOffset":"-08:00:00",
        "Meeting":{"Key":1300,"Location":"Las Vegas","Circuit":{"Key":152,"ShortName":"Las Vegas"}}},
      "SessionStatus":{"Status":"Started"},
      "DriverList":{"3":{"Tla":"VER","FullName":"Max Verstappen"},"1":{"Tla":"NOR"}},
      "TimingData":{"SessionPart":1,"Lines":{"3":{"Position":"1","BestLapTime":{"Value":"1:34.151"},
         "Sectors":[{"Segments":[{"Status":2049},{"Status":0}]}]},"1":{"Position":"2"}}},
      "TimingAppData":{"Lines":{"3":{"Stints":[{"Compound":"SOFT","TotalLaps":3}]}}},
      "CarData.z":"HYoxCoAwEAT/snWEvRhFrxV/oI1iIRJQkBRqF/J3o1NMMUxEH57r8Dd0jhifDQpLWxcihZWBTilKTjDo1itfEeWnbl9D8OcfCBUhaWChJRvzLdkO2lYGFZQps6QX",
      "Position.z":"FcWhDoAgFAXQf7kZtvfQGV63GwiKMxgIBMAJjfHvYjmnYcsl1JAT5GywIfpS7/hAYMgsmlkbtjQLsRA5KKypvsEXSMP0s0OYSeEYm7EbU+/96h8="
    }}
    """

    @Test func telemetryAndSession() throws {
        let feed = F1LiveTiming()
        try feed.receive(Data(initial.utf8), now: now)
        let session = try feed.activeSession(now: now)
        #expect(session.dateStart == now - 60)
        #expect(session.sessionKey == 11416)
        #expect(feed.drivers.count == 2)
        let frame = try #require(feed.buffer.frame(for: 3, at: now))
        #expect(frame.speed == 308)
        #expect(frame.gear == 8)
        #expect(frame.position == SIMD3<Float>(110, 120, 10))
        #expect(feed.snapshot(at: now - 1).positions.isEmpty)
        let snapshot = feed.snapshot(at: now)
        #expect(snapshot.positions.first?.driverNumber == 3)
        let best = try #require(snapshot.positions.first?.bestLapTime)
        #expect(abs(best - 94.151) < 0.0001)
        #expect(snapshot.tireCompound[3]?.compound == .soft)
    }

    @Test func qualifyingCountdown() throws {
        let feed = F1LiveTiming()
        try feed.receive(Data(initial.utf8), now: now)
        try feed.update("ExtrapolatedClock", ["Utc": "2026-11-21T04:01:00Z",
                                             "Remaining": "00:12:00", "Extrapolating": true])
        let clock = try #require(feed.snapshot(at: now).qualifyingClock)
        #expect(clock.secondsLeft(at: now + 15) == 705)
        #expect(clock.secondsLeft(at: now + 721) == 0)
        #expect(clock.secondsLeft(at: now + 5) == 715)
        try feed.update("ExtrapolatedClock", ["Remaining": "00:10:47", "Extrapolating": false])
        #expect(feed.snapshot(at: now).qualifyingClock?.secondsLeft(at: now + 300) == 647)
        try feed.update("SessionStatus", ["Status": "Finished"])
        #expect(feed.snapshot(at: now).qualifyingClock?.secondsLeft(at: now) == 0)
    }

    @Test func timingBadges() throws {
        let feed = F1LiveTiming()
        try feed.receive(Data(initial.utf8), now: now)
        #expect(feed.snapshot(at: now).fastestLapDriver == 3)
        try feed.update("TimingData", ["Lines": ["1": ["BestLapTime": ["Value": "1:33.200"]]]])
        try feed.update("RaceControlMessages", ["Messages": [
            ["Message": "CAR 3 UNDER INVESTIGATION"],
            ["Message": "CAR 1 NOTED - TRACK LIMITS"]
        ] + Array(repeating: ["Message": "TRACK CLEAR"], count: 22)])
        let board = feed.snapshot(at: now)
        #expect(board.fastestLapDriver == 1)
        #expect(board.stewards.investigations == [3])
        try feed.update("RaceControlMessages", ["Messages": ["24": ["Message": "CAR 3 - NO FURTHER ACTION"]]])
        try feed.update("TimingData", ["Lines": ["1": ["KnockedOut": true]]])
        #expect(feed.snapshot(at: now).stewards == StewardStatus())
        #expect(feed.snapshot(at: now).fastestLapDriver == 3)
    }

    @Test func delayedChanges() throws {
        let feed = F1LiveTiming()
        try feed.receive(Data(initial.utf8), now: now)
        _ = feed.snapshot(at: now)
        let update = """
        {"type":1,"target":"feed","arguments":["TimingData",{"SessionPart":2,"Lines":{
           "3":{"Sectors":{"0":{"Segments":{"1":{"Status":2051}}}}},"1":{"KnockedOut":true}
        }},"2026-11-21T04:26:00Z"]}
        """
        try feed.receive(Data(update.utf8))
        #expect(feed.snapshot(at: now + 1499).qualifyingPhase == "Q1")
        let snapshot = feed.snapshot(at: now + 1500)
        #expect(snapshot.qualifyingPhase == "Q2")
        #expect(snapshot.qualifyingParticipants == [3])
        #expect(snapshot.miniSectors[3]?.first == [.green, .purple])
    }

    @Test func raceUpdates() throws {
        let feed = F1LiveTiming()
        let race = initial.replacingOccurrences(of: "Qualifying", with: "Race")
        try feed.receive(Data(race.utf8), now: now)
        let session = try feed.activeSession(now: now)
        #expect(RaceGraphKind.available(for: session, isLive: true) == [.telemetry])
        let packet = """
        {"type":1,"target":"feed","arguments":["TimingData",{"Lines":{
           "3":{"Position":"2","GapToLeader":"+1.401","IntervalToPositionAhead":{"Value":"+1.401"}},"1":{"Position":"1"}
        }},"2026-11-21T04:01:01Z"]}
        """
        try feed.receive(Data(packet.utf8))
        let snapshot = feed.snapshot(at: now + 2)
        #expect(snapshot.qualifyingPhase == nil)
        #expect(snapshot.positions.first?.driverNumber == 1)
        #expect(snapshot.positions.last?.gapToLeader == "+1.401")
        #expect(snapshot.positions.last?.intervalText == "+1.401")
    }

    @Test func rejectsClosedOrStaleSessions() throws {
        let feed = F1LiveTiming()
        try feed.receive(Data(initial.utf8), now: now)
        #expect(throws: F1TimingConnection.Failure.self) { try feed.activeSession(now: now + 86400) }
        try feed.receive(Data(#"{"type":1,"target":"feed","arguments":["SessionStatus",{"Status":"Ends"}]}"#.utf8))
        #expect(throws: F1TimingConnection.Failure.self) { try feed.activeSession(now: now) }
        #expect(throws: F1TimingConnection.Failure.self) { try feed.receive(Data(#"{"type":7}"#.utf8)) }
    }
}
