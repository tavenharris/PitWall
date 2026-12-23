import Foundation
import PitWallShared
import simd

struct OpenF1Result: Decodable, Sendable {
    let driverNumber: Int
    let dnf: Bool
    let dns: Bool

    enum CodingKeys: String, CodingKey {
        case driverNumber = "driver_number"
        case dnf, dns
    }

    static func retirementTimes(results: [Self], laps: [OpenF1Lap], messages: [OpenF1RaceControl]) -> [Int: Date] {
        var times: [Int: Date] = [:]
        for event in messages.sorted(by: { $0.date < $1.date }) {
            let text = event.message?.uppercased() ?? ""
            guard let number = event.driverNumber ?? text.firstMatch(of: /\bCAR\s+(\d+)\b/).flatMap({ Int($0.1) }),
                  times[number] == nil,
                  text.contains(/\b(RETIRED|HAS RETIRED FROM THE RACE|DID NOT START|DID NOT FINISH|DNF|DNS)\b/)
            else { continue }
            times[number] = event.date
        }
        for result in results {
            let number = result.driverNumber
            if result.dns {
                times[number] = .distantPast
                continue
            }
            guard result.dnf, times[number] == nil,
                  let last = laps.filter({ $0.driverNumber == number && $0.dateStart != nil })
                    .max(by: { $0.lapNumber < $1.lapNumber }),
                  let start = last.dateStart else { continue }
            let sectors = [last.durationSector1, last.durationSector2, last.durationSector3]
                .compactMap { $0 }.filter { $0 > 0 }.reduce(0, +)
            let lastSplit = start.addingTimeInterval(max(last.lapDuration ?? 0, sectors))
            // A stop alone can be temporary. Only use it on the final lap of a confirmed DNF.
            let stop = messages.filter {
                $0.driverNumber == number && $0.date >= lastSplit &&
                $0.message?.uppercased().contains("STOPPED") == true
            }.map(\.date).min()
            // Results have no retirement timestamp. Allow one more sector after the last split.
            times[number] = stop ?? lastSplit.addingTimeInterval(30)
        }
        return times
    }
}

public struct QualifyingPeriod: Sendable {
    public let name: String
    public let start: Date
    public let finish: Date?
    public let scheduledFallback: Bool

    let participants: Set<Int>?

    static func periods(
        messages: [OpenF1RaceControl], scheduledStart: Date, sprint: Bool, laps: [OpenF1Lap] = []
    ) -> [Self] {
        let prefix = sprint ? "SQ" : "Q"
        var periods: [Self] = []
        var start: Date?
        var fallback = false
        func appendPeriod(ending end: Date?) {
            guard let start else { return }
            // Build each replay roster once, including out laps and deleted laps.
            // A driver waiting in the garage still belongs to this period.
            let roster = Set(laps.compactMap { lap -> Int? in
                guard let date = lap.dateStart, date >= start, date < (end ?? .distantFuture) else { return nil }
                return lap.driverNumber
            })
            periods.append(Self(name: prefix + String(periods.count + 1), start: start,
                                finish: end, scheduledFallback: fallback,
                                participants: roster.isEmpty ? nil : roster))
        }
        for event in messages.sorted(by: { $0.date < $1.date }) {
            guard periods.count < 3 else { break }
            let text = event.message?.uppercased()
            // A green light after a red flag resumes the same period.
            if text == "SESSION STARTED" || text == "GREEN LIGHT - PIT EXIT OPEN" {
                if start == nil { start = event.date }
            } else if text == "SESSION FINISHED" || event.flag?.uppercased() == "CHEQUERED" {
                if start == nil, periods.isEmpty, event.date > scheduledStart {
                    start = scheduledStart
                    fallback = true
                }
                appendPeriod(ending: event.date)
                start = nil
                fallback = false
            }
        }
        if start == nil && periods.isEmpty {
            start = scheduledStart
            fallback = true
        }
        appendPeriod(ending: nil)
        return periods
    }

