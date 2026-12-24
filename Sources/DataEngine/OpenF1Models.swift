import Foundation

public struct OpenF1Position: Decodable, Sendable {
    public let date: Date
    public let driverNumber: Int
    public let position: Int

    enum CodingKeys: String, CodingKey {
        case date, position
        case driverNumber = "driver_number"
    }
}
import PitWallShared
import simd

// MARK: - OpenF1 v1 REST / Stream DTOs

public struct OpenF1Session: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { sessionKey }
    public let sessionKey: Int
    public let meetingKey: Int
    public let sessionName: String
    public let sessionType: String
    public let circuitKey: Int
    public let circuitShortName: String
    public let countryName: String
    public let countryCode: String?
    public let location: String
    public let year: Int
    public let dateStart: Date
    public let dateEnd: Date
    public let gmtOffset: String?
    public let isCancelled: Bool

    func eligibleForReplay(at now: Date) -> Bool {
        !isCancelled && dateStart < dateEnd && dateEnd <= now
    }

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case sessionName = "session_name"
        case sessionType = "session_type"
        case circuitKey = "circuit_key"
        case circuitShortName = "circuit_short_name"
        case countryName = "country_name"
        case countryCode = "country_code"
        case location
        case year
        case dateStart = "date_start"
        case dateEnd = "date_end"
        case gmtOffset = "gmt_offset"
        case isCancelled = "is_cancelled"
    }

    public init(
        sessionKey: Int,
        meetingKey: Int,
        sessionName: String,
        sessionType: String = "Race",
        circuitKey: Int,
        circuitShortName: String = "",
        countryName: String = "",
        countryCode: String? = nil,
        location: String = "",
        year: Int,
        dateStart: Date,
        dateEnd: Date,
        gmtOffset: String? = nil,
        isCancelled: Bool = false
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.sessionName = sessionName
        self.sessionType = sessionType
        self.circuitKey = circuitKey
        self.circuitShortName = circuitShortName
        self.countryName = countryName
        self.countryCode = countryCode
        self.location = location
        self.year = year
        self.dateStart = dateStart
        self.dateEnd = dateEnd
        self.gmtOffset = gmtOffset
        self.isCancelled = isCancelled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionKey = try c.decode(Int.self, forKey: .sessionKey)
        self.meetingKey = try c.decodeIfPresent(Int.self, forKey: .meetingKey) ?? 0
        self.sessionName = try c.decodeIfPresent(String.self, forKey: .sessionName) ?? "Session"
        self.sessionType = try c.decodeIfPresent(String.self, forKey: .sessionType) ?? "Race"
        self.circuitKey = try c.decodeIfPresent(Int.self, forKey: .circuitKey) ?? 0
        self.circuitShortName = try c.decodeIfPresent(String.self, forKey: .circuitShortName) ?? ""
        self.countryName = try c.decodeIfPresent(String.self, forKey: .countryName) ?? ""
        self.countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode)
        self.location = try c.decodeIfPresent(String.self, forKey: .location) ?? ""
        self.dateStart = try c.decode(Date.self, forKey: .dateStart)
        self.dateEnd = try c.decodeIfPresent(Date.self, forKey: .dateEnd) ?? self.dateStart.addingTimeInterval(7200)
        if let explicitYear = try c.decodeIfPresent(Int.self, forKey: .year) {
            self.year = explicitYear
        } else {
            self.year = Calendar(identifier: .gregorian).component(.year, from: self.dateStart)
        }
        self.gmtOffset = try c.decodeIfPresent(String.self, forKey: .gmtOffset)
        self.isCancelled = try c.decodeIfPresent(Bool.self, forKey: .isCancelled) ?? false
    }

    public func toSessionSummary(isDemo: Bool = false) -> SessionSummary {
        SessionSummary(
            sessionKey: sessionKey,
            meetingKey: meetingKey,
            sessionName: sessionName,
            sessionType: sessionType,
            circuitKey: circuitKey,
            circuitShortName: circuitShortName.isEmpty ? location : circuitShortName,
            countryName: countryName,
            location: location,
            year: year,
            dateStart: dateStart,
            dateEnd: dateEnd,
            isDemo: isDemo
        )
    }
}

