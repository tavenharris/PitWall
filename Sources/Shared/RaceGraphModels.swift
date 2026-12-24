import Foundation

// MARK: - Graph Window Selection

public enum RaceGraphKind: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case circleOfDoom = "circle-of-doom"
    case raceTrace = "race-trace"
    case positions = "positions"
    case strategy = "tyre-strategy"
    case telemetry = "telemetry"

    public var id: String { rawValue }

    public static func available(for session: SessionSummary?, isLive: Bool = false) -> [Self] {
        isLive || session?.isQualifying == true ? [.telemetry] : allCases
    }

    public var title: String {
        switch self {
        case .circleOfDoom: "Circle of Doom"
        case .raceTrace: "Race Trace"
        case .positions: "Positions"
        case .strategy: "Tyre Strategy"
        case .telemetry: "Telemetry"
        }
    }

    public var symbolName: String {
        switch self {
        case .circleOfDoom: "circle.dotted.circle"
        case .raceTrace: "chart.xyaxis.line"
        case .positions: "chart.line.uptrend.xyaxis"
        case .strategy: "chart.bar.xaxis"
        case .telemetry: "waveform.path.ecg"
        }
    }
}

// MARK: - Circle of Doom (Pit Window Radar)

/// A single car plotted on the normalized circular lap map (`0.0 ... 1.0`).
public struct CircleOfDoomCar: Hashable, Sendable, Identifiable {
    public var id: Int { driverNumber }
    public let driverNumber: Int
    public let position: Int
    public let lapFraction: Double
    /// Gap in seconds behind the focus car around the loop (positive = behind, negative = ahead).
    public let gapSecondsFromFocus: Double?
    public let isFocusCar: Bool
    public let isInPit: Bool
    public let isRetired: Bool
    public let inRejoinTraffic: Bool
    public let compound: TireCompound
    public let tireAgeLaps: Int

    public init(
        driverNumber: Int,
        position: Int,
        lapFraction: Double,
        gapSecondsFromFocus: Double?,
        isFocusCar: Bool,
        isInPit: Bool,
        isRetired: Bool,
        inRejoinTraffic: Bool,
        compound: TireCompound,
        tireAgeLaps: Int
    ) {
        self.driverNumber = driverNumber
        self.position = position
        self.lapFraction = lapFraction
        self.gapSecondsFromFocus = gapSecondsFromFocus
        self.isFocusCar = isFocusCar
        self.isInPit = isInPit
        self.isRetired = isRetired
        self.inRejoinTraffic = inRejoinTraffic
        self.compound = compound
        self.tireAgeLaps = tireAgeLaps
    }
}

/// Snapshot powering the Circle of Doom pit-stop rejoin radar.
public struct CircleOfDoomData: Hashable, Sendable {
    public let focusDriverNumber: Int?
    public let estimatedLapSeconds: TimeInterval
    public let pitLossSeconds: TimeInterval
    /// Normalized `[0, 1)` position where the focus car is predicted to exit the pits.
    public let predictedRejoinFraction: Double?
    /// Cars ordered by race position, plotted around the circle.
    public let cars: [CircleOfDoomCar]
    /// Sorted list of cars falling inside the rejoin traffic window (`±trafficWindowSeconds`).
    public let trafficCars: [CircleOfDoomCar]
    public let trafficWindowSeconds: TimeInterval
    /// Estimated position the focus car would rejoin in (1-indexed).
    public let predictedRejoinPosition: Int?

    public init(
        focusDriverNumber: Int?,
        estimatedLapSeconds: TimeInterval,
        pitLossSeconds: TimeInterval,
        predictedRejoinFraction: Double?,
        cars: [CircleOfDoomCar],
        trafficCars: [CircleOfDoomCar],
        trafficWindowSeconds: TimeInterval = 2.5,
        predictedRejoinPosition: Int? = nil
    ) {
        self.focusDriverNumber = focusDriverNumber
        self.estimatedLapSeconds = estimatedLapSeconds
        self.pitLossSeconds = pitLossSeconds
        self.predictedRejoinFraction = predictedRejoinFraction
        self.cars = cars
        self.trafficCars = trafficCars
        self.trafficWindowSeconds = trafficWindowSeconds
        self.predictedRejoinPosition = predictedRejoinPosition
    }