    func hasFinished(
        driver: Int, laps: [OpenF1Lap], at timestamp: Date, personalBest: TimeInterval?,
        estimatedLapSeconds: TimeInterval, inPit: Bool
    ) -> Bool {
        guard let finish, timestamp >= finish, participants?.contains(driver) != false,
              !laps.isEmpty else { return false }

        // Starting a cooldown lap proves the driver crossed the line. Its own
        // duration must never postpone or undo the flag for the flying lap.
        if laps.contains(where: { ($0.dateStart ?? .distantPast) >= finish && $0.isPitOutLap != true }) {
            return true
        }
        guard let lap = laps.last(where: { ($0.dateStart ?? .distantFuture) < finish }),
              let start = lap.dateStart else { return false }
        if inPit { return true }
        // Pit-out durations can include time spent in the garage.
        if lap.isPitOutLap != true, let duration = lap.lapDuration, duration.isFinite, duration > 0 {
            return timestamp >= start.addingTimeInterval(duration)
        }
        if let s1 = lap.durationSector1, let s2 = lap.durationSector2, let s3 = lap.durationSector3,
           s1 > 0, s2 > 0, s3 > 0 {
            return timestamp >= start.addingTimeInterval(s1 + s2 + s3)
        }
        // Missing final split and no following lap (e.g. HAD, Las Vegas Q3).
        // Estimate only the badge. Never award an estimated time on the board.
        let pace = personalBest ?? estimatedLapSeconds
        let known = [lap.durationSector1, lap.durationSector2, lap.durationSector3]
            .compactMap { $0 }.filter { $0 > 0 }.reduce(0, +)
        return timestamp >= start.addingTimeInterval(max(pace, known))
    }

    // FIA lap numbers can differ from OpenF1. Match the driver's published time instead.
    func deletedTimes(in messages: [OpenF1RaceControl], at timestamp: Date) -> [Int: Set<Int>] {
        var deleted: [Int: Set<Int>] = [:]
        for event in messages.filter({ $0.date >= start && $0.date <= timestamp }).sorted(by: { $0.date < $1.date }) {
            guard let match = event.message?.firstMatch(of: /CAR\s+(\d+).*?TIME (\d+):(\d\d)\.(\d{3}) (DELETED|REINSTATED)/),
                  let driver = Int(match.1), let minutes = Int(match.2),
                  let seconds = Int(match.3), let ms = Int(match.4) else { continue }
            let time = (minutes * 60 + seconds) * 1000 + ms
            if match.5 == "DELETED" { deleted[driver, default: []].insert(time) }
            else { deleted[driver]?.remove(time) }
        }
        return deleted
    }
}

/// Builds a rich `TimingSnapshot` at any playback or live timestamp from OpenF1 streams,
/// circuit centerline geometry, and the interpolated `TelemetryRingBuffer`.
public enum TimingSnapshotBuilder: Sendable {
    private static let sectorEpsilon: TimeInterval = 1e-6

    // OpenF1 supplies ordered colors but no individual segment crossing times.
    // Recompute from the replay clock so rewinding also hides future segments.
    private static func visibleMiniSectors(
        driverLaps: [OpenF1Lap], at timestamp: Date, estimatedLapSeconds: Double
    ) -> [[MiniSectorStatus]] {
        guard let lap = driverLaps.last, let start = lap.dateStart else { return [[], [], []] }
        let elapsed = timestamp.timeIntervalSince(start)
        let splits = [lap.durationSector1, lap.durationSector2, lap.durationSector3]
        let known = splits.compactMap { $0 }.filter { $0 > 0 && $0.isFinite }
        let remaining = (lap.lapDuration ?? estimatedLapSeconds) - known.reduce(0, +)
        let fallback = remaining > 0 ? remaining / Double(max(1, 3 - known.count)) : estimatedLapSeconds / 3
        var sectors = lap.decodedMiniSectors
        // F1 sends status changes. At the lap reset S1[0] can keep its value
        // while the remaining segments reset to zero. Only bridge consecutive
        // laps for this driver, and still hide the color until the split is due.
        if let first = lap.segmentsSector1, !first.isEmpty, first[0] == nil,
           sectors[0].dropFirst().contains(where: { $0 != .unknown }) {
            sectors[0][0] = .completed
            var expectedLap = lap.lapNumber - 1
            for prior in driverLaps.dropLast().reversed() {
                guard prior.lapNumber == expectedLap, prior.sessionKey == lap.sessionKey,
                      let codes = prior.segmentsSector1, codes.count == first.count else { break }
                if let code = codes[0] {
                    let status = MiniSectorStatus.from(segmentCode: code)
                    if status != .unknown { sectors[0][0] = status }
                    break
                }
                guard codes.dropFirst().contains(where: { ($0 ?? 0) > 0 }) else { break }
                expectedLap -= 1
            }
        }
        var sectorStart = 0.0
        for index in sectors.indices {
            let split = splits[index] ?? 0
            let duration = split > 0 && split.isFinite ? split : fallback
            let count = sectors[index].count
            for segment in sectors[index].indices {
                let end = sectorStart + duration * Double(segment + 1) / Double(count)
                if elapsed + sectorEpsilon < end {
                    sectors[index][segment] = .unknown
                }
            }
            sectorStart += duration
        }
        return sectors
    }