public struct OpenF1Driver: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { driverNumber }
    public let sessionKey: Int?
    public let meetingKey: Int?
    public let driverNumber: Int
    public let broadcastName: String?
    public let fullName: String?
    public let nameAcronym: String?
    public let teamName: String?
    public let teamColour: String?
    public let countryCode: String?
    public let headshotUrl: URL?

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case driverNumber = "driver_number"
        case broadcastName = "broadcast_name"
        case fullName = "full_name"
        case nameAcronym = "name_acronym"
        case teamName = "team_name"
        case teamColour = "team_colour"
        case countryCode = "country_code"
        case headshotUrl = "headshot_url"
    }

    public init(
        sessionKey: Int? = nil,
        meetingKey: Int? = nil,
        driverNumber: Int,
        broadcastName: String? = nil,
        fullName: String? = nil,
        nameAcronym: String? = nil,
        teamName: String? = nil,
        teamColour: String? = nil,
        countryCode: String? = nil,
        headshotUrl: URL? = nil
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.driverNumber = driverNumber
        self.broadcastName = broadcastName
        self.fullName = fullName
        self.nameAcronym = nameAcronym
        self.teamName = teamName
        self.teamColour = teamColour
        self.countryCode = countryCode
        self.headshotUrl = headshotUrl
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionKey = try c.decodeIfPresent(Int.self, forKey: .sessionKey)
        self.meetingKey = try c.decodeIfPresent(Int.self, forKey: .meetingKey)
        self.driverNumber = try c.decode(Int.self, forKey: .driverNumber)
        self.broadcastName = try c.decodeIfPresent(String.self, forKey: .broadcastName)
        self.fullName = try c.decodeIfPresent(String.self, forKey: .fullName)
        self.nameAcronym = try c.decodeIfPresent(String.self, forKey: .nameAcronym)
        self.teamName = try c.decodeIfPresent(String.self, forKey: .teamName)
        self.teamColour = try c.decodeIfPresent(String.self, forKey: .teamColour)
        self.countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode)
        if let rawURL = try c.decodeIfPresent(String.self, forKey: .headshotUrl),
           !rawURL.isEmpty {
            self.headshotUrl = URL(string: rawURL)
        } else {
            self.headshotUrl = nil
        }
    }

    public func toDriverInfo() -> DriverInfo {
        let acronym = nameAcronym ?? "#\(driverNumber)"
        let displayName = fullName ?? broadcastName ?? acronym
        return DriverInfo(
            driverNumber: driverNumber,
            acronym: acronym,
            fullName: displayName,
            teamName: teamName ?? "",
            teamColorHex: teamColour ?? "D8D8E0",
            headshotURL: headshotUrl
        )
    }
}

public struct OpenF1Location: Codable, Hashable, Sendable {
    public let sessionKey: Int?
    public let meetingKey: Int?
    public let driverNumber: Int
    public let date: Date
    public let x: Double
    public let y: Double
    public let z: Double

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case driverNumber = "driver_number"
        case date
        case x
        case y
        case z
    }

    public init(
        sessionKey: Int? = nil,
        meetingKey: Int? = nil,
        driverNumber: Int,
        date: Date,
        x: Double,
        y: Double,
        z: Double = 0
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.driverNumber = driverNumber
        self.date = date
        self.x = x
        self.y = y
        self.z = z
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionKey = try c.decodeIfPresent(Int.self, forKey: .sessionKey)
        self.meetingKey = try c.decodeIfPresent(Int.self, forKey: .meetingKey)
        self.driverNumber = try c.decode(Int.self, forKey: .driverNumber)
        self.date = try c.decode(Date.self, forKey: .date)
        self.x = try c.decode(Double.self, forKey: .x)
        self.y = try c.decode(Double.self, forKey: .y)
        self.z = try c.decodeIfPresent(Double.self, forKey: .z) ?? 0
    }

    public var position: SIMD3<Float> {
        SIMD3<Float>(Float(x), Float(y), Float(z))
    }
}

public struct OpenF1CarData: Codable, Hashable, Sendable {
    public let sessionKey: Int?
    public let meetingKey: Int?
    public let driverNumber: Int
    public let date: Date
    public let speed: Int
    public let rpm: Int
    public let nGear: Int
    public let throttle: Int
    public let brake: Int
    public let drs: Int

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case driverNumber = "driver_number"
        case date
        case speed
        case rpm
        case nGear = "n_gear"
        case throttle
        case brake
        case drs
    }

    public init(
        sessionKey: Int? = nil,
        meetingKey: Int? = nil,
        driverNumber: Int,
        date: Date,
        speed: Int,
        rpm: Int = 0,
        nGear: Int = 0,
        throttle: Int = 0,
        brake: Int = 0,
        drs: Int = 0
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.driverNumber = driverNumber
        self.date = date
        self.speed = speed
        self.rpm = rpm
        self.nGear = nGear
        self.throttle = throttle
        self.brake = brake
        self.drs = drs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionKey = try c.decodeIfPresent(Int.self, forKey: .sessionKey)
        self.meetingKey = try c.decodeIfPresent(Int.self, forKey: .meetingKey)
        self.driverNumber = try c.decode(Int.self, forKey: .driverNumber)
        self.date = try c.decode(Date.self, forKey: .date)
        self.speed = try c.decodeIfPresent(Int.self, forKey: .speed) ?? 0
        self.rpm = try c.decodeIfPresent(Int.self, forKey: .rpm) ?? 0
        self.nGear = try c.decodeIfPresent(Int.self, forKey: .nGear) ?? 0
        self.throttle = try c.decodeIfPresent(Int.self, forKey: .throttle) ?? 0
        self.brake = try c.decodeIfPresent(Int.self, forKey: .brake) ?? 0
        self.drs = try c.decodeIfPresent(Int.self, forKey: .drs) ?? 0
    }
}

