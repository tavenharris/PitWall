import Foundation
import PitWallShared
import simd

/// Pure computation engine transforming OpenF1 session history and live ring-buffer state
/// into ready-to-render datasets for PitWall's strategy & telemetry graphs.
public enum RaceGraphBuilder: Sendable {
    public static let defaultPitLossSeconds: TimeInterval = 22.0
    public static let defaultTrafficWindowSeconds: TimeInterval = 2.5

    // MARK: - Pit Loss Estimation

    /// Typical green-flag pit lane loss (seconds) by OpenF1/MultiViewer `circuitKey` when no pit stops
    /// have been recorded yet in the session.
    private static let circuitPitLossFallbacks: [Int: TimeInterval] = [
        2: 20.0,   // Silverstone
        4: 24.0,   // Bahrain
        6: 22.0,   // Barcelona
        7: 22.5,   // Spa-Francorchamps
        9: 21.5,   // Austin (COTA)
        10: 20.5,  // Melbourne
        14: 22.5,  // Interlagos
        15: 20.0,  // Montreal
        19: 20.5,  // Hungaroring
        22: 19.5,  // Monaco
        23: 23.0,  // Shanghai
        39: 24.5,  // Monza
        46: 22.5,  // Suzuka
        49: 22.0,  // Yas Marina (Abu Dhabi)
        55: 20.5,  // Red Bull Ring (Spielberg)
        61: 28.5,  // Singapore
        63: 20.0,  // Zandvoort
        65: 22.5,  // Mexico City
        70: 23.0,  // Lusail (Qatar)
        144: 21.0, // Baku
        149: 20.5, // Jeddah
        150: 22.0, // Miami
        151: 24.5, // Imola
        152: 21.0  // Las Vegas
    ]

    /// Automatically estimates total pit-lane time loss from recorded pit stops,
    /// falling back to a per-circuit baseline and finally `22.0s`.
    public static func estimatedPitLoss(from pitStops: [OpenF1Pit], circuitKey: Int? = nil) -> TimeInterval {
        let valid = pitStops
            .compactMap(\.pitDuration)
            .filter { $0.isFinite && $0 >= 12.0 && $0 <= 45.0 }
        if let med = median(of: valid) {
            return (med * 2.0).rounded() / 2.0
        }
        if let circuitKey, let fallback = circuitPitLossFallbacks[circuitKey] {
            return fallback
        }
        return defaultPitLossSeconds
    }

    // MARK: - Circle of Doom (Pit Window Radar)

    public static func buildCircleOfDoom(
        at timestamp: Date,
        focusDriverNumber: Int?,
        pitLossSeconds: TimeInterval,
        trafficWindowSeconds: TimeInterval = defaultTrafficWindowSeconds,
        snapshot: TimingSnapshot,
        drivers: [DriverInfo],
        laps: [OpenF1Lap],
        circuit: CircuitLayout?,
        ringBuffer: TelemetryRingBuffer
    ) -> CircleOfDoomData {
        buildCircleOfDoom(
            at: timestamp,
            focusDriverNumber: focusDriverNumber,
            pitLossSeconds: pitLossSeconds,
            trafficWindowSeconds: trafficWindowSeconds,
            snapshot: snapshot,
            drivers: drivers,
            laps: laps,
            circuit: circuit,
            ringBuffer: ringBuffer,
            cachedArcTable: nil,
            cachedLapSeconds: nil,
            positionLookup: nil
        )
    }