    public static func build(
        at timestamp: Date,
        drivers: [DriverInfo],
        laps: [OpenF1Lap],
        stints: [OpenF1Stint],
        pitStops: [OpenF1Pit],
        raceControl: [OpenF1RaceControl],
        circuit: CircuitLayout?,
        ringBuffer: TelemetryRingBuffer,
        positionHistory: [OpenF1Position] = [],
        replayIntervals: ReplayIntervals? = nil,
        retirementTimes: [Int: Date] = [:],
        qualifying: QualifyingPeriod? = nil,
        totalLapsOverride: Int? = nil,
        maxMessages: Int = 20
    ) -> TimingSnapshot {
        // 1. Filter laps started by `timestamp` (keep laps without dateStart for static fixtures).
        var lapsByDriver: [Int: [OpenF1Lap]] = [:]
        var maxLapInDataset = 0
        var validLapDurations: [TimeInterval] = []

        for lap in laps {
            maxLapInDataset = max(maxLapInDataset, lap.lapNumber)
            if let duration = lap.lapDuration, duration.isFinite, duration > 10.0, duration < 600.0 {
                validLapDurations.append(duration)
            }
            if let start = lap.dateStart, start > timestamp {
                continue
            }
            if let qualifying, (lap.dateStart ?? .distantPast) < qualifying.start { continue }
            lapsByDriver[lap.driverNumber, default: []].append(lap)
        }

        for key in lapsByDriver.keys {
            lapsByDriver[key]?.sort { $0.lapNumber < $1.lapNumber }
        }

        // 2. Compute session-best (purple) and per-driver personal-best (green) sectors & lap times.
        var sessionBestS1: TimeInterval?
        var sessionBestS2: TimeInterval?
        var sessionBestS3: TimeInterval?
        var personalBestS1: [Int: TimeInterval] = [:]
        var personalBestS2: [Int: TimeInterval] = [:]
        var personalBestS3: [Int: TimeInterval] = [:]
        var personalBestLap: [Int: TimeInterval] = [:]

        let deleted = qualifying?.deletedTimes(in: raceControl, at: timestamp) ?? [:]
        var lastLapTimes: [Int: TimeInterval] = [:]
        for (driverNumber, driverLaps) in lapsByDriver {
            for lap in driverLaps {
                if let s1 = lap.durationSector1, s1 > 0 {
                    sessionBestS1 = minOpt(sessionBestS1, s1)
                    personalBestS1[driverNumber] = minOpt(personalBestS1[driverNumber], s1)
                }
                if let s2 = lap.durationSector2, s2 > 0 {
                    sessionBestS2 = minOpt(sessionBestS2, s2)
                    personalBestS2[driverNumber] = minOpt(personalBestS2[driverNumber], s2)
                }
                if let s3 = lap.durationSector3, s3 > 0 {
                    sessionBestS3 = minOpt(sessionBestS3, s3)
                    personalBestS3[driverNumber] = minOpt(personalBestS3[driverNumber], s3)
                }
                if let lapDur = lap.lapDuration, lapDur > 0 {
                    if let qualifying {
                        guard lap.isPitOutLap != true, let start = lap.dateStart,
                              start < (qualifying.finish ?? .distantFuture),
                              start.addingTimeInterval(lapDur) <= timestamp,
                              lapDur.isFinite, lapDur < 86400,
                              deleted[driverNumber]?.contains(Int((lapDur * 1000).rounded())) != true
                        else { continue }
                    }
                    lastLapTimes[driverNumber] = lapDur
                    personalBestLap[driverNumber] = minOpt(personalBestLap[driverNumber], lapDur)
                }
            }
        }

        // 3. Precompute track arc-length table for fractional lap progress.
        let trackArc = TrackArcTable(points: circuit?.trackPoints ?? [])
        let estimatedLapSeconds = median(of: validLapDurations) ?? 90.0

        // 4. Index stints & pit stops up to `timestamp`.
        var stintsByDriver: [Int: [OpenF1Stint]] = [:]
        for stint in stints {
            stintsByDriver[stint.driverNumber, default: []].append(stint)
        }
        for key in stintsByDriver.keys {
            stintsByDriver[key]?.sort { $0.stintNumber < $1.stintNumber }
        }

        var pitCountsByDriver: [Int: Int] = [:]
        var driversCurrentlyInPit: Set<Int> = []
        for pit in pitStops where pit.date <= timestamp {
            pitCountsByDriver[pit.driverNumber, default: 0] += 1
            let pitWindow = max(pit.pitDuration ?? 20.0, 5.0)
            if timestamp <= pit.date.addingTimeInterval(pitWindow) {
                driversCurrentlyInPit.insert(pit.driverNumber)
            }
        }

        // 5. Gather per-driver timing inputs.
        struct DriverProgressRecord {
            let driverNumber: Int
            let lapNumber: Int
            let progressScore: Double
            let hasLapOrTrackData: Bool
            let lastLapTime: TimeInterval?
            let bestLapTime: TimeInterval?
            let isInPit: Bool
            let pitStops: Int
        }

        let orderedDriverNumbers: [Int]
        if !drivers.isEmpty {
            orderedDriverNumbers = drivers.map(\.driverNumber)
        } else {
            orderedDriverNumbers = Array(Set(lapsByDriver.keys).union(ringBuffer.driverNumbers)).sorted()
        }

        var progressRecords: [DriverProgressRecord] = []
        progressRecords.reserveCapacity(orderedDriverNumbers.count)

        var sectorTimesByDriver: [Int: DriverSectorTimes] = [:]
        var tireCompoundByDriver: [Int: TireInfo] = [:]
        var miniSectorsByDriver: [Int: [[MiniSectorStatus]]] = [:]
        var globalCurrentLap = 0

        for driverNumber in orderedDriverNumbers {
            let driverLaps = lapsByDriver[driverNumber] ?? []
            let activeLap = driverLaps.last
            let driverLapNumber = activeLap?.lapNumber ?? (driverLaps.isEmpty ? 0 : 1)
            globalCurrentLap = max(globalCurrentLap, driverLapNumber)

            // Sector times & purple/green/yellow statuses.
            let s1Lap = driverLaps.last(where: { ($0.durationSector1 ?? 0) > 0 })
            let s2Lap = driverLaps.last(where: { ($0.durationSector2 ?? 0) > 0 })
            let s3Lap = driverLaps.last(where: { ($0.durationSector3 ?? 0) > 0 })

            let s1 = s1Lap?.durationSector1
            let s2 = s2Lap?.durationSector2
            let s3 = s3Lap?.durationSector3

            sectorTimesByDriver[driverNumber] = DriverSectorTimes(
                s1: s1,
                s2: s2,
                s3: s3,
                s1Status: sectorStatus(value: s1, personalBest: personalBestS1[driverNumber], sessionBest: sessionBestS1),
                s2Status: sectorStatus(value: s2, personalBest: personalBestS2[driverNumber], sessionBest: sessionBestS2),
                s3Status: sectorStatus(value: s3, personalBest: personalBestS3[driverNumber], sessionBest: sessionBestS3)
            )

            miniSectorsByDriver[driverNumber] = visibleMiniSectors(
                driverLaps: driverLaps, at: timestamp, estimatedLapSeconds: estimatedLapSeconds
            )

            // Active tire compound & lap age.
            let effectiveLap = max(driverLapNumber, 1)
            if let driverStints = stintsByDriver[driverNumber],
               let stint = activeStint(from: driverStints, atLap: effectiveLap) {
                let startLap = stint.lapStart ?? effectiveLap
                let baseAge = stint.tyreAgeAtStart ?? 0
                let ageLaps = baseAge + max(0, effectiveLap - startLap)
                tireCompoundByDriver[driverNumber] = TireInfo(
                    compound: TireCompound.from(openF1Compound: stint.compound),
                    ageLaps: ageLaps,
                    stintNumber: stint.stintNumber
                )
            }

            // Track progress fraction for classification ordering & live gaps.
            let rawPos = ringBuffer.interpolatedPosition(for: driverNumber, at: timestamp)
            let validPos = rawPos.flatMap { TrackArcTable.isZeroPlaceholder($0) ? nil : $0 }
            let trackFraction: Double? = validPos.flatMap { trackArc.fraction(for: $0) }
            let completedLapBase = Double(max(driverLapNumber - 1, 0))
            let hasData = activeLap != nil || trackFraction != nil
            let progressScore: Double
            if let trackFraction {
                progressScore = completedLapBase + trackFraction
            } else if activeLap != nil {
                // Estimate fraction from elapsed time in current lap if position unavailable.
                if let start = activeLap?.dateStart {
                    let elapsed = max(0, timestamp.timeIntervalSince(start))
                    progressScore = completedLapBase + min(elapsed / estimatedLapSeconds, 0.999)
                } else {
                    progressScore = completedLapBase
                }
            } else {
                progressScore = -1.0
            }

            let lastLapTime = lastLapTimes[driverNumber]
            let pitOutNow = (activeLap?.isPitOutLap == true) &&
                (activeLap?.dateStart.map { timestamp.timeIntervalSince($0) < 12.0 } ?? false)
            let isInPit = driversCurrentlyInPit.contains(driverNumber) || pitOutNow

            progressRecords.append(
                DriverProgressRecord(
                    driverNumber: driverNumber,
                    lapNumber: driverLapNumber,
                    progressScore: progressScore,
                    hasLapOrTrackData: hasData,
                    lastLapTime: lastLapTime,
                    bestLapTime: personalBestLap[driverNumber],
                    isInPit: isInPit,
                    pitStops: pitCountsByDriver[driverNumber] ?? 0
                )
            )
        }

        // 6. Sort classification P1..PN and compute gaps/intervals.
        // Position is a sparse change feed. Reconstruct as of the playhead even after a backward seek.
        var latest: [Int: OpenF1Position] = [:]
        for update in positionHistory where update.date <= timestamp && update.position > 0 {
            if let previous = latest[update.driverNumber], previous.date > update.date { continue }
            latest[update.driverNumber] = update
        }
        let sortedRecords = progressRecords.sorted { lhs, rhs in
            let left = latest[lhs.driverNumber]?.position ?? Int.max
            let right = latest[rhs.driverNumber]?.position ?? Int.max
            if left != right { return left < right }
            if qualifying != nil {
                let a = lhs.bestLapTime ?? .infinity
                let b = rhs.bestLapTime ?? .infinity
                return a == b ? lhs.driverNumber < rhs.driverNumber : a < b
            }
            if lhs.hasLapOrTrackData != rhs.hasLapOrTrackData {
                return lhs.hasLapOrTrackData && !rhs.hasLapOrTrackData
            }
            if abs(lhs.progressScore - rhs.progressScore) > 1e-6 {
                return lhs.progressScore > rhs.progressScore
            }
            if let lBest = lhs.bestLapTime, let rBest = rhs.bestLapTime, abs(lBest - rBest) > 1e-6 {
                return lBest < rBest
            }
            return lhs.driverNumber < rhs.driverNumber
        }

        // 7. Reconstruct global flag status, per-marshal-sector flags, chequered timestamp, and recent FIA messages.
        let (globalFlag, sectorFlags, recentMessages, chequeredAt) = evaluateRaceControl(
            raceControl,
            at: timestamp,
            circuit: circuit,
            maxMessages: maxMessages
        )

        var positions: [DriverTimingEntry] = []
        positions.reserveCapacity(sortedRecords.count)
        var intervals: [Int: TimeInterval?] = [:]
        intervals.reserveCapacity(sortedRecords.count)

        let fastest = personalBestLap.values.min()
        let leaderProgress = sortedRecords.first?.progressScore ?? 0

        for (index, record) in sortedRecords.enumerated() {
            let posNumber = index + 1
            let gapText: String
            let intervalText: String
            let intervalSeconds: TimeInterval?

            if qualifying != nil {
                if let best = record.bestLapTime, let fastest {
                    gapText = best == fastest ? TimingFormatter.formatLapTime(best)
                        : TimingFormatter.formatInterval(best - fastest)
                } else {
                    gapText = "—"
                }
                intervalText = "—"
                intervalSeconds = nil
            } else if index == 0 {
                gapText = "LEADER"
                intervalText = "—"
                intervalSeconds = nil
            } else if let replayIntervals {
                let sample = replayIntervals.latest(for: record.driverNumber, at: timestamp)
                // Don't carry a gap across a change of leader or an interval across a pass.
                let driverChange = latest[record.driverNumber]?.date ?? .distantPast
                let leaderChange = latest[sortedRecords[0].driverNumber]?.date ?? .distantPast
                let aheadChange = latest[sortedRecords[index - 1].driverNumber]?.date ?? .distantPast
                let gap = sample.flatMap { $0.date >= max(driverChange, leaderChange) ? $0.gapToLeader : nil }
                let interval = sample.flatMap { $0.date >= max(driverChange, aheadChange) ? $0.interval : nil }
                gapText = gap?.display ?? "—"
                intervalText = interval?.display ?? "—"
                intervalSeconds = interval?.seconds
            } else if !record.hasLapOrTrackData {
                gapText = "—"
                intervalText = "—"
                intervalSeconds = nil
            } else {
                let lapDeltaFromLeader = max(0, leaderProgress - record.progressScore)
                if lapDeltaFromLeader >= 1.0 {
                    let lapsDown = Int(floor(lapDeltaFromLeader))
                    gapText = "+\(lapsDown) LAP\(lapsDown == 1 ? "" : "S")"
                } else {
                    let gapSec = lapDeltaFromLeader * estimatedLapSeconds
                    gapText = TimingFormatter.formatInterval(gapSec)
                }

                let aheadProgress = sortedRecords[index - 1].progressScore
                let lapDeltaFromAhead = max(0, aheadProgress - record.progressScore)
                if lapDeltaFromAhead >= 1.0 {
                    let lapsBehind = Int(floor(lapDeltaFromAhead))
                    intervalText = "+\(lapsBehind) LAP\(lapsBehind == 1 ? "" : "S")"
                    intervalSeconds = nil
                } else {
                    let sec = lapDeltaFromAhead * estimatedLapSeconds
                    intervalText = TimingFormatter.formatInterval(sec)
                    intervalSeconds = sec
                }
            }

            let isRetired = retirementTimes[record.driverNumber].map { $0 <= timestamp } ?? false
            let isFinished: Bool = {
                guard !isRetired else { return false }
                let allDriverLaps = lapsByDriver[record.driverNumber] ?? []
                if let qualifying {
                    return qualifying.hasFinished(
                        driver: record.driverNumber, laps: allDriverLaps, at: timestamp,
                        personalBest: record.bestLapTime, estimatedLapSeconds: estimatedLapSeconds,
                        inPit: driversCurrentlyInPit.contains(record.driverNumber)
                    )
                }
                guard let chequeredAt else { return false }
                // Check whether the driver completed a lap at or after the chequered flag fell.
                for lap in allDriverLaps.reversed() {
                    guard let start = lap.dateStart else { continue }
                    let dur: TimeInterval? = {
                        if let d = lap.lapDuration, d.isFinite, d > 10.0 { return d }
                        let s1 = lap.durationSector1 ?? 0
                        let s2 = lap.durationSector2 ?? 0
                        let s3 = lap.durationSector3 ?? 0
                        if s1 > 0 && s2 > 0 && s3 > 0 { return s1 + s2 + s3 }
                        return nil
                    }()
                    guard let dur else { continue }
                    let finishTime = start.addingTimeInterval(dur)
                    if finishTime >= chequeredAt.addingTimeInterval(-2.0) {
                        return timestamp >= finishTime
                    }
                    // Earlier laps completed before the chequered flag; stop scanning if far behind.
                    if finishTime < chequeredAt.addingTimeInterval(-estimatedLapSeconds * 1.5) {
                        break
                    }
                }
                // Drivers waiting in the garage are finished once the chequered flag falls.
                if record.isInPit && timestamp >= chequeredAt {
                    return true
                }
                // Safety fallback if a driver's final lap duration is missing from OpenF1.
                return timestamp >= chequeredAt.addingTimeInterval(max(estimatedLapSeconds * 1.25, 110.0))
            }()

            intervals[record.driverNumber] = intervalSeconds
            positions.append(
                DriverTimingEntry(
                    driverNumber: record.driverNumber,
                    position: posNumber,
                    gapToLeader: gapText,
                    intervalText: intervalText,
                    lastLapTime: record.lastLapTime,
                    bestLapTime: record.bestLapTime,
                    isInPit: record.isInPit,
                    isRetired: isRetired,
                    isFinished: isFinished,
                    pitStops: record.pitStops
                )
            )
        }

        let maxStintLapEnd = stints.compactMap(\.lapEnd).max() ?? 0
        let totalLaps = totalLapsOverride ?? max(globalCurrentLap, max(maxLapInDataset, maxStintLapEnd))

        return TimingSnapshot(
            qualifyingPhase: qualifying?.name,
            qualifyingParticipants: qualifying?.participants,
            timestamp: timestamp,
            lapNumber: globalCurrentLap,
            totalLaps: totalLaps,
            positions: positions,
            intervals: intervals,
            sectorTimes: sectorTimesByDriver,
            tireCompound: tireCompoundByDriver,
            miniSectors: miniSectorsByDriver,
            flagStatus: globalFlag,
            sectorFlags: sectorFlags,
            activeMessages: recentMessages
        )
    }