    public static let empty = CircleOfDoomData(
        focusDriverNumber: nil,
        estimatedLapSeconds: 90.0,
        pitLossSeconds: 22.0,
        predictedRejoinFraction: nil,
        cars: [],
        trafficCars: []
    )
}

// MARK: - Neutralization Bands (SC / VSC / Red Flag)

public struct NeutralizationBand: Hashable, Sendable, Identifiable {
    public var id: String { "\(flag.rawValue)-\(startLap)-\(endLap)" }
    public let startLap: Int
    public let endLap: Int
    public let flag: TrackFlagStatus

    public init(startLap: Int, endLap: Int, flag: TrackFlagStatus) {
        self.startLap = startLap
        self.endLap = max(startLap, endLap)
        self.flag = flag
    }
}

// MARK: - Race Trace (Cumulative Gap Delta vs Reference Pace / Driver)

public enum RaceTraceBaseline: String, CaseIterable, Identifiable, Sendable {
    case referencePace = "PACE"
    case selectedDriver = "VS DRIVER"

    public var id: String { rawValue }
}

public struct RaceTracePoint: Hashable, Sendable, Identifiable {
    public var id: String { "\(driverNumber)-\(lapNumber)" }
    public let driverNumber: Int
    public let lapNumber: Int
    /// Cumulative seconds relative to the chosen baseline (positive = ahead / faster).
    public let deltaSeconds: Double
    public let lapDuration: TimeInterval
    public let isPitLap: Bool
    public let compound: TireCompound

    public init(
        driverNumber: Int,
        lapNumber: Int,
        deltaSeconds: Double,
        lapDuration: TimeInterval,
        isPitLap: Bool,
        compound: TireCompound
    ) {
        self.driverNumber = driverNumber
        self.lapNumber = lapNumber
        self.deltaSeconds = deltaSeconds
        self.lapDuration = lapDuration
        self.isPitLap = isPitLap
        self.compound = compound
    }
}

public struct RaceTraceData: Hashable, Sendable {
    public let baseline: RaceTraceBaseline
    public let referenceDriverNumber: Int?
    public let minLap: Int
    public let maxLap: Int
    public let currentLap: Int
    public let pointsByDriver: [Int: [RaceTracePoint]]
    public let neutralizations: [NeutralizationBand]

    public init(
        baseline: RaceTraceBaseline,
        referenceDriverNumber: Int?,
        minLap: Int,
        maxLap: Int,
        currentLap: Int,
        pointsByDriver: [Int: [RaceTracePoint]],
        neutralizations: [NeutralizationBand] = []
    ) {
        self.baseline = baseline
        self.referenceDriverNumber = referenceDriverNumber
        self.minLap = minLap
        self.maxLap = maxLap
        self.currentLap = currentLap
        self.pointsByDriver = pointsByDriver
        self.neutralizations = neutralizations
    }

    public static let empty = RaceTraceData(
        baseline: .referencePace,
        referenceDriverNumber: nil,
        minLap: 1,
        maxLap: 1,
        currentLap: 1,
        pointsByDriver: [:]
    )
}

// MARK: - Lap-by-Lap Position Chart

public struct PositionTracePoint: Hashable, Sendable, Identifiable {
    public var id: String { "\(driverNumber)-\(lapNumber)" }
    public let driverNumber: Int
    public let lapNumber: Int
    public let position: Int

    public init(driverNumber: Int, lapNumber: Int, position: Int) {
        self.driverNumber = driverNumber
        self.lapNumber = lapNumber
        self.position = position
    }
}

public struct PositionTraceData: Hashable, Sendable {
    public let minLap: Int
    public let maxLap: Int
    public let currentLap: Int
    public let pointsByDriver: [Int: [PositionTracePoint]]
    public let totalDrivers: Int

    public init(
        minLap: Int,
        maxLap: Int,
        currentLap: Int,
        pointsByDriver: [Int: [PositionTracePoint]],
        totalDrivers: Int
    ) {
        self.minLap = minLap
        self.maxLap = maxLap
        self.currentLap = currentLap
        self.pointsByDriver = pointsByDriver
        self.totalDrivers = totalDrivers
    }