    static func buildCircleOfDoom(
        at timestamp: Date,
        focusDriverNumber: Int?,
        pitLossSeconds: TimeInterval,
        trafficWindowSeconds: TimeInterval = defaultTrafficWindowSeconds,
        snapshot: TimingSnapshot,
        drivers: [DriverInfo],
        laps: [OpenF1Lap],
        circuit: CircuitLayout?,
        ringBuffer: TelemetryRingBuffer,
        cachedArcTable: TrackArcTable?,
        cachedLapSeconds: TimeInterval?,
        positionLookup: ((Int, Date) -> SIMD3<Float>?)?
    ) -> CircleOfDoomData {
        let trackArc = cachedArcTable ?? TrackArcTable(points: circuit?.trackPoints ?? [])
        let lapSeconds: TimeInterval = {
            if let cachedLapSeconds, cachedLapSeconds > 10.0 { return cachedLapSeconds }
            let cleanLapDurations = laps
                .filter { $0.isPitOutLap != true }
                .compactMap(\.lapDuration)
                .filter { $0.isFinite && $0 > 10.0 && $0 < 600.0 }
            let fallbackDurations = laps
                .compactMap(\.lapDuration)
                .filter { $0.isFinite && $0 > 10.0 && $0 < 600.0 }
            return median(of: cleanLapDurations) ?? median(of: fallbackDurations) ?? 90.0
        }()

        let clampedPitLoss = min(max(pitLossSeconds, 8.0), 45.0)
        let positions = snapshot.positions
        let effectiveFocus = focusDriverNumber
            ?? positions.first?.driverNumber
            ?? drivers.first?.driverNumber

        // Index active lap per driver up to `timestamp`.
        var activeLapByDriver: [Int: OpenF1Lap] = [:]
        for lap in laps {
            if let start = lap.dateStart, start > timestamp { continue }
            if let existing = activeLapByDriver[lap.driverNumber], existing.lapNumber > lap.lapNumber {
                continue
            }
            activeLapByDriver[lap.driverNumber] = lap
        }

        // Compute normalized lap fraction [0, 1) and lap-aware progress score for each car.
        struct CarRaw {
            let entry: DriverTimingEntry
            let fraction: Double
            let progressScore: Double
        }

        var rawCars: [CarRaw] = []
        rawCars.reserveCapacity(positions.count)
        let orderedEntries: [DriverTimingEntry]
        if !positions.isEmpty {
            orderedEntries = positions
        } else {
            orderedEntries = drivers.enumerated().map {
                DriverTimingEntry(driverNumber: $0.element.driverNumber, position: $0.offset + 1)
            }
        }

        for entry in orderedEntries {
            let driverNum = entry.driverNumber
            let rawPos = positionLookup?(driverNum, timestamp) ?? ringBuffer.interpolatedPosition(for: driverNum, at: timestamp)
            let validPos = rawPos.flatMap { TrackArcTable.isZeroPlaceholder($0) ? nil : $0 }
            let lap = activeLapByDriver[driverNum]
            let fraction: Double
            if let validPos, let f = trackArc.fraction(for: validPos) {
                fraction = f
            } else if let lap, let start = lap.dateStart {
                let elapsed = max(0, timestamp.timeIntervalSince(start))
                fraction = (elapsed / lapSeconds).truncatingRemainder(dividingBy: 1.0)
            } else {
                fraction = 0
            }
            let lapBase = Double(max((lap?.lapNumber ?? max(snapshot.lapNumber, 1)) - 1, 0))
            rawCars.append(CarRaw(entry: entry, fraction: wrapFraction(fraction), progressScore: lapBase + wrapFraction(fraction)))
        }

        guard let focusRaw = rawCars.first(where: { $0.entry.driverNumber == effectiveFocus }) else {
            return .empty
        }

        let pitLossFraction = clampedPitLoss / lapSeconds
        let rejoinFraction = wrapFraction(focusRaw.fraction - pitLossFraction)

        // Build plotted cars with traffic detection relative to the predicted rejoin point.
        var plottedCars: [CircleOfDoomCar] = []
        plottedCars.reserveCapacity(rawCars.count)
        var trafficCars: [CircleOfDoomCar] = []
        var predictedRejoinPosition = focusRaw.entry.position

        for raw in rawCars {
            let isFocus = raw.entry.driverNumber == focusRaw.entry.driverNumber
            let tire = snapshot.tireCompound[raw.entry.driverNumber]

            let gapFromFocus: Double?
            let inTraffic: Bool
            if isFocus {
                gapFromFocus = 0.0
                inTraffic = false
            } else {
                // Positive = car is behind focus car around the single-lap circle.
                let signedLoopDelta = shortestSignedLoopDelta(from: raw.fraction, to: focusRaw.fraction)
                gapFromFocus = signedLoopDelta * lapSeconds

                // Shortest signed distance to the predicted rejoin point (in seconds).
                let distToRejoinSec = abs(shortestSignedLoopDelta(from: raw.fraction, to: rejoinFraction)) * lapSeconds
                inTraffic = !raw.entry.isRetired && distToRejoinSec <= trafficWindowSeconds

                // Count how many cars behind on classification would overtake the focus car during the stop.
                let raceDeltaSec = (focusRaw.progressScore - raw.progressScore) * lapSeconds
                if !raw.entry.isRetired && raw.entry.position > focusRaw.entry.position && raceDeltaSec > 0 && raceDeltaSec < clampedPitLoss {
                    predictedRejoinPosition += 1
                }
            }

            let car = CircleOfDoomCar(
                driverNumber: raw.entry.driverNumber,
                position: raw.entry.position,
                lapFraction: raw.fraction,
                gapSecondsFromFocus: gapFromFocus,
                isFocusCar: isFocus,
                isInPit: raw.entry.isInPit,
                isRetired: raw.entry.isRetired,
                inRejoinTraffic: inTraffic,
                compound: tire?.compound ?? .unknown,
                tireAgeLaps: tire?.ageLaps ?? 0
            )
            plottedCars.append(car)
            if inTraffic {
                trafficCars.append(car)
            }
        }

        trafficCars.sort { lhs, rhs in
            let lDist = abs(shortestSignedLoopDelta(from: lhs.lapFraction, to: rejoinFraction))
            let rDist = abs(shortestSignedLoopDelta(from: rhs.lapFraction, to: rejoinFraction))
            return lDist < rDist
        }

        return CircleOfDoomData(
            focusDriverNumber: focusRaw.entry.driverNumber,
            estimatedLapSeconds: lapSeconds,
            pitLossSeconds: clampedPitLoss,
            predictedRejoinFraction: rejoinFraction,
            cars: plottedCars,
            trafficCars: trafficCars,
            trafficWindowSeconds: trafficWindowSeconds,
            predictedRejoinPosition: predictedRejoinPosition
        )
    }

