import Foundation
import PitWallShared

/// Uses the same F1 TV sign-in as live timing. Keep authenticated responses in memory only.
actor F1Archive {
    typealias Token = @MainActor @Sendable () async -> String?
    private let token: Token
    private let network: URLSession
    private var paths: [Int: String] = [:]

    deinit { network.invalidateAndCancel() }

    init(token: @escaping Token) {
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 4
        network = URLSession(configuration: config, delegate: F1TimingConnection(), delegateQueue: nil)
    }

    enum Failure: LocalizedError {
        case signIn, missing(String), invalid(String)
        var errorDescription: String? {
            switch self {
            case .signIn: "Sign in to F1 TV in Race Hub to access the replay archive."
            case .missing(let feed): "F1 has no archived \(feed) for this session."
            case .invalid(let feed): "Could not read F1’s \(feed) data."
            }
        }
    }

    private func fetch(_ path: String, token: String, optional: Bool = false) async throws -> Data {
        guard !path.contains(".."), !path.hasPrefix("/") else { throw Failure.invalid("archive path") }
        let url = URL(string: "https://livetiming.formula1.com/static/")!.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await network.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if optional && [403, 404].contains(code) { return Data() }
        if code == 401 || code == 403 { throw Failure.signIn }
        if code == 404 { throw Failure.missing(url.lastPathComponent) }
        guard code == 200 else { throw F1TimingConnection.Failure.rejected(code) }
        return data
    }

    func calendar(year: Int) async throws -> [SessionSummary] {
        let current = Calendar(identifier: .gregorian).component(.year, from: Date())
        guard year <= current else { return [] }
        guard let token = await token() else { throw Failure.signIn }
        let data = try await fetch("\(year)/Index.json", token: token)
        let entries = try Self.parseCalendar(data, year: year, now: Date())
        for (session, path) in entries { paths[session.sessionKey] = path }
        return entries.map(\.0)
    }

    static func parseCalendar(_ data: Data, year: Int, now: Date) throws -> [(SessionSummary, String)] {
        typealias Object = F1LiveTiming.Object
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object,
              let meetings = root["Meetings"] as? [Object] else { throw Failure.invalid("calendar") }
        var rows: [(SessionSummary, String)] = []
        for meeting in meetings {
            for var info in meeting["Sessions"] as? [Object] ?? [] {
                guard let path = info["Path"] as? String, path.hasPrefix("\(year)/"), path.hasSuffix("/"),
                      info["Cancelled"] as? Bool != true, info["IsCancelled"] as? Bool != true,
                      info["Status"] as? String != "Cancelled" else { continue }
                info["Meeting"] = meeting
                let feed = F1LiveTiming()
                try feed.update("SessionInfo", info)
                guard let session = feed.session, session.dateEnd <= now, session.dateStart < session.dateEnd else { continue }
                rows.append((session, path))
            }
        }
        return rows.sorted { $0.0.dateStart > $1.0.dateStart }
    }

    func replay(_ session: SessionSummary) async throws -> sending F1ArchiveReplay {
        if paths[session.sessionKey] == nil { _ = try await calendar(year: session.year) }
        guard let path = paths[session.sessionKey] else { throw Failure.missing("session") }
        guard let token = await token() else { throw Failure.signIn }
        let feeds = ["DriverList", "TimingData", "TimingAppData", "SessionStatus", "RaceControlMessages",
                     "LapCount", "TrackStatus", "SessionData", "Heartbeat", "Position.z", "CarData.z"] + (session.isQualifying ? ["ExtrapolatedClock"] : [])
        let streams = try await withThrowingTaskGroup(of: (String, Data).self) { group in
            for topic in feeds {
                group.addTask {
                    let optional = ["ExtrapolatedClock", "Heartbeat", "SessionData", "TimingAppData", "RaceControlMessages", "LapCount", "TrackStatus"].contains(topic)
                    let data = try await self.fetch(path + topic + ".jsonStream", token: token, optional: optional)
                    return (topic, data)
                }
            }
            var result: [String: Data] = [:]
            for try await (key, value) in group { result[key] = value }
            return result
        }
        return try F1ArchiveReplay(session: session, streams: streams)
    }
}

/// Archive timestamps are relative to the start of the feed, often well before lights out.
struct F1Record: Sendable {
    let offset: Double
    let data: Data