    public static let empty = PositionTraceData(
        minLap: 1,
        maxLap: 1,
        currentLap: 1,
        pointsByDriver: [:],
        totalDrivers: 20
    )
}

// MARK: - Tyre Strategy & Stint Pace

public struct StintBarEntry: Hashable, Sendable, Identifiable {
    public var id: String { "\(driverNumber)-\(stintNumber)" }
    public let driverNumber: Int
    public let stintNumber: Int
    public let compound: TireCompound
    public let lapStart: Int
    public let lapEnd: Int
    public let tyreAgeAtStart: Int

    public init(
        driverNumber: Int,
        stintNumber: Int,
        compound: TireCompound,
        lapStart: Int,
        lapEnd: Int,
        tyreAgeAtStart: Int
    ) {
        self.driverNumber = driverNumber
        self.stintNumber = stintNumber
        self.compound = compound
        self.lapStart = lapStart
        self.lapEnd = max(lapStart, lapEnd)
        self.tyreAgeAtStart = max(0, tyreAgeAtStart)
    }

    public var lengthLaps: Int {
        max(1, lapEnd - lapStart + 1)
    }
}

public struct LapPacePoint: Hashable, Sendable, Identifiable {
    public var id: String { "\(driverNumber)-\(lapNumber)" }
    public let driverNumber: Int
    public let lapNumber: Int
    public let lapDuration: TimeInterval
    public let compound: TireCompound
    public let isPitLap: Bool
    public let isOutlier: Bool

    public init(
        driverNumber: Int,
        lapNumber: Int,
        lapDuration: TimeInterval,
        compound: TireCompound,
        isPitLap: Bool,
        isOutlier: Bool
    ) {
        self.driverNumber = driverNumber
        self.lapNumber = lapNumber
        self.lapDuration = lapDuration
        self.compound = compound
        self.isPitLap = isPitLap
        self.isOutlier = isOutlier
    }
}

public struct TyreStrategyData: Hashable, Sendable {
    public let totalLaps: Int
    public let currentLap: Int
    public let stintsByDriver: [Int: [StintBarEntry]]
    public let lapPaceByDriver: [Int: [LapPacePoint]]
    public let pitLapsByDriver: [Int: [Int]]
    public let medianCleanLap: TimeInterval?

    public init(
        totalLaps: Int,
        currentLap: Int,
        stintsByDriver: [Int: [StintBarEntry]],
        lapPaceByDriver: [Int: [LapPacePoint]],
        pitLapsByDriver: [Int: [Int]],
        medianCleanLap: TimeInterval?
    ) {
        self.totalLaps = max(1, totalLaps)
        self.currentLap = max(1, currentLap)
        self.stintsByDriver = stintsByDriver
        self.lapPaceByDriver = lapPaceByDriver
        self.pitLapsByDriver = pitLapsByDriver
        self.medianCleanLap = medianCleanLap
    }

    public static let empty = TyreStrategyData(
        totalLaps: 1,
        currentLap: 1,
        stintsByDriver: [:],
        lapPaceByDriver: [:],
        pitLapsByDriver: [:],
        medianCleanLap: nil
    )
}

// MARK: - Live Telemetry Trace Sample

public struct TelemetryTraceSample: Hashable, Sendable, Identifiable {
    public var id: String { "\(driverNumber)-\(offsetSeconds)" }
    public let driverNumber: Int
    /// Seconds relative to the right edge (`0.0` = current playback time, `-30.0` = 30s ago).
    public let offsetSeconds: Double
    public let speed: Int
    public let throttle: Int
    public let brake: Int
    public let gear: Int
    public let isDRSActive: Bool

    public init(
        driverNumber: Int,
        offsetSeconds: Double,
        speed: Int,
        throttle: Int,
        brake: Int,
        gear: Int,
        isDRSActive: Bool
    ) {
        self.driverNumber = driverNumber
        self.offsetSeconds = offsetSeconds
        self.speed = speed
        self.throttle = throttle
        self.brake = brake
        self.gear = gear
        self.isDRSActive = isDRSActive
    }
}