    // MARK: - Race Trace (Cumulative Gap Delta)

    public static func buildRaceTrace(
        baseline: RaceTraceBaseline,
        referenceDriverNumber: Int?,
        currentLap: Int,
        drivers: [DriverInfo],
        laps: [OpenF1Lap],
        stints: [OpenF1Stint],
        pitStops: [OpenF1Pit],
        raceControl: [OpenF1RaceControl]
    ) -> RaceTraceData {
        let validLaps = laps.compactMap { lap -> (OpenF1Lap, TimeInterval)? in
            guard let dur = effectiveLapDuration(lap) else { return nil }
            return (lap, dur)
        }
        guard !validLaps.isEmpty else { return .empty }

        let allDurations = validLaps.map(\.1)
        let globalMedian = median(of: allDurations) ?? 90.0
        let cleanDurations = validLaps
            .filter { $0.0.isPitOutLap != true && $0.1 <= globalMedian * 1.12 }
            .map(\.1)
        let referenceLapPace = median(of: cleanDurations) ?? globalMedian

        var minLap = Int.max
        var maxLap = 0
        var byDriver: [Int: [(OpenF1Lap, TimeInterval)]] = [:]
        for item in validLaps {
            let l = item.0.lapNumber
            minLap = min(minLap, l)
            maxLap = max(maxLap, l)
            byDriver[item.0.driverNumber, default: []].append(item)
        }
        for key in byDriver.keys {
            byDriver[key]?.sort { $0.0.lapNumber < $1.0.lapNumber }
        }

        // Index pit laps and stints.
        let pitLapMap = indexPitLaps(pitStops: pitStops, laps: laps)
        let stintsByDriver = indexStints(stints)

        // Compute raw cumulative elapsed time per driver per lap starting from `minLap`.
        var cumulativeByDriver: [Int: [Int: Double]] = [:]
        for (driverNum, driverLaps) in byDriver {
            var cum = 0.0
            var map: [Int: Double] = [:]
            for (lap, dur) in driverLaps {
                cum += dur
                map[lap.lapNumber] = cum
            }
            cumulativeByDriver[driverNum] = map
        }

        // Choose baseline reference curve.
        let effectiveRefDriver: Int? = {
            if baseline == .selectedDriver {
                if let ref = referenceDriverNumber, cumulativeByDriver[ref] != nil {
                    return ref
                }
                return drivers.first(where: { cumulativeByDriver[$0.driverNumber] != nil })?.driverNumber
                    ?? cumulativeByDriver.keys.sorted().first
            }
            return nil
        }()

        var baselineAtLap: [Int: Double] = [:]
        if let ref = effectiveRefDriver, let refMap = cumulativeByDriver[ref] {
            baselineAtLap = refMap
        } else {
            for lap in minLap...maxLap {
                baselineAtLap[lap] = Double(lap - minLap + 1) * referenceLapPace
            }
        }

        var pointsByDriver: [Int: [RaceTracePoint]] = [:]
        for (driverNum, driverLaps) in byDriver {
            guard let cumMap = cumulativeByDriver[driverNum] else { continue }
            var pts: [RaceTracePoint] = []
            pts.reserveCapacity(driverLaps.count)
            for (lap, dur) in driverLaps {
                guard let driverCum = cumMap[lap.lapNumber],
                      let baseCum = baselineAtLap[lap.lapNumber] else { continue }
                let delta = baseCum - driverCum // positive = faster / ahead of baseline
                let isPit = lap.isPitOutLap == true || (pitLapMap[driverNum]?.contains(lap.lapNumber) ?? false)
                let compound = compoundFor(driverNumber: driverNum, lap: lap.lapNumber, stintsByDriver: stintsByDriver)
                pts.append(
                    RaceTracePoint(
                        driverNumber: driverNum,
                        lapNumber: lap.lapNumber,
                        deltaSeconds: delta,
                        lapDuration: dur,
                        isPitLap: isPit,
                        compound: compound
                    )
                )
            }
            if !pts.isEmpty {
                pointsByDriver[driverNum] = pts
            }
        }

        let neutralizations = buildNeutralizationBands(from: raceControl, maxLap: maxLap)

        return RaceTraceData(
            baseline: baseline,
            referenceDriverNumber: effectiveRefDriver,
            minLap: minLap,
            maxLap: maxLap,
            currentLap: min(max(currentLap, minLap), maxLap),
            pointsByDriver: pointsByDriver,
            neutralizations: neutralizations
        )
    }