    static func records(_ bytes: Data) -> [Self] {
        var result: [Self] = []
        for line in bytes.split(separator: 10) {
            let raw = line.starts(with: [239,187,191]) ? line.dropFirst(3) : line
            guard raw.count > 12 else { continue }
            let prefix = Array(raw.prefix(12))
            guard prefix[2] == 58, prefix[5] == 58, prefix[8] == 46 else { continue }
            func digits(_ i: Int) -> Int { Int(prefix[i]) * 10 + Int(prefix[i+1]) - 528 }
            let seconds = digits(0) * 3600 + digits(3) * 60 + digits(6)
            let ms = digits(9) * 10 + Int(prefix[11]) - 48
            let payload = raw.last == 13 ? raw.dropLast() : raw
            result.append(Self(offset: Double(seconds) + Double(ms) / 1000, data: Data(payload.dropFirst(12))))
        }
        return result
    }

    func object() throws -> F1LiveTiming.Object {
        try JSONSerialization.jsonObject(with: data) as? F1LiveTiming.Object ?? [:]
    }
}

/// Retain compressed packets and only expand the area surrounding playback.
struct F1SampleIndex: Sendable {
    let origin: Date
    let positions: [F1Record]
    let cars: [F1Record]

    func window(_ range: ClosedRange<Date>) async throws -> ([F1Location], [F1CarData]) {
        var locations: [F1Location] = []
        var telemetry: [F1CarData] = []
        let start = range.lowerBound.timeIntervalSince(origin) - 8
        let end = range.upperBound.timeIntervalSince(origin) + 8
        for (topic, records) in [("Position.z", positions), ("CarData.z", cars)] {
            for record in records where record.offset >= start && record.offset <= end {
                try Task.checkCancellation()
                try autoreleasepool {
                    let text = try JSONDecoder().decode(String.self, from: record.data)
                    let decoded = try F1LiveTiming.decodeSamples(topic, text)
                    locations.append(contentsOf: decoded.locations.filter { range.contains($0.date) })
                    telemetry.append(contentsOf: decoded.cars.filter { range.contains($0.date) })
                }
            }
        }
        return (locations, telemetry)
    }
}

/// Build graph inputs once off the UI thread. Restore a nearby timing keyframe
/// on a seek, then apply only changes up to the playhead.
final class F1ArchiveReplay {
    typealias Object = F1LiveTiming.Object
    private let board = F1LiveTiming()
    private let events: [(topic: String, record: F1Record)]
    private var checkpoints: [(date: Date, index: Int, state: Object)] = []
    private var cursor = 0
    private var lastTime = Date.distantPast
    private var crossings: [Int: [Date]] = [:]
    private var retired: [Int: Date] = [:]
    let samples: F1SampleIndex
    var drivers: [DriverInfo] { board.drivers }
    private(set) var laps: [F1Lap] = []
    private(set) var stints: [F1Stint] = []
    private(set) var pits: [F1Pit] = []
    private(set) var positions: [F1Position] = []
    private var decisions: [(date: Date, status: StewardStatus)] = []
    private(set) var control: [F1RaceControl] = []
    private(set) var start: Date
    let end: Date