public struct OpenF1Lap: Codable, Hashable, Sendable {
    public let sessionKey: Int?
    public let meetingKey: Int?
    public let driverNumber: Int
    public let lapNumber: Int
    public let dateStart: Date?
    public let lapDuration: Double?
    public let durationSector1: Double?
    public let durationSector2: Double?
    public let durationSector3: Double?
    public let segmentsSector1: [Int?]?
    public let segmentsSector2: [Int?]?
    public let segmentsSector3: [Int?]?
    public let i1Speed: Int?
    public let i2Speed: Int?
    public let stSpeed: Int?
    public let isPitOutLap: Bool?

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case driverNumber = "driver_number"
        case lapNumber = "lap_number"
        case dateStart = "date_start"
        case lapDuration = "lap_duration"
        case durationSector1 = "duration_sector_1"
        case durationSector2 = "duration_sector_2"
        case durationSector3 = "duration_sector_3"
        case segmentsSector1 = "segments_sector_1"
        case segmentsSector2 = "segments_sector_2"
        case segmentsSector3 = "segments_sector_3"
        case i1Speed = "i1_speed"
        case i2Speed = "i2_speed"
        case stSpeed = "st_speed"
        case isPitOutLap = "is_pit_out_lap"
    }

    public init(
        sessionKey: Int? = nil,
        meetingKey: Int? = nil,
        driverNumber: Int,
        lapNumber: Int,
        dateStart: Date? = nil,
        lapDuration: Double? = nil,
        durationSector1: Double? = nil,
        durationSector2: Double? = nil,
        durationSector3: Double? = nil,
        segmentsSector1: [Int?]? = nil,
        segmentsSector2: [Int?]? = nil,
        segmentsSector3: [Int?]? = nil,
        i1Speed: Int? = nil,
        i2Speed: Int? = nil,
        stSpeed: Int? = nil,
        isPitOutLap: Bool? = nil
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.driverNumber = driverNumber
        self.lapNumber = lapNumber
        self.dateStart = dateStart
        self.lapDuration = lapDuration
        self.durationSector1 = durationSector1
        self.durationSector2 = durationSector2
        self.durationSector3 = durationSector3
        self.segmentsSector1 = segmentsSector1
        self.segmentsSector2 = segmentsSector2
        self.segmentsSector3 = segmentsSector3
        self.i1Speed = i1Speed
        self.i2Speed = i2Speed
        self.stSpeed = stSpeed
        self.isPitOutLap = isPitOutLap
    }

    /// Decoded mini-sector status arrays `[S1, S2, S3]` using OpenF1 codes (2048/2049/2051/2064).
    public var decodedMiniSectors: [[MiniSectorStatus]] {
        [
            (segmentsSector1 ?? []).map { MiniSectorStatus.from(segmentCode: $0) },
            (segmentsSector2 ?? []).map { MiniSectorStatus.from(segmentCode: $0) },
            (segmentsSector3 ?? []).map { MiniSectorStatus.from(segmentCode: $0) }
        ]
    }
}

public struct OpenF1Stint: Codable, Hashable, Sendable {
    public let sessionKey: Int?
    public let meetingKey: Int?
    public let driverNumber: Int
    public let stintNumber: Int
    public let lapStart: Int?
    public let lapEnd: Int?
    public let compound: String?
    public let tyreAgeAtStart: Int?

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case driverNumber = "driver_number"
        case stintNumber = "stint_number"
        case lapStart = "lap_start"
        case lapEnd = "lap_end"
        case compound
        case tyreAgeAtStart = "tyre_age_at_start"
    }

    public init(
        sessionKey: Int? = nil,
        meetingKey: Int? = nil,
        driverNumber: Int,
        stintNumber: Int,
        lapStart: Int? = nil,
        lapEnd: Int? = nil,
        compound: String? = nil,
        tyreAgeAtStart: Int? = nil
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.driverNumber = driverNumber
        self.stintNumber = stintNumber
        self.lapStart = lapStart
        self.lapEnd = lapEnd
        self.compound = compound
        self.tyreAgeAtStart = tyreAgeAtStart
    }
}