    // MARK: - Lap-by-Lap Position Chart

    public static func buildPositionTrace(
        currentLap: Int,
        drivers: [DriverInfo],
        laps: [OpenF1Lap],
        positionHistory: [OpenF1Position]
    ) -> PositionTraceData {
        guard !laps.isEmpty else { return .empty }

        var lapStartDates: [Int: [Date]] = [:]
        var minLap = Int.max
        var maxLap = 0
        for lap in laps {
            minLap = min(minLap, lap.lapNumber)
            maxLap = max(maxLap, lap.lapNumber)
            if let date = lap.dateStart {
                lapStartDates[lap.lapNumber, default: []].append(date)
            }
        }
        guard minLap <= maxLap else { return .empty }

        var pointsByDriver: [Int: [PositionTracePoint]] = [:]

        if !positionHistory.isEmpty && !lapStartDates.isEmpty {
            let sortedPositions = positionHistory.sorted { $0.date < $1.date }
            var currentPos: [Int: Int] = [:]
            var pIdx = 0

            for lap in minLap...maxLap {
                guard let dates = lapStartDates[lap], !dates.isEmpty else { continue }
                let sampleTime = dates.sorted()[dates.count / 2]
                while pIdx < sortedPositions.count && sortedPositions[pIdx].date <= sampleTime {
                    let update = sortedPositions[pIdx]
                    if update.position > 0 {
                        currentPos[update.driverNumber] = update.position
                    }
                    pIdx += 1
                }
                for (driverNum, pos) in currentPos {
                    pointsByDriver[driverNum, default: []].append(
                        PositionTracePoint(driverNumber: driverNum, lapNumber: lap, position: pos)
                    )
                }
            }
        } else {
            // Fallback: rank drivers by cumulative lap durations on each lap (e.g. bundled demo).
            var cumByDriver: [Int: Double] = [:]
            var lapsByNum: [Int: [(Int, TimeInterval)]] = [:]
            for lap in laps {
                if let dur = effectiveLapDuration(lap) {
                    lapsByNum[lap.lapNumber, default: []].append((lap.driverNumber, dur))
                }
            }
            for lap in minLap...maxLap {
                guard let entries = lapsByNum[lap], !entries.isEmpty else { continue }
                for (driverNum, dur) in entries {
                    cumByDriver[driverNum, default: 0] += dur
                }
                let ranked = cumByDriver.sorted { lhs, rhs in
                    if abs(lhs.value - rhs.value) > 1e-6 { return lhs.value < rhs.value }
                    return lhs.key < rhs.key
                }
                for (idx, pair) in ranked.enumerated() {
                    pointsByDriver[pair.key, default: []].append(
                        PositionTracePoint(driverNumber: pair.key, lapNumber: lap, position: idx + 1)
                    )
                }
            }
        }

        return PositionTraceData(
            minLap: minLap,
            maxLap: maxLap,
            currentLap: min(max(currentLap, minLap), maxLap),
            pointsByDriver: pointsByDriver,
            totalDrivers: max(drivers.count, pointsByDriver.count)
        )
    }