    // MARK: - Helpers

    private static func evaluateRaceControl(
        _ messages: [OpenF1RaceControl],
        at timestamp: Date,
        circuit: CircuitLayout?,
        maxMessages: Int
    ) -> (TrackFlagStatus, [Int: TrackFlagStatus], [RaceControlMessage], Date?) {
        var sectorFlags: [Int: TrackFlagStatus] = [:]
        if let sectors = circuit?.marshalSectors {
            for sector in sectors {
                sectorFlags[sector.number] = .green
            }
        }

        let visibleChronological = messages
            .filter { $0.date <= timestamp }
            .sorted { $0.date < $1.date }

        var globalFlag: TrackFlagStatus = .green
        var chequeredAt: Date?

        for msg in visibleChronological {
            let rawFlag = (msg.flag ?? "").uppercased()
            let upperCat = (msg.category ?? "").uppercased()
            let upperScope = (msg.scope ?? "").uppercased()
            let upperText = (msg.message ?? "").uppercased()

            let isFlagRelevant = !rawFlag.isEmpty
                || upperCat.contains("SAFETYCAR")
                || upperCat.contains("FLAG")
                || upperCat.contains("SESSIONSTATUS")
                || upperText.contains("SAFETY CAR")
                || upperText.contains("VIRTUAL SAFETY CAR")
                || upperText.contains("VSC")
                || upperText.contains("GREEN LIGHT")
                || upperText.contains("TRACK CLEAR")
                || upperText.contains("RED FLAG")
                || upperText.contains("SESSION ABORTED")
                || upperText.contains("RACE SUSPENDED")
                || upperText.contains("SESSION STARTED")
                || upperText.contains("CHEQUERED FLAG")
                || upperText.contains("CHECKERED FLAG")

            guard isFlagRelevant else { continue }

            let isStewardOrNote = upperText.contains("INFRINGEMENT")
                || upperText.contains("NOTED")
                || upperText.contains("INVESTIGATION")
                || upperText.contains("PENALTY")
                || upperText.contains("NO FURTHER")
            if isStewardOrNote { continue }

            let parsed = TrackFlagStatus.from(openF1Flag: msg.flag, category: msg.category, message: msg.message)
            let isClearMessage = rawFlag.contains("CLEAR")
                || rawFlag == "GREEN"
                || upperText.contains("GREEN LIGHT")
                || upperText.contains("TRACK CLEAR")
                || (globalFlag == .red && upperText.contains("SESSION STARTED"))

            // Sector-scoped flag (must not overwrite unrelated global states like Safety Car).
            if upperScope == "SECTOR" || msg.sector != nil {
                if let sectorNumber = msg.sector {
                    if isClearMessage {
                        sectorFlags[sectorNumber] = .green
                    } else if parsed == .yellow || parsed == .doubleYellow || parsed == .red {
                        sectorFlags[sectorNumber] = parsed
                    }
                }
                continue
            }

            // Track-wide / global flag transitions.
            if upperText.contains("VSC ENDING") || upperText.contains("VIRTUAL SAFETY CAR ENDING") {
                globalFlag = .green
                chequeredAt = nil
            } else if upperText.contains("SAFETY CAR IN THIS LAP") {
                globalFlag = .yellow
                chequeredAt = nil
            } else if isClearMessage {
                globalFlag = .green
                chequeredAt = nil
                for key in sectorFlags.keys {
                    sectorFlags[key] = .green
                }
            } else if parsed == .chequered {
                globalFlag = .chequered
                if chequeredAt == nil {
                    chequeredAt = msg.date
                }
            } else if parsed == .red
                || parsed == .safetyCar
                || parsed == .virtualSafetyCar
                || parsed == .yellow
                || parsed == .doubleYellow {
                // Once the chequered flag has waved, ignore stray post-race flags until an explicit clear/green.
                if globalFlag == .chequered { continue }
                globalFlag = parsed
            }
        }

        let recentMessages = visibleChronological
            .reversed()
            .prefix(max(maxMessages, 0))
            .map { $0.toRaceControlMessage() }

        return (globalFlag, sectorFlags, Array(recentMessages), chequeredAt)
    }