public struct OpenF1Pit: Codable, Hashable, Sendable {
    public let sessionKey: Int?
    public let meetingKey: Int?
    public let driverNumber: Int
    public let date: Date
    public let lapNumber: Int?
    public let pitDuration: Double?
    public let stopDuration: Double?

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case driverNumber = "driver_number"
        case date
        case lapNumber = "lap_number"
        case pitDuration = "pit_duration"
        case stopDuration = "stop_duration"
    }

    public init(
        sessionKey: Int? = nil,
        meetingKey: Int? = nil,
        driverNumber: Int,
        date: Date,
        lapNumber: Int? = nil,
        pitDuration: Double? = nil,
        stopDuration: Double? = nil
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.driverNumber = driverNumber
        self.date = date
        self.lapNumber = lapNumber
        self.pitDuration = pitDuration
        self.stopDuration = stopDuration
    }
}

public struct OpenF1RaceControl: Codable, Hashable, Sendable {
    public let sessionKey: Int?
    public let meetingKey: Int?
    public let date: Date
    public let lapNumber: Int?
    public let category: String?
    public let flag: String?
    public let scope: String?
    public let sector: Int?
    public let driverNumber: Int?
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case sessionKey = "session_key"
        case meetingKey = "meeting_key"
        case date
        case lapNumber = "lap_number"
        case category
        case flag
        case scope
        case sector
        case driverNumber = "driver_number"
        case message
    }

    public init(
        sessionKey: Int? = nil,
        meetingKey: Int? = nil,
        date: Date,
        lapNumber: Int? = nil,
        category: String? = nil,
        flag: String? = nil,
        scope: String? = nil,
        sector: Int? = nil,
        driverNumber: Int? = nil,
        message: String? = nil
    ) {
        self.sessionKey = sessionKey
        self.meetingKey = meetingKey
        self.date = date
        self.lapNumber = lapNumber
        self.category = category
        self.flag = flag
        self.scope = scope
        self.sector = sector
        self.driverNumber = driverNumber
        self.message = message
    }

    public var deterministicID: String {
        let millis = Int64((date.timeIntervalSince1970 * 1000.0).rounded())
        return "\(millis)-\(category ?? "")-\(sector ?? -1)-\(driverNumber ?? -1)-\((message ?? "").hashValue)"
    }

    public func toRaceControlMessage(id: String? = nil) -> RaceControlMessage {
        let cat = category ?? "RaceControl"
        let upperCat = cat.uppercased()
        let parsedFlag: TrackFlagStatus?
        if flag != nil || upperCat.contains("SAFETYCAR") {
            parsedFlag = TrackFlagStatus.from(openF1Flag: flag, category: category, message: message)
        } else {
            parsedFlag = nil
        }

        return RaceControlMessage(
            id: id ?? deterministicID,
            date: date,
            lapNumber: lapNumber,
            category: cat,
            flag: parsedFlag,
            scope: scope,
            sector: sector,
            driverNumber: driverNumber,
            message: message ?? ""
        )
    }
}

// MARK: - Bundled Offline Demo Sample

public struct BundledDemoSample: Codable, Sendable {
    public let session: SessionSummary
    public let circuit: CircuitLayout
    public let drivers: [DriverInfo]
    public let locationSamples: [OpenF1Location]
    public let carDataSamples: [OpenF1CarData]
    public let laps: [OpenF1Lap]
    public let stints: [OpenF1Stint]
    public let pitStops: [OpenF1Pit]
    public let raceControl: [OpenF1RaceControl]

    public init(
        session: SessionSummary,
        circuit: CircuitLayout,
        drivers: [DriverInfo],
        locationSamples: [OpenF1Location],
        carDataSamples: [OpenF1CarData],
        laps: [OpenF1Lap],
        stints: [OpenF1Stint],
        pitStops: [OpenF1Pit],
        raceControl: [OpenF1RaceControl]
    ) {
        self.session = session
        self.circuit = circuit
        self.drivers = drivers
        self.locationSamples = locationSamples
        self.carDataSamples = carDataSamples
        self.laps = laps
        self.stints = stints
        self.pitStops = pitStops
        self.raceControl = raceControl
    }
}