    // MARK: - Tyre Strategy & Stint Pace

    public static func buildTyreStrategy(
        currentLap: Int,
        totalLaps: Int,
        laps: [OpenF1Lap],
        stints: [OpenF1Stint],
        pitStops: [OpenF1Pit]
    ) -> TyreStrategyData {
        let pitLapMap = indexPitLaps(pitStops: pitStops, laps: laps)
        let stintsByDriverRaw = indexStints(stints)

        let maxStintLap = stints.compactMap(\.lapEnd).max() ?? 0
        let maxDataLap = laps.map(\.lapNumber).max() ?? 0
        let resolvedTotal = max(1, max(totalLaps, max(maxStintLap, maxDataLap)))

        var stintBars: [Int: [StintBarEntry]] = [:]
        for (driverNum, driverStints) in stintsByDriverRaw {
            var bars: [StintBarEntry] = []
            bars.reserveCapacity(driverStints.count)
            for (idx, s) in driverStints.enumerated() {
                let start = max(1, s.lapStart ?? 1)
                let fallbackEnd: Int
                if idx + 1 < driverStints.count, let nextStart = driverStints[idx + 1].lapStart {
                    fallbackEnd = max(start, nextStart - 1)
                } else {
                    fallbackEnd = resolvedTotal
                }
                let end = max(start, s.lapEnd ?? fallbackEnd)
                bars.append(
                    StintBarEntry(
                        driverNumber: driverNum,
                        stintNumber: s.stintNumber,
                        compound: TireCompound.from(openF1Compound: s.compound),
                        lapStart: start,
                        lapEnd: min(end, resolvedTotal),
                        tyreAgeAtStart: s.tyreAgeAtStart ?? 0
                    )
                )
            }
            stintBars[driverNum] = bars
        }

        let allValidDurations = laps.compactMap { effectiveLapDuration($0) }
        let rawMedian = median(of: allValidDurations)
        let cleanDurations = laps
            .filter { $0.isPitOutLap != true }
            .compactMap { effectiveLapDuration($0) }
            .filter { dur in
                guard let m = rawMedian else { return true }
                return dur <= m * 1.15
            }
        let medianClean = median(of: cleanDurations) ?? rawMedian

        var lapPaceByDriver: [Int: [LapPacePoint]] = [:]
        for lap in laps {
            guard let dur = effectiveLapDuration(lap) else { continue }
            let isPit = lap.isPitOutLap == true || (pitLapMap[lap.driverNumber]?.contains(lap.lapNumber) ?? false)
            let isOutlier: Bool
            if let m = medianClean {
                isOutlier = isPit || dur > m * 1.12 || dur < m * 0.85
            } else {
                isOutlier = isPit
            }
            let compound = compoundFor(driverNumber: lap.driverNumber, lap: lap.lapNumber, stintsByDriver: stintsByDriverRaw)
            lapPaceByDriver[lap.driverNumber, default: []].append(
                LapPacePoint(
                    driverNumber: lap.driverNumber,
                    lapNumber: lap.lapNumber,
                    lapDuration: dur,
                    compound: compound,
                    isPitLap: isPit,
                    isOutlier: isOutlier
                )
            )
        }
        for key in lapPaceByDriver.keys {
            lapPaceByDriver[key]?.sort { $0.lapNumber < $1.lapNumber }
        }

        let pitLapsSorted = pitLapMap.mapValues { Array($0).sorted() }

        return TyreStrategyData(
            totalLaps: resolvedTotal,
            currentLap: min(max(currentLap, 1), resolvedTotal),
            stintsByDriver: stintBars,
            lapPaceByDriver: lapPaceByDriver,
            pitLapsByDriver: pitLapsSorted,
            medianCleanLap: medianClean
        )
    }

