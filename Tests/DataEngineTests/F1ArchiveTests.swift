import Foundation
import Testing
import PitWallShared
@testable import PitWallDataEngine

@Suite("F1 historical timing")
struct F1ArchiveTests {
    private let start = F1DateParser.parse("2026-11-21T04:00:00Z")!

    @Test func calendarUsesLocalDatesAndOmitsUnfinishedSessions() throws {
        let data = Data("""
        {"Meetings":[{"Key":1300,"Location":"Las Vegas","Circuit":{"Key":152,"ShortName":"Las Vegas"},
         "Sessions":[{"Name":"Qualifying","Key":11416,"Type":"Qualifying","StartDate":"2026-11-20T20:00:00",
         "EndDate":"2026-11-20T21:00:00","GmtOffset":"-08:00:00","Path":"2026/Vegas/Q/"},
         {"Name":"Race","Key":11420,"Type":"Race","StartDate":"2026-11-21T20:00:00",
         "EndDate":"2026-11-21T22:00:00","GmtOffset":"-08:00:00","Path":"2026/Vegas/R/"}]}]}
        """.utf8)
        let entries = try F1Archive.parseCalendar(data, year: 2026, now: start + 3600)
        #expect(entries.count == 1)
        #expect(entries.first?.0.dateStart == start)
        #expect(entries.first?.0.sessionKey == 11416)
        #expect(entries.first?.1 == "2026/Vegas/Q/")
    }

    @Test func replayUsesStartMarkerAndRestoresEarlierTimingOnSeek() throws {
        let session = SessionSummary(sessionKey: 1, meetingKey: 1, sessionName: "Race", circuitKey: 1,
                                     circuitShortName: "Test", countryName: "", location: "", year: 2026,
                                     dateStart: start, dateEnd: start + 7200)
        func stream(_ lines: String...) -> Data {
            Data(("\u{feff}" + lines.joined(separator: "\r\n") + "\r\n").utf8)
        }
        let replay = try F1ArchiveReplay(session: session, streams: [
            "SessionData": stream(#"00:12:29.508{"StatusSeries":{"2":{"Utc":"2026-11-21T04:00:00.092Z","SessionStatus":"Started"}}}"#),
            "Heartbeat": stream(#"00:12:29.508{"Utc":"2026-11-21T04:00:02.092Z"}"#),
            "SessionStatus": stream(#"00:12:29.508{"Status":"Started"}"#),
            "DriverList": stream(#"00:00:01.000{"3":{"Tla":"VER"},"1":{"Tla":"NOR"}}"#),
            "RaceControlMessages": stream(
                #"00:12:49.508{"Messages":[{"Message":"INCIDENT INVOLVING CARS 3 (VER) AND 1 (NOR) UNDER INVESTIGATION"}]}"#,
                #"00:13:39.508{"Messages":{"1":{"Message":"5 SECOND TIME PENALTY FOR CAR 1 (NOR) - COLLISION WITH CAR 3 (VER)"}}}"#,
                #"00:15:39.508{"Messages":{"2":{"Message":"TIME PENALTY SERVED","RacingNumber":1}}}"#),
            "TimingData": stream(
                #"00:12:29.508{"Lines":{"3":{"Position":"1"},"1":{"Position":"2","GapToLeader":"+0.130","IntervalToPositionAhead":{"Value":"+0.130"}}}}"#,
                #"00:13:59.508{"Lines":{"3":{"NumberOfLaps":1,"LastLapTime":{"Value":"1:30.000"}}}}"#,
                #"00:14:01.508{"Lines":{"1":{"Retired":true,"GapToLeader":"+1.234","IntervalToPositionAhead":{"Value":"+1.234"}}}}"#,
                #"00:15:59.508{"Lines":{"3":{"Position":"2"},"1":{"Position":"1"}}}"#),
            "Position.z": stream(#"00:12:29.508"placeholder""#),
            "CarData.z": stream(#"00:12:29.508"placeholder""#)
        ])
        #expect(abs(replay.start.timeIntervalSince(start) - 0.092) < 0.001)
        #expect(replay.laps.first?.lapDuration == 90)
        func board(_ seconds: Double) -> TimingSnapshot {
            replay.snapshot(at: start + seconds, base: .empty, period: nil)
        }
        #expect(board(10).positions.last?.gapToLeader == "+0.130")
        #expect(board(40).stewards.investigations == [1, 3])
        #expect(board(100).stewards.penalties == [1])
        #expect(board(100).stewards.investigations.isEmpty)
        #expect(board(230).stewards.penalties.isEmpty)
        #expect(board(40).stewards.investigations == [1, 3])
        #expect(board(10).stewards == StewardStatus())
        #expect(board(100).positions.last?.gapToLeader == "+1.234")
        #expect(board(100).positions.last?.intervalText == "+1.234")
        #expect(board(100).positions.last?.isRetired == true)
        #expect(board(10).positions.last?.intervalText == "+0.130")
        #expect(board(10).positions.last?.isRetired == false)
        #expect(board(230).positions.first?.driverNumber == 1)
        #expect(board(10).positions.first?.driverNumber == 3)
        #expect(board(10).positions.last?.gapToLeader == "+0.130")
    }

    @MainActor @Test func noSignInDoesNotSwitchProviders() async {
        let store = LiveTelemetryStore()
        await store.refreshSessions(year: 2025)
        #expect(store.availableSessions.isEmpty)
        #expect(store.errorMessage?.contains("Sign in to F1 TV") == true)
    }
}
