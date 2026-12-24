import Compression
import Foundation
import PitWallShared

/// F1 publishes an initial keyframe followed by sparse changes, including
/// numeric keys that patch individual array elements (sectors, stints, etc.).
final class F1LiveTiming {
    typealias Object = [String: Any]
    var state: Object = [:]
    private var history: [TimingSnapshot] = []
    private var dirty = true
    private var stewards = StewardStatus()
    private(set) var subscribedAt: Date?
    var drivers: [DriverInfo] = []
    var session: SessionSummary?
    private(set) var receivedAt = Date.distantPast
    private(set) var lastStatus = ""
    let buffer = TelemetryRingBuffer(maxRetentionSeconds: 120)

    static func object(_ value: Any?) -> Object {
        if let dict = value as? Object { return dict }
        if let array = value as? [Any] {
            return Dictionary(uniqueKeysWithValues: array.enumerated().map { (String($0.offset), $0.element) })
        }
        return [:]
    }

    func values(_ value: Any?) -> [Object] {
        Self.object(value).compactMap { key, item -> (Int, Object)? in
            guard let index = Int(key) else { return nil }
            return (index, Self.object(item))
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private func merge(_ previous: Any?, _ patch: Any) -> Any {
        guard let dict = patch as? Object else { return patch }
        var result = Self.object(previous)
        for (key, value) in dict { result[key] = merge(result[key], value) }
        return result
    }

    private func int(_ value: Any?) -> Int? {
        value as? Int ?? (value as? String).flatMap(Int.init)
    }

    func seconds(_ value: Any?) -> Double? {
        guard let text = (value as? String) ?? (Self.object(value)["Value"] as? String) else { return nil }
        let parts = text.split(separator: ":")
        guard let last = parts.last, let s = Double(last) else { return nil }
        return parts.count == 2 ? Double(parts[0]).map { (60000 * $0 + s * 1000).rounded() / 1000 } : s
    }

    private func loadSessionInfo() {
        let info = Self.object(state["SessionInfo"])
        let meeting = Self.object(info["Meeting"])
        let circuit = Self.object(meeting["Circuit"])
        let zone = info["GmtOffset"] as? String ?? "00:00:00"
        let offset = (zone.hasPrefix("-") ? "-" : "+") + zone.trimmingCharacters(in: CharacterSet(charactersIn: "+-")).prefix(5)
        func date(_ key: String) -> Date? {
            guard let text = info[key] as? String else { return nil }
            return F1DateParser.parse(text.hasSuffix("Z") ? text : text + offset)
        }
        guard let key = int(info["Key"]), let circuitKey = int(circuit["Key"]),
              let start = date("StartDate"), let end = date("EndDate"),
              let name = info["Name"] as? String else { return }
        session = SessionSummary(sessionKey: key, meetingKey: int(meeting["Key"]) ?? 0,
                                 sessionName: name, sessionType: info["Type"] as? String ?? name,
                                 circuitKey: circuitKey, circuitShortName: circuit["ShortName"] as? String ?? "",
                                 countryName: Self.object(meeting["Country"])["Name"] as? String ?? "",
                                 location: meeting["Location"] as? String ?? "",
                                 year: Calendar(identifier: .gregorian).component(.year, from: start),
                                 dateStart: start, dateEnd: end)
    }

    func activeSession(now: Date = Date()) throws -> SessionSummary {
        guard let session, now >= session.dateStart - 1800, now <= session.dateEnd + 10800,
              !["Ends", "Finalised", "Inactive", "Finished"].contains(lastStatus),
              !drivers.isEmpty else { throw F1TimingConnection.Failure.unavailable }
        return session
    }

    func receive(_ data: Data, now: Date = Date()) throws {
        let envelope = Self.object(try JSONSerialization.jsonObject(with: data))
        guard envelope["error"] == nil else { throw F1TimingConnection.Failure.invalid }
        switch int(envelope["type"]) {
        case 3:
            let initial = Self.object(envelope["result"])
            guard !initial.isEmpty else { throw F1TimingConnection.Failure.unavailable }
            for (topic, value) in initial { try update(topic, value) }
            subscribedAt = now
            receivedAt = now
        case 1:
            guard (envelope["target"] as? String)?.lowercased() == "feed",
                  let args = envelope["arguments"] as? [Any], args.count >= 2,
                  let topic = args.first as? String else { return }
            try update(topic, args[1])
            receivedAt = (args.count > 2 ? args[2] as? String : nil).flatMap(F1DateParser.parse) ?? now
        case 7: throw F1TimingConnection.Failure.disconnected
        default: break
        }
    }

    func update(_ topic: String, _ value: Any) throws {
        if topic == "Position.z" || topic == "CarData.z" {
            try telemetry(topic, value)
            return
        }
        guard F1TimingConnection.topics.contains(topic) else { return }
        state[topic] = merge(state[topic], value)
        dirty = true
        switch topic {
        case "RaceControlMessages":
            // Rebuild on message changes so sparse corrections replace earlier decisions.
            stewards = StewardStatus()
            for row in values(Self.object(state[topic])["Messages"]) {
                if let text = row["Message"] as? String {
                    stewards.apply(text, driver: int(row["RacingNumber"]))
                }
            }
        case "SessionInfo":
            let previous = session?.sessionKey
            loadSessionInfo()
            if let previous, session?.sessionKey != previous { throw F1TimingConnection.Failure.disconnected }
        case "SessionStatus":
            lastStatus = Self.object(state[topic])["Status"] as? String ?? ""
        case "DriverList":
            drivers = Self.object(state[topic]).compactMap { key, item in
                let row = Self.object(item)
                guard let number = Int(key), let name = row["Tla"] as? String else { return nil }
                return DriverInfo(driverNumber: number, acronym: name, fullName: row["FullName"] as? String ?? name,
                                  teamName: row["TeamName"] as? String ?? "",
                                  teamColorHex: row["TeamColour"] as? String ?? "",
                                  headshotURL: (row["HeadshotUrl"] as? String).flatMap(URL.init(string:)))
            }.sorted { $0.driverNumber < $1.driverNumber }
        default: break
        }
    }

    private func telemetry(_ topic: String, _ value: Any) throws {
        let samples = try Self.decodeSamples(topic, value)
        if !samples.locations.isEmpty { buffer.appendLocations(samples.locations) }
        if !samples.cars.isEmpty { buffer.appendCarData(samples.cars) }
    }

    static func decodeSamples(_ topic: String, _ value: Any) throws -> (locations: [F1Location], cars: [F1CarData]) {
        var locations: [F1Location] = []
        var cars: [F1CarData] = []
        guard let text = value as? String, !text.isEmpty else { return ([], []) }
        guard let bytes = Data(base64Encoded: text), !bytes.isEmpty else { throw F1TimingConnection.Failure.invalid }
        var capacity = max(4096, bytes.count * 6)
        var decoded = Data()
        while capacity <= 16 * 1024 * 1024 {
            decoded = Data(count: capacity)
            let size = decoded.withUnsafeMutableBytes { dest in
                bytes.withUnsafeBytes { source in
                    compression_decode_buffer(dest.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                              source.bindMemory(to: UInt8.self).baseAddress!, bytes.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard size > 0 else { throw F1TimingConnection.Failure.invalid }
            if size < capacity { decoded.count = size; break }
            capacity *= 2
        }
        let root = Self.object(try JSONSerialization.jsonObject(with: decoded))
        let positions = topic == "Position.z"
        func int(_ value: Any?) -> Int? { value as? Int }
        for entry in root[positions ? "Position" : "Entries"] as? [Object] ?? [] {
            guard let utc = entry[positions ? "Timestamp" : "Utc"] as? String,
                  let date = F1DateParser.parse(utc) else { continue }
            for (key, sample) in Self.object(entry[positions ? "Entries" : "Cars"]) {
                guard let number = Int(key) else { continue }
                let row = Self.object(sample)
                if positions {
                    guard let x = int(row["X"]), let y = int(row["Y"]) else { continue }
                    locations.append(F1Location(driverNumber: number, date: date,
                                                      x: Double(x), y: Double(y), z: Double(int(row["Z"]) ?? 0)))
                } else {
                    let c = Self.object(row["Channels"])
                    guard let speed = int(c["2"]) else { continue }
                    cars.append(F1CarData(driverNumber: number, date: date, speed: speed,
                                              rpm: int(c["0"]) ?? 0, nGear: int(c["3"]) ?? 0,
                                              throttle: min(100, int(c["4"]) ?? 0),
                                              brake: min(100, int(c["5"]) ?? 0), drs: int(c["45"]) ?? 0))
                }
            }
        }
        return (locations, cars)
    }

    func snapshot(at timestamp: Date) -> TimingSnapshot {
        if dirty {
            dirty = false
            history.append(makeSnapshot(at: max(history.last?.timestamp ?? .distantPast, receivedAt)))
            while history.count > 1 && history[1].timestamp < receivedAt - 100 { history.removeFirst() }
        }
        return history.last { $0.timestamp <= timestamp } ?? .empty
    }

    private var qualifyingClock: QualifyingClock? {
        if ["Finished", "Ends", "Finalised"].contains(lastStatus) { return .stopped(seconds: 0) }
        let clock = Self.object(state["ExtrapolatedClock"])
        guard let raw = clock["Remaining"] as? String else { return nil }
        let fields = raw.split(separator: ":")
        guard fields.count == 3, let hours = Int(fields[0]), (0...23).contains(hours),
              let minutes = Int(fields[1]), (0..<60).contains(minutes),
              let seconds = Double(fields[2]), (0..<60).contains(seconds) else { return nil }
        let remaining = Double(hours * 3600 + minutes * 60) + seconds
        if clock["Extrapolating"] as? Bool == false { return .stopped(seconds: Int(ceil(remaining))) }
        guard let utc = clock["Utc"] as? String, let anchor = F1DateParser.parse(utc) else { return nil }
        return .running(until: anchor + remaining)
    }

    func makeSnapshot(at timestamp: Date) -> TimingSnapshot {
        let timing = Self.object(state["TimingData"])
        let lines = Self.object(timing["Lines"])
        let tyres = Self.object(Self.object(state["TimingAppData"])["Lines"])
        let count = Self.object(state["LapCount"])
        let qualifying = session?.isQualifying == true
        let part = int(timing["SessionPart"]) ?? 1
        let phase = (session?.sessionName.contains("Sprint") == true ? "SQ" : "Q") + String(part)
        var entries: [DriverTimingEntry] = []
        var tires: [Int: TireInfo] = [:]
        var minis: [Int: [[MiniSectorStatus]]] = [:]
        var active = Set<Int>()
        for driver in drivers {
            let number = driver.driverNumber
            let row = Self.object(lines[String(number)])
            let position = int(row["Position"]) ?? int(row["Line"]) ?? 0
            let knockedOut = row["KnockedOut"] as? Bool == true
            if !knockedOut { active.insert(number) }
            let best = seconds(row["BestLapTime"])
            let stats = Self.object(Self.object(row["Stats"])[String(part - 1)])
            let gap = qualifying ? (stats["TimeDiffToFastest"] as? String ?? "") : (row["GapToLeader"] as? String ?? "")
            let interval = Self.object(row["IntervalToPositionAhead"])["Value"] as? String ?? ""
            let lead = qualifying ? (best.map { TimingFormatter.formatLapTime($0) } ?? "—") : "LEADER"
            entries.append(DriverTimingEntry(
                driverNumber: number, position: position > 0 ? position : drivers.count + 1,
                gapToLeader: position == 1 ? lead : (gap.isEmpty ? "—" : gap),
                intervalText: interval.isEmpty ? "—" : interval, lastLapTime: seconds(row["LastLapTime"]),
                bestLapTime: best, isInPit: row["InPit"] as? Bool == true,
                isRetired: row["Retired"] as? Bool == true, isFinished: row["ChequeredFlag"] as? Bool == true,
                pitStops: int(row["NumberOfPitStops"]) ?? 0))
            minis[number] = (0..<3).map { index in
                let sector = Self.object(Self.object(row["Sectors"])[String(index)])
                return values(sector["Segments"]).map { MiniSectorStatus.from(segmentCode: int($0["Status"])) }
            }
            let stints = values(Self.object(tyres[String(number)])["Stints"])
            if let stint = stints.last {
                tires[number] = TireInfo(compound: .from(compound: stint["Compound"] as? String),
                                         ageLaps: int(stint["TotalLaps"]) ?? 0, stintNumber: stints.count)
            }
        }
        let messages = values(Self.object(state["RaceControlMessages"])["Messages"]).suffix(20).reversed().compactMap { row -> RaceControlMessage? in
            guard let text = row["Message"] as? String, let utc = row["Utc"] as? String,
                  let date = F1DateParser.parse(utc) else { return nil }
            let category = row["Category"] as? String ?? "Other"
            let flag = row["Flag"] as? String
            return RaceControlMessage(id: utc + text, date: date, lapNumber: int(row["Lap"]), category: category,
                                      flag: flag.map { .from(flag: $0, category: category, message: text) },
                                      scope: row["Scope"] as? String, sector: int(row["Sector"]),
                                      driverNumber: int(row["RacingNumber"]), message: text)
        }
        let flags: [Int: TrackFlagStatus] = [2: .yellow, 4: .safetyCar, 5: .red, 6: .virtualSafetyCar, 7: .virtualSafetyCar]
        let status = int(Self.object(state["TrackStatus"])["Status"]) ?? 1
        return TimingSnapshot(qualifyingClock: qualifying ? qualifyingClock : nil,
                              qualifyingPhase: qualifying ? phase : nil, qualifyingParticipants: qualifying ? active : nil,
                              timestamp: timestamp, lapNumber: int(count["CurrentLap"]) ?? 0,
                              totalLaps: int(count["TotalLaps"]) ?? 0, positions: entries.sorted { $0.position < $1.position },
                              tireCompound: tires, miniSectors: minis,
                              flagStatus: lastStatus == "Finished" ? .chequered : flags[status] ?? .green,
                              activeMessages: messages, stewards: stewards)
    }
}

extension StewardStatus {
    mutating func apply(_ message: String, driver: Int?) {
        let text = message.uppercased()
        let cleared = ["NO FURTHER ACTION", "NO ACTION", "NO INVESTIGATION", "NO PENALTY",
                       "WARNING", "REPRIMAND"].contains { text.contains($0) }
        let penalty = text.contains("PENALTY") || text.contains("DRIVE THROUGH") || text.contains("DRIVE-THROUGH")
        let investigating = text.contains("UNDER INVESTIGATION") || text.contains("WILL BE INVESTIGATED")
        guard cleared || penalty || investigating else { return }

        // FIA often omits RacingNumber and lists both cars in the incident description.
        var numbers = Set<Int>()
        for match in text.matches(of: /\bCARS?\s+#?([0-9]{1,2})\b/) {
            if let number = Int(match.1) { numbers.insert(number) }
        }
        for match in text.matches(of: /\bCARS?\s+#?[0-9]+(?:\s*\([A-Z]+\))?\s*(?:AND|&|,)\s*#?([0-9]{1,2})\b/) {
            if let number = Int(match.1) { numbers.insert(number) }
        }
        if let driver { numbers.insert(driver) }

        if cleared {
            investigations.subtract(numbers)
        } else if investigating {
            investigations.formUnion(numbers)
        } else if penalty && !text.contains("POTENTIAL") && !text.contains("POSSIBLE") {
            // A collision notice can name the other car after the penalised driver.
            let recipient = text.firstMatch(of: /\bFOR CAR\s+#?([0-9]{1,2})\b/).flatMap { Int($0.1) }
                ?? driver ?? (numbers.count == 1 ? numbers.first : nil)
            guard let recipient else { return }
            if ["SERVED", "RESCINDED", "CANCELLED", "WITHDRAWN", "OVERTURNED"].contains(where: { text.contains($0) }) {
                penalties.remove(recipient)
            } else {
                investigations.subtract(numbers)
                penalties.insert(recipient)
            }
        }
    }
}