    // MARK: - Live Telemetry Trace

    public static func buildTelemetryTrace(
        for driverNumber: Int,
        at endTimestamp: Date,
        windowSeconds: TimeInterval,
        maxPoints: Int = 180,
        ringBuffer: TelemetryRingBuffer
    ) -> [TelemetryTraceSample] {
        let clampedWindow = max(5.0, windowSeconds)
        let start = endTimestamp.addingTimeInterval(-clampedWindow)
        let frames = ringBuffer.frames(for: driverNumber, from: start, to: endTimestamp, maxPoints: maxPoints)
        return frames.map { frame in
            TelemetryTraceSample(
                driverNumber: driverNumber,
                offsetSeconds: frame.timestamp.timeIntervalSince(endTimestamp),
                speed: frame.speed,
                throttle: frame.throttle,
                brake: frame.brake,
                gear: frame.gear,
                isDRSActive: frame.isDRSActive
            )
        }
    }

    // MARK: - Helpers

    private static func effectiveLapDuration(_ lap: OpenF1Lap) -> TimeInterval? {
        if let d = lap.lapDuration, d.isFinite, d > 10.0, d < 600.0 {
            return d
        }
        let s1 = lap.durationSector1 ?? 0
        let s2 = lap.durationSector2 ?? 0
        let s3 = lap.durationSector3 ?? 0
        if s1 > 0 && s2 > 0 && s3 > 0 {
            let sum = s1 + s2 + s3
            if sum.isFinite && sum > 10.0 && sum < 600.0 { return sum }
        }
        return nil
    }

    private static func indexStints(_ stints: [OpenF1Stint]) -> [Int: [OpenF1Stint]] {
        var map: [Int: [OpenF1Stint]] = [:]
        for stint in stints {
            map[stint.driverNumber, default: []].append(stint)
        }
        for key in map.keys {
            map[key]?.sort { $0.stintNumber < $1.stintNumber }
        }
        return map
    }

