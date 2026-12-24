import Foundation
import PitWallShared
import simd

public struct F1Position: Decodable, Sendable {
    public let date: Date
    public let driverNumber: Int
    public let position: Int

    enum CodingKeys: String, CodingKey {
        case date, position
        case driverNumber = "driver_number"
    }
}
public struct F1Location: Codable, Hashable, Sendable {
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

public struct F1CarData: Codable, Hashable, Sendable {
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

public struct F1Lap: Codable, Hashable, Sendable {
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

    /// Decoded mini-sector status arrays `[S1, S2, S3]` using F1 codes (2048/2049/2051/2064).
    public var decodedMiniSectors: [[MiniSectorStatus]] {
        [
            (segmentsSector1 ?? []).map { MiniSectorStatus.from(segmentCode: $0) },
            (segmentsSector2 ?? []).map { MiniSectorStatus.from(segmentCode: $0) },
            (segmentsSector3 ?? []).map { MiniSectorStatus.from(segmentCode: $0) }
        ]
    }
}

public struct F1Stint: Codable, Hashable, Sendable {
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

public struct F1Pit: Codable, Hashable, Sendable {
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

public struct F1RaceControl: Codable, Hashable, Sendable {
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
            parsedFlag = TrackFlagStatus.from(flag: flag, category: category, message: message)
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
    public let locationSamples: [F1Location]
    public let carDataSamples: [F1CarData]
    public let laps: [F1Lap]
    public let stints: [F1Stint]
    public let pitStops: [F1Pit]
    public let raceControl: [F1RaceControl]

    public init(
        session: SessionSummary,
        circuit: CircuitLayout,
        drivers: [DriverInfo],
        locationSamples: [F1Location],
        carDataSamples: [F1CarData],
        laps: [F1Lap],
        stints: [F1Stint],
        pitStops: [F1Pit],
        raceControl: [F1RaceControl]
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