    private static func activeStint(from sortedStints: [OpenF1Stint], atLap lap: Int) -> OpenF1Stint? {
        if let exact = sortedStints.last(where: { stint in
            let start = stint.lapStart ?? 1
            if let end = stint.lapEnd {
                return lap >= start && lap <= end
            }
            return lap >= start
        }) {
            return exact
        }
        return sortedStints.last(where: { ($0.lapStart ?? 1) <= lap }) ?? sortedStints.first
    }

    private static func sectorStatus(
        value: TimeInterval?,
        personalBest: TimeInterval?,
        sessionBest: TimeInterval?
    ) -> SectorStatus {
        guard let value, value > 0 else { return .none }
        if let sessionBest, value <= sessionBest + sectorEpsilon {
            return .purple
        }
        if let personalBest, value <= personalBest + sectorEpsilon {
            return .green
        }
        return .yellow
    }

    private static func minOpt(_ a: TimeInterval?, _ b: TimeInterval) -> TimeInterval {
        guard let a else { return b }
        return min(a, b)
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

// MARK: - Closed-Loop Arc-Length Lookup

struct TrackArcTable {
    let points: [SIMD2<Float>]
    let cumulative: [Double]
    let totalLength: Double

    init(points: [SIMD3<Float>]) {
        guard points.count >= 2 else {
            self.points = []
            self.cumulative = []
            self.totalLength = 0
            return
        }

        let xy = points.map { SIMD2<Float>($0.x, $0.y) }
        var cum = Array(repeating: 0.0, count: xy.count)
        var total = 0.0
        for i in 1..<xy.count {
            total += Double(simd_distance(xy[i - 1], xy[i]))
            cum[i] = total
        }
        total += Double(simd_distance(xy[xy.count - 1], xy[0]))

        self.points = xy
        self.cumulative = cum
        self.totalLength = total
    }

    func fraction(for rawPoint: SIMD3<Float>) -> Double? {
        let count = points.count
        guard count >= 2, totalLength > 1e-4 else { return nil }
        let p = SIMD2<Float>(rawPoint.x, rawPoint.y)

        var bestDistSq = Float.greatestFiniteMagnitude
        var bestArc = 0.0

        // Project `p` continuously onto each closed-loop segment for jitter-free arc fraction.
        for i in 0..<count {
            let next = (i + 1) % count
            let a = points[i]
            let b = points[next]
            let ab = b - a
            let abLenSq = simd_length_squared(ab)
            let t: Float
            if abLenSq > 1e-6 {
                t = min(max(simd_dot(p - a, ab) / abLenSq, 0.0), 1.0)
            } else {
                t = 0.0
            }
            let closest = a + ab * t
            let d = p - closest
            let d2 = simd_length_squared(d)
            if d2 < bestDistSq {
                bestDistSq = d2
                let segStart = cumulative[i]
                let segEnd = (next == 0) ? totalLength : cumulative[next]
                bestArc = segStart + (segEnd - segStart) * Double(t)
            }
        }
        return min(max(bestArc / totalLength, 0.0), 0.999999)
    }

    static func isZeroPlaceholder(_ point: SIMD3<Float>) -> Bool {
        abs(point.x) < 1e-3 && abs(point.y) < 1e-3 && abs(point.z) < 1e-3
    }
}

/// Interpolates a raw 3D point along a closed circuit polyline given a normalized lap fraction `[0, 1)`.
struct TrackPositionInterpolator {
    let points: [SIMD3<Float>]
    let cumulative: [Double]
    let totalLength: Double

    init(points: [SIMD3<Float>]) {
        guard points.count >= 2 else {
            self.points = []
            self.cumulative = []
            self.totalLength = 0
            return
        }
        var cum = Array(repeating: 0.0, count: points.count + 1)
        var total = 0.0
        for i in 1..<points.count {
            let dx = Double(points[i].x - points[i - 1].x)
            let dy = Double(points[i].y - points[i - 1].y)
            total += sqrt(dx * dx + dy * dy)
            cum[i] = total
        }
        let dx = Double(points[0].x - points[points.count - 1].x)
        let dy = Double(points[0].y - points[points.count - 1].y)
        total += sqrt(dx * dx + dy * dy)
        cum[points.count] = total

        self.points = points
        self.cumulative = cum
        self.totalLength = total
    }

    func position(atFraction fraction: Double) -> SIMD3<Float>? {
        guard points.count >= 2, totalLength > 1e-4 else { return nil }
        let mod = fraction.truncatingRemainder(dividingBy: 1.0)
        let wrapped = mod < 0 ? mod + 1.0 : mod
        let targetDist = wrapped * totalLength

        var low = 0
        var high = points.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if cumulative[mid] <= targetDist {
                low = mid
            } else {
                high = mid - 1
            }
        }
        let segStart = cumulative[low]
        let segEnd = cumulative[low + 1]
        let segLen = max(segEnd - segStart, 1e-6)
        let t = Float(min(max((targetDist - segStart) / segLen, 0.0), 1.0))
        let a = points[low]
        let b = points[(low + 1) % points.count]
        return a + (b - a) * t
    }
}