    private static func indexPitLaps(pitStops: [OpenF1Pit], laps: [OpenF1Lap]) -> [Int: Set<Int>] {
        var map: [Int: Set<Int>] = [:]
        for pit in pitStops {
            if let lap = pit.lapNumber {
                map[pit.driverNumber, default: []].insert(lap)
            }
        }
        for lap in laps where lap.isPitOutLap == true {
            map[lap.driverNumber, default: []].insert(lap.lapNumber)
        }
        return map
    }

    private static func compoundFor(
        driverNumber: Int,
        lap: Int,
        stintsByDriver: [Int: [OpenF1Stint]]
    ) -> TireCompound {
        guard let list = stintsByDriver[driverNumber], !list.isEmpty else { return .unknown }
        if let exact = list.last(where: { s in
            let start = s.lapStart ?? 1
            if let end = s.lapEnd {
                return lap >= start && lap <= end
            }
            return lap >= start
        }) {
            return TireCompound.from(openF1Compound: exact.compound)
        }
        let fallback = list.last(where: { ($0.lapStart ?? 1) <= lap }) ?? list.first
        return TireCompound.from(openF1Compound: fallback?.compound)
    }

    private static func buildNeutralizationBands(
        from messages: [OpenF1RaceControl],
        maxLap: Int
    ) -> [NeutralizationBand] {
        guard maxLap > 0 else { return [] }
        let sorted = messages
            .filter { $0.lapNumber != nil }
            .sorted { $0.date < $1.date }

        var bands: [NeutralizationBand] = []
        var activeFlag: TrackFlagStatus?
        var activeStartLap: Int?

        for msg in sorted {
            guard let lap = msg.lapNumber, lap > 0 else { continue }
            let rawFlag = (msg.flag ?? "").uppercased()
            let upperCat = (msg.category ?? "").uppercased()
            let upperText = (msg.message ?? "").uppercased()
            let parsed = TrackFlagStatus.from(openF1Flag: msg.flag, category: msg.category, message: msg.message)

            let isStart = parsed == .safetyCar || parsed == .virtualSafetyCar || parsed == .red
            let isClear = rawFlag.contains("CLEAR")
                || rawFlag == "GREEN"
                || upperText.contains("VSC ENDING")
                || upperText.contains("VIRTUAL SAFETY CAR ENDING")
                || upperText.contains("SAFETY CAR IN THIS LAP")
                || upperText.contains("TRACK CLEAR")
                || (upperCat.contains("FLAG") && rawFlag == "GREEN")

            if isStart && !upperText.contains("ENDING") && !upperText.contains("IN THIS LAP") {
                if let current = activeFlag, let start = activeStartLap, current != parsed {
                    bands.append(NeutralizationBand(startLap: start, endLap: min(maxLap, max(start, lap - 1)), flag: current))
                    activeFlag = parsed
                    activeStartLap = lap
                } else if activeFlag == nil {
                    activeFlag = parsed
                    activeStartLap = lap
                }
            } else if isClear, let current = activeFlag, let start = activeStartLap {
                bands.append(NeutralizationBand(startLap: start, endLap: min(maxLap, max(start, lap)), flag: current))
                activeFlag = nil
                activeStartLap = nil
            }
        }

        if let current = activeFlag, let start = activeStartLap {
            bands.append(NeutralizationBand(startLap: start, endLap: min(maxLap, max(start, maxLap)), flag: current))
        }
        return bands
    }

    private static func wrapFraction(_ value: Double) -> Double {
        let mod = value.truncatingRemainder(dividingBy: 1.0)
        return mod < 0 ? mod + 1.0 : mod
    }

    /// Shortest signed distance in `[-0.5, 0.5]` from `a` to `b` on the circular track.
    /// Positive when `b` is ahead of `a` (meaning `a` is behind `b`).
    static func shortestSignedLoopDelta(from a: Double, to b: Double) -> Double {
        var delta = wrapFraction(b) - wrapFraction(a)
        if delta > 0.5 { delta -= 1.0 }
        if delta < -0.5 { delta += 1.0 }
        return delta
    }

    private static func median(of values: [TimeInterval]) -> TimeInterval? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }
        return sorted[mid]
    }
}