    init(session: SessionSummary, streams: [String: Data]) throws {
        func rows(_ key: String) -> [F1Record] { F1Record.records(streams[key] ?? Data()) }
        // SessionData pairs the exact UTC start with the archive clock. Heartbeats
        // carry delivery latency, so only use them if the session marker is missing.
        var anchor: Date?
        for row in rows("SessionData") {
            let series = try row.object()["StatusSeries"]
            if let event = board.values(series).first(where: { $0["SessionStatus"] as? String == "Started" }),
               let text = event["Utc"] as? String, let utc = F1DateParser.parse(text) {
                anchor = utc - row.offset
                break
            }
        }
        if anchor == nil {
            let anchors = try rows("Heartbeat").compactMap { row -> Date? in
                guard let text = try row.object()["Utc"] as? String else { return nil }
                return F1DateParser.parse(text)?.addingTimeInterval(-row.offset)
            }.sorted()
            if !anchors.isEmpty { anchor = anchors[anchors.count / 2] }
        }
        guard let origin = anchor else { throw F1Archive.Failure.invalid("clock") }
        samples = F1SampleIndex(origin: origin, positions: rows("Position.z"), cars: rows("CarData.z"))
        guard !samples.positions.isEmpty, !samples.cars.isEmpty else { throw F1Archive.Failure.missing("telemetry") }
        start = session.dateStart
        end = max(session.dateEnd, origin + (samples.positions.last?.offset ?? 0))
        board.session = session
        for row in rows("DriverList") { try board.update("DriverList", row.object()) }
        guard !board.drivers.isEmpty else { throw F1Archive.Failure.missing("drivers") }
        for row in rows("RaceControlMessages") {
            for item in board.values(try row.object()["Messages"]) {
                guard let text = item["Message"] as? String else { continue }
                let date = (item["Utc"] as? String).flatMap(F1DateParser.parse) ?? origin + row.offset
                control.append(.init(date: date, lapNumber: item["Lap"] as? Int, category: item["Category"] as? String,
                                     flag: item["Flag"] as? String, scope: item["Scope"] as? String,
                                     sector: item["Sector"] as? Int, driverNumber: item["RacingNumber"] as? Int ?? (item["RacingNumber"] as? String).flatMap(Int.init),
                                     message: text))
            }
        }
        var started = false
        for row in rows("SessionStatus") {
            let status = try row.object()["Status"] as? String
            let date = origin + row.offset
            if status == "Started" {
                if !started { start = date; started = true }
                control.append(.init(date: date, category: "SessionStatus", flag: "GREEN", message: "SESSION STARTED"))
            } else if status == "Finished" {
                control.append(.init(date: date, category: "SessionStatus", flag: "CHEQUERED", message: "SESSION FINISHED"))
            }
        }
        control.sort { $0.date < $1.date }
        events = ["TimingData", "TimingAppData", "LapCount", "TrackStatus", "ExtrapolatedClock"].flatMap { topic in
            rows(topic).map { (topic, $0) }
        }.sorted { $0.1.offset < $1.1.offset }
        guard events.contains(where: { $0.topic == "TimingData" }) else { throw F1Archive.Failure.missing("timing") }
        var status = StewardStatus()
        for event in control {
            guard let text = event.message else { continue }
            status.apply(text, driver: event.driverNumber)
            if status != (decisions.last?.status ?? StewardStatus()) {
                decisions.append((event.date, status))
            }
        }
        try index(session)
    }

    private func index(_ session: SessionSummary) throws {
        let object = F1LiveTiming.object
        var pitIn: [Int: Date] = [:]
        var prior: [Int: Date] = [:]
        var completed: [Int: Int] = [:]
        var lastIndex: [Int: Int] = [:]
        var stintStart: [String: Int] = [:]
        var nextCheckpoint = Date.distantPast
        let race = session.sessionType == "Race"
        for (index, item) in events.enumerated() {
            try Task.checkCancellation()
            let date = samples.origin + item.record.offset
            if date >= nextCheckpoint {
                checkpoints.append((date, index, board.state))
                nextCheckpoint = date + 30
            }
            let patch = try item.record.object()
            try board.update(item.topic, patch)
            for (key, raw) in object(patch["Lines"]) {
                guard let driver = Int(key) else { continue }
                let line = object(raw)
                if item.topic == "TimingAppData" {
                    for id in object(line["Stints"]).keys {
                        let k = key + "/" + id
                        if stintStart[k] == nil { stintStart[k] = (completed[driver] ?? 0) + 1 }
                    }
                    continue
                }
                if let p = (line["Position"] as? String).flatMap(Int.init) ?? line["Line"] as? Int, p > 0 {
                    positions.append(.init(date: date, driverNumber: driver, position: p))
                }
                if line["Retired"] as? Bool == true { retired[driver] = date }
                guard date >= start - 1 else { continue }
                if line["InPit"] as? Bool == true { pitIn[driver] = date }
                if line["InPit"] as? Bool == false || line["PitOut"] as? Bool == true {
                    if let entry = pitIn.removeValue(forKey: driver) {
                        pits.append(.init(driverNumber: driver, date: entry, lapNumber: completed[driver],
                                          pitDuration: date.timeIntervalSince(entry)))
                    }
                    if !race { prior[driver] = date }
                }
                if let n = line["NumberOfLaps"] as? Int, n > (completed[driver] ?? 0) {
                    let outLap = line["PitOut"] as? Bool == true
                    let measured = board.seconds(line["LastLapTime"])
                    let from = prior[driver] ?? (race ? start : date - (measured ?? 0))
                    let elapsed = date.timeIntervalSince(from)
                    laps.append(.init(sessionKey: session.sessionKey, driverNumber: driver, lapNumber: n,
                                      dateStart: from, lapDuration: measured ?? (elapsed > 10 ? elapsed : nil),
                                      isPitOutLap: outLap))
                    lastIndex[driver] = laps.count - 1
                    completed[driver] = n
                    prior[driver] = date
                    if !outLap { crossings[driver, default: []].append(date) }
                } else if let duration = board.seconds(line["LastLapTime"]), let i = lastIndex[driver],
                          let last = prior[driver], abs(date.timeIntervalSince(last)) < 3 {
                    let lap = laps[i]
                    laps[i] = .init(sessionKey: session.sessionKey, driverNumber: driver, lapNumber: lap.lapNumber,
                                    dateStart: lap.dateStart, lapDuration: duration, isPitOutLap: lap.isPitOutLap)
                }
            }
        }
        let tyreLines = object(object(board.state["TimingAppData"])["Lines"])
        for (key, raw) in tyreLines {
            guard let number = Int(key) else { continue }
            let list = board.values(object(raw)["Stints"])
            for (i, stint) in list.enumerated() {
                let first = stintStart[key + "/\(i)"] ?? 1
                let next = stintStart[key + "/\(i + 1)"]
                stints.append(.init(driverNumber: number, stintNumber: i + 1, lapStart: first,
                                    lapEnd: next.map { max(first, $0 - 1) } ?? completed[number],
                                    compound: stint["Compound"] as? String, tyreAgeAtStart: stint["StartLaps"] as? Int))
            }
        }
        board.state = [:]
    }

    func snapshot(at date: Date, base: TimingSnapshot, period: QualifyingPeriod?) -> TimingSnapshot {
        if date < lastTime || date.timeIntervalSince(lastTime) > 30 {
            let checkpoint = checkpoints.last { $0.date <= date }
            board.state = checkpoint?.state ?? [:]
            cursor = checkpoint?.index ?? 0
        }
        while cursor < events.count {
            let event = events[cursor]
            guard samples.origin + event.record.offset <= date else { break }
            // Records were decoded and validated during indexing.
            if let patch = try? event.record.object() { try? board.update(event.topic, patch) }
            cursor += 1
        }
        lastTime = date
        let direct = board.makeSnapshot(at: date)
        let flag = control.last { $0.date <= date && $0.flag == "CHEQUERED" }?.date
        let finish = period == nil ? flag : period?.finish
        var intervals: [Int: TimeInterval?] = [:]
        let entries = direct.positions.map { row in
            let number = row.driverNumber
            let out = retired[number].map { $0 <= date } ?? false
            let participant = period?.participants?.contains(number) ?? true
            let crossed = finish.map { zero in
                zero <= date && crossings[number]?.contains(where: { $0 >= zero && $0 <= date }) == true
            } ?? false
            if row.position != 1 { intervals[number] = Double(row.intervalText) }
            return DriverTimingEntry(driverNumber: number, position: row.position,
                                     gapToLeader: participant ? row.gapToLeader : "—",
                                     intervalText: row.position == 1 ? "—" : row.intervalText, lastLapTime: row.lastLapTime,
                                     bestLapTime: participant ? row.bestLapTime : nil, isInPit: row.isInPit && participant,
                                     isRetired: out, isFinished: !out && participant && (crossed || row.isFinished),
                                     pitStops: row.pitStops)
        }
        // Hold zero between segments even if the feed has loaded the next clock.
        var clock = direct.qualifyingClock
        if let finish = period?.finish {
            if date >= finish { clock = .stopped(seconds: 0) }
            else if clock == nil { clock = .running(until: finish) }
        }
        return TimingSnapshot(qualifyingClock: clock, qualifyingPhase: period?.name, qualifyingParticipants: period?.participants,
                              timestamp: date, lapNumber: direct.lapNumber > 0 ? direct.lapNumber : base.lapNumber,
                              totalLaps: direct.totalLaps > 0 ? direct.totalLaps : base.totalLaps,
                              positions: entries, intervals: intervals, sectorTimes: base.sectorTimes,
                              tireCompound: direct.tireCompound, miniSectors: direct.miniSectors,
                              flagStatus: base.flagStatus == .chequered || board.state["TrackStatus"] == nil
                                ? base.flagStatus : direct.flagStatus,
                              sectorFlags: base.sectorFlags, activeMessages: base.activeMessages,
                              stewards: decisions.last { $0.date <= date }?.status ?? .init())
    }
}
