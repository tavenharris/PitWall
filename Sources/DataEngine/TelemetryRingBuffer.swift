import Foundation
import PitWallShared
import simd

/// Thread-safe, bounded, time-indexed ring buffer storing per-driver location and car telemetry streams.
///
/// Designed for 90fps RealityKit sampling:
/// - `interpolatedPosition(for:at:)` runs O(log n) binary search under an `NSLock` with zero allocations.
/// - Uses centripetal Catmull-Rom cubic spline interpolation when 4 bracketing samples exist within a `< 3.0s`
///   gap, falling back cleanly to linear interpolation near edges, sparse gaps, or stationary points.
public final class TelemetryRingBuffer: @unchecked Sendable {
    public static let defaultMaxSamplesPerDriver = 4500
    public static let maxSplineGapSeconds: TimeInterval = 3.0

    private struct LocationEntry {
        let timestamp: Date
        let t: TimeInterval
        let position: SIMD3<Float>
    }

    private struct CarDataEntry {
        let timestamp: Date
        let t: TimeInterval
        let speed: Int
        let gear: Int
        let throttle: Int
        let brake: Int
        let drs: Int
        let rpm: Int
    }

    public let maxSamplesPerDriver: Int
    public let maxRetentionSeconds: TimeInterval?

    private let lock = NSLock()
    private var prunedBefore: Date?

    /// Latest retained boundary among streams that actually dropped samples.
    var retentionBoundary: Date? {
        lock.lock()
        defer { lock.unlock() }
        return prunedBefore
    }

    private var locationStreams: [Int: [LocationEntry]] = [:]
    private var carDataStreams: [Int: [CarDataEntry]] = [:]

    public init(
        maxSamplesPerDriver: Int = TelemetryRingBuffer.defaultMaxSamplesPerDriver,
        maxRetentionSeconds: TimeInterval? = nil
    ) {
        self.maxSamplesPerDriver = max(maxSamplesPerDriver, 2)
        if let maxRetentionSeconds, maxRetentionSeconds > 0 {
            self.maxRetentionSeconds = maxRetentionSeconds
        } else {
            self.maxRetentionSeconds = nil
        }
    }

    // MARK: - Mutation

    public func appendLocation(driverNumber: Int, timestamp: Date, position: SIMD3<Float>) {
        let entry = LocationEntry(
            timestamp: timestamp,
            t: timestamp.timeIntervalSinceReferenceDate,
            position: position
        )
        lock.lock()
        var stream = locationStreams[driverNumber] ?? []
        insertSorted(entry, into: &stream, time: \.t)
        prune(&stream, time: \.t)
        locationStreams[driverNumber] = stream
        lock.unlock()
    }

    public func appendLocation(_ sample: OpenF1Location) {
        appendLocation(driverNumber: sample.driverNumber, timestamp: sample.date, position: sample.position)
    }

    public func appendLocations(_ samples: [OpenF1Location]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        for sample in samples {
            let entry = LocationEntry(
                timestamp: sample.date,
                t: sample.date.timeIntervalSinceReferenceDate,
                position: sample.position
            )
            insertSorted(entry, into: &locationStreams[sample.driverNumber, default: []], time: \.t)
        }
        for key in locationStreams.keys {
            if var stream = locationStreams[key] {
                prune(&stream, time: \.t)
                locationStreams[key] = stream
            }
        }
        lock.unlock()
    }

    public func appendCarData(
        driverNumber: Int,
        timestamp: Date,
        speed: Int,
        gear: Int,
        throttle: Int,
        brake: Int,
        drs: Int,
        rpm: Int = 0
    ) {
        let entry = CarDataEntry(
            timestamp: timestamp,
            t: timestamp.timeIntervalSinceReferenceDate,
            speed: speed,
            gear: gear,
            throttle: throttle,
            brake: brake,
            drs: drs,
            rpm: rpm
        )
        lock.lock()
        var stream = carDataStreams[driverNumber] ?? []
        insertSorted(entry, into: &stream, time: \.t)
        prune(&stream, time: \.t)
        carDataStreams[driverNumber] = stream
        lock.unlock()
    }

    public func appendCarData(_ sample: OpenF1CarData) {
        appendCarData(
            driverNumber: sample.driverNumber,
            timestamp: sample.date,
            speed: sample.speed,
            gear: sample.nGear,
            throttle: sample.throttle,
            brake: sample.brake,
            drs: sample.drs,
            rpm: sample.rpm
        )
    }

    public func appendCarData(_ samples: [OpenF1CarData]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        for sample in samples {
            let entry = CarDataEntry(
                timestamp: sample.date,
                t: sample.date.timeIntervalSinceReferenceDate,
                speed: sample.speed,
                gear: sample.nGear,
                throttle: sample.throttle,
                brake: sample.brake,
                drs: sample.drs,
                rpm: sample.rpm
            )
            insertSorted(entry, into: &carDataStreams[sample.driverNumber, default: []], time: \.t)
        }
        for key in carDataStreams.keys {
            if var stream = carDataStreams[key] {
                prune(&stream, time: \.t)
                carDataStreams[key] = stream
            }
        }
        lock.unlock()
    }

    public func appendFrame(_ frame: TelemetryFrame) {
        let t = frame.timestamp.timeIntervalSinceReferenceDate
        let locEntry = LocationEntry(timestamp: frame.timestamp, t: t, position: frame.position)
        let carEntry = CarDataEntry(
            timestamp: frame.timestamp,
            t: t,
            speed: frame.speed,
            gear: frame.gear,
            throttle: frame.throttle,
            brake: frame.brake,
            drs: frame.drs,
            rpm: frame.rpm
        )
        lock.lock()
        var locStream = locationStreams[frame.driverNumber] ?? []
        insertSorted(locEntry, into: &locStream, time: \.t)
        prune(&locStream, time: \.t)
        locationStreams[frame.driverNumber] = locStream

        var carStream = carDataStreams[frame.driverNumber] ?? []
        insertSorted(carEntry, into: &carStream, time: \.t)
        prune(&carStream, time: \.t)
        carDataStreams[frame.driverNumber] = carStream
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        prunedBefore = nil
        locationStreams.removeAll(keepingCapacity: false)
        carDataStreams.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    // MARK: - Introspection

    public func sampleCount(for driverNumber: Int) -> Int {
        lock.lock()
        let count = locationStreams[driverNumber]?.count ?? 0
        lock.unlock()
        return count
    }

    public func carDataSampleCount(for driverNumber: Int) -> Int {
        lock.lock()
        let count = carDataStreams[driverNumber]?.count ?? 0
        lock.unlock()
        return count
    }

    public var driverNumbers: [Int] {
        lock.lock()
        let keys = Set(locationStreams.keys).union(carDataStreams.keys)
        lock.unlock()
        return keys.sorted()
    }

    public var timeRange: ClosedRange<Date>? {
        lock.lock()
        var minDate: Date?
        var maxDate: Date?

        for stream in locationStreams.values {
            if let first = stream.first?.timestamp {
                minDate = minDate.map { min($0, first) } ?? first
            }
            if let last = stream.last?.timestamp {
                maxDate = maxDate.map { max($0, last) } ?? last
            }
        }
        for stream in carDataStreams.values {
            if let first = stream.first?.timestamp {
                minDate = minDate.map { min($0, first) } ?? first
            }
            if let last = stream.last?.timestamp {
                maxDate = maxDate.map { max($0, last) } ?? last
            }
        }
        lock.unlock()

        guard let minDate, let maxDate else { return nil }
        return minDate...maxDate
    }

    // MARK: - Interpolation Queries

    /// Returns a smoothly interpolated raw `(x, y, z)` position using centripetal Catmull-Rom cubic
    /// spline interpolation when 4 tight samples bracket `timestamp`, otherwise linear interpolation.
    public func interpolatedPosition(for driverNumber: Int, at timestamp: Date) -> SIMD3<Float>? {
        lock.lock()
        defer { lock.unlock() }
        guard let stream = locationStreams[driverNumber] else { return nil }
        return Self.interpolatePositionLocked(in: stream, at: timestamp.timeIntervalSinceReferenceDate)
    }

    /// Test consecutive recorded XY samples against a finite, directional finish line.
    /// OpenF1 coordinates are in decimetres. Reject pit-lane passes and telemetry jumps.
    func crossedFinishLine(
        driver: Int, from flag: Date, through playhead: Date,
        line: SIMD2<Float>, forward: SIMD2<Float>
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let stream = locationStreams[driver], stream.count >= 2 else { return false }
        let start = Self.bracketingIndex(in: stream, at: flag.timeIntervalSinceReferenceDate, time: \.t)
        for i in (start + 1)..<stream.count {
            let a = stream[i - 1], b = stream[i]
            if b.timestamp > playhead { break }
            let dt = b.t - a.t
            guard dt > 0, dt <= 1.5,
                  !TrackArcTable.isZeroPlaceholder(a.position),
                  !TrackArcTable.isZeroPlaceholder(b.position) else { continue }
            let p = SIMD2(a.position.x, a.position.y) - line
            let q = SIMD2(b.position.x, b.position.y) - line
            let before = simd_dot(p, forward), after = simd_dot(q, forward)
            guard before < 0, after >= 0, simd_distance(p, q) <= Float(dt) * 1200 + 50 else { continue }
            let fraction = -before / (after - before)
            if simd_length(p + (q - p) * fraction) <= 120,
               a.timestamp.addingTimeInterval(dt * Double(fraction)) >= flag {
                return true
            }
        }
        return false
    }

    /// Combines interpolated position and interpolated/nearest car telemetry into a `TelemetryFrame`.
    public func frame(for driverNumber: Int, at timestamp: Date) -> TelemetryFrame? {
        let targetT = timestamp.timeIntervalSinceReferenceDate
        lock.lock()
        defer { lock.unlock() }

        let locStream = locationStreams[driverNumber]
        let carStream = carDataStreams[driverNumber]
        let hasLoc = (locStream?.isEmpty == false)
        let hasCar = (carStream?.isEmpty == false)
        guard hasLoc || hasCar else { return nil }

        let position = locStream.flatMap { Self.interpolatePositionLocked(in: $0, at: targetT) } ?? .zero
        if let carStream, let car = Self.interpolateCarDataLocked(in: carStream, at: targetT) {
            return TelemetryFrame(
                timestamp: timestamp,
                driverNumber: driverNumber,
                position: position,
                speed: car.speed,
                gear: car.gear,
                throttle: car.throttle,
                brake: car.brake,
                drs: car.drs,
                rpm: car.rpm
            )
        }

        return TelemetryFrame(
            timestamp: timestamp,
            driverNumber: driverNumber,
            position: position,
            speed: 0,
            gear: 0,
            throttle: 0,
            brake: 0,
            drs: 0,
            rpm: 0
        )
    }

    /// Returns interpolated telemetry frames for all buffered drivers at `timestamp`.
    public func frames(at timestamp: Date) -> [Int: TelemetryFrame] {
        let targetT = timestamp.timeIntervalSinceReferenceDate
        lock.lock()
        defer { lock.unlock() }

        let allDrivers = Set(locationStreams.keys).union(carDataStreams.keys)
        var result: [Int: TelemetryFrame] = [:]
        result.reserveCapacity(allDrivers.count)

        for driverNumber in allDrivers {
            let locStream = locationStreams[driverNumber]
            let carStream = carDataStreams[driverNumber]
            let position = locStream.flatMap { Self.interpolatePositionLocked(in: $0, at: targetT) } ?? .zero
            if let carStream, let car = Self.interpolateCarDataLocked(in: carStream, at: targetT) {
                result[driverNumber] = TelemetryFrame(
                    timestamp: timestamp,
                    driverNumber: driverNumber,
                    position: position,
                    speed: car.speed,
                    gear: car.gear,
                    throttle: car.throttle,
                    brake: car.brake,
                    drs: car.drs,
                    rpm: car.rpm
                )
            } else if locStream?.isEmpty == false {
                result[driverNumber] = TelemetryFrame(
                    timestamp: timestamp,
                    driverNumber: driverNumber,
                    position: position,
                    speed: 0,
                    gear: 0,
                    throttle: 0,
                    brake: 0,
                    drs: 0,
                    rpm: 0
                )
            }
        }
        return result
    }

    /// Returns downsampled telemetry frames for `driverNumber` across `start...end`.
    public func frames(
        for driverNumber: Int,
        from start: Date,
        to end: Date,
        maxPoints: Int = 180
    ) -> [TelemetryFrame] {
        guard end >= start else { return [] }
        let startT = start.timeIntervalSinceReferenceDate
        let endT = end.timeIntervalSinceReferenceDate
        let limit = max(maxPoints, 2)

        lock.lock()
        defer { lock.unlock() }
        guard let carStream = carDataStreams[driverNumber], !carStream.isEmpty else { return [] }

        // Binary search first index with t >= startT.
        var low = 0
        var high = carStream.count
        while low < high {
            let mid = (low + high) / 2
            if carStream[mid].t < startT {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let firstIdx = low
        var lastIdx = firstIdx
        while lastIdx < carStream.count && carStream[lastIdx].t <= endT {
            lastIdx += 1
        }
        let sliceCount = lastIdx - firstIdx
        guard sliceCount > 0 else { return [] }

        let stride = sliceCount > limit ? Double(sliceCount - 1) / Double(limit - 1) : 1.0
        let count = sliceCount > limit ? limit : sliceCount
        var result: [TelemetryFrame] = []
        result.reserveCapacity(count)

        for i in 0..<count {
            let idx = sliceCount > limit
                ? firstIdx + min(sliceCount - 1, Int((Double(i) * stride).rounded()))
                : firstIdx + i
            let e = carStream[idx]
            result.append(
                TelemetryFrame(
                    timestamp: e.timestamp,
                    driverNumber: driverNumber,
                    position: .zero,
                    speed: e.speed,
                    gear: e.gear,
                    throttle: e.throttle,
                    brake: e.brake,
                    drs: e.drs,
                    rpm: e.rpm
                )
            )
        }
        return result
    }

    /// Emits frames at `referenceNow + delayOffsetSeconds` (e.g., `-45.0` emits frames 45s in the past).
    public func emittedFrames(
        referenceNow: Date,
        delayOffsetSeconds: TimeInterval
    ) -> [Int: TelemetryFrame] {
        let target = referenceNow.addingTimeInterval(delayOffsetSeconds)
        return frames(at: target)
    }

    // MARK: - Private Sorted Storage Helpers

    private func insertSorted<T>(
        _ entry: T,
        into array: inout [T],
        time keyPath: KeyPath<T, TimeInterval>
    ) {
        let entryT = entry[keyPath: keyPath]
        if let last = array.last {
            let lastT = last[keyPath: keyPath]
            if entryT > lastT {
                array.append(entry)
                return
            } else if abs(entryT - lastT) < 1e-6 {
                array[array.count - 1] = entry
                return
            }
        } else {
            array.append(entry)
            return
        }

        // Out-of-order insertion via binary search.
        var low = 0
        var high = array.count
        while low < high {
            let mid = (low + high) / 2
            let midT = array[mid][keyPath: keyPath]
            if midT < entryT {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if low < array.count && abs(array[low][keyPath: keyPath] - entryT) < 1e-6 {
            array[low] = entry
        } else {
            array.insert(entry, at: low)
        }
    }

    private func prune<T>(
        _ array: inout [T],
        time keyPath: KeyPath<T, TimeInterval>
    ) {
        let originalCount = array.count
        if let maxRetentionSeconds, let newest = array.last?[keyPath: keyPath] {
            let cutoff = newest - maxRetentionSeconds
            var dropCount = 0
            while dropCount < array.count && array[dropCount][keyPath: keyPath] < cutoff {
                dropCount += 1
            }
            if dropCount > 0 {
                array.removeFirst(dropCount)
            }
        }

        if array.count > maxSamplesPerDriver {
            array.removeFirst(array.count - maxSamplesPerDriver)
        }
        if array.count < originalCount, let first = array.first {
            let boundary = Date(timeIntervalSinceReferenceDate: first[keyPath: keyPath])
            prunedBefore = max(prunedBefore ?? boundary, boundary)
        }
    }

    /// Returns largest index `i` such that `array[i].t <= targetT`. Caller must ensure `array.count >= 2`
    /// and `array.first!.t < targetT < array.last!.t`.
    private static func bracketingIndex<T>(
        in array: [T],
        at targetT: TimeInterval,
        time keyPath: KeyPath<T, TimeInterval>
    ) -> Int {
        var low = 0
        var high = array.count - 1
        while low + 1 < high {
            let mid = (low + high) / 2
            if array[mid][keyPath: keyPath] <= targetT {
                low = mid
            } else {
                high = mid
            }
        }
        return low
    }

    private static func interpolatePositionLocked(
        in stream: [LocationEntry],
        at targetT: TimeInterval
    ) -> SIMD3<Float>? {
        guard !stream.isEmpty else { return nil }
        if stream.count == 1 { return stream[0].position }
        if targetT <= stream[0].t { return stream[0].position }
        if targetT >= stream[stream.count - 1].t { return stream[stream.count - 1].position }

        let i = bracketingIndex(in: stream, at: targetT, time: \.t)
        let e1 = stream[i]
        let e2 = stream[i + 1]
        let dt = e2.t - e1.t
        guard dt > 1e-6 else { return e1.position }

        let u = Float(min(max((targetT - e1.t) / dt, 0.0), 1.0))

        // Attempt centripetal Catmull-Rom cubic spline when 4 samples tightly bracket targetT.
        if i >= 1 && i + 2 < stream.count {
            let e0 = stream[i - 1]
            let e3 = stream[i + 2]
            let gap01 = e1.t - e0.t
            let gap12 = e2.t - e1.t
            let gap23 = e3.t - e2.t

            if gap01 > 1e-4 && gap01 < maxSplineGapSeconds &&
               gap12 > 1e-4 && gap12 < maxSplineGapSeconds &&
               gap23 > 1e-4 && gap23 < maxSplineGapSeconds {
                let p0 = e0.position
                let p1 = e1.position
                let p2 = e2.position
                let p3 = e3.position

                let d01 = simd_distance(p0, p1)
                let d12 = simd_distance(p1, p2)
                let d23 = simd_distance(p2, p3)

                if d01 > 1e-4 && d12 > 1e-4 && d23 > 1e-4 {
                    return centripetalCatmullRom(p0: p0, p1: p1, p2: p2, p3: p3, u: u)
                }
            }
        }

        // Fallback: linear interpolation.
        return e1.position + (e2.position - e1.position) * u
    }

    /// Barry-Goldman evaluation of centripetal Catmull-Rom spline (`alpha = 0.5`).
    /// Prevents cusps and self-intersections on tight hairpins.
    private static func centripetalCatmullRom(
        p0: SIMD3<Float>,
        p1: SIMD3<Float>,
        p2: SIMD3<Float>,
        p3: SIMD3<Float>,
        u: Float
    ) -> SIMD3<Float> {
        let t0: Float = 0.0
        let t1 = t0 + sqrt(simd_distance(p0, p1))
        let t2 = t1 + sqrt(simd_distance(p1, p2))
        let t3 = t2 + sqrt(simd_distance(p2, p3))

        let tau = t1 + u * (t2 - t1)

        let a1 = ((t1 - tau) / (t1 - t0)) * p0 + ((tau - t0) / (t1 - t0)) * p1
        let a2 = ((t2 - tau) / (t2 - t1)) * p1 + ((tau - t1) / (t2 - t1)) * p2
        let a3 = ((t3 - tau) / (t3 - t2)) * p2 + ((tau - t2) / (t3 - t2)) * p3

        let b1 = ((t2 - tau) / (t2 - t0)) * a1 + ((tau - t0) / (t2 - t0)) * a2
        let b2 = ((t3 - tau) / (t3 - t1)) * a2 + ((tau - t1) / (t3 - t1)) * a3

        return ((t2 - tau) / (t2 - t1)) * b1 + ((tau - t1) / (t2 - t1)) * b2
    }

    private struct InterpolatedCarData {
        let speed: Int
        let gear: Int
        let throttle: Int
        let brake: Int
        let drs: Int
        let rpm: Int
    }

    private static func interpolateCarDataLocked(
        in stream: [CarDataEntry],
        at targetT: TimeInterval
    ) -> InterpolatedCarData? {
        guard !stream.isEmpty else { return nil }
        if stream.count == 1 {
            let e = stream[0]
            return InterpolatedCarData(
                speed: e.speed, gear: e.gear, throttle: e.throttle, brake: e.brake, drs: e.drs, rpm: e.rpm
            )
        }
        if targetT <= stream[0].t {
            let e = stream[0]
            return InterpolatedCarData(
                speed: e.speed, gear: e.gear, throttle: e.throttle, brake: e.brake, drs: e.drs, rpm: e.rpm
            )
        }
        if targetT >= stream[stream.count - 1].t {
            let e = stream[stream.count - 1]
            return InterpolatedCarData(
                speed: e.speed, gear: e.gear, throttle: e.throttle, brake: e.brake, drs: e.drs, rpm: e.rpm
            )
        }

        let i = bracketingIndex(in: stream, at: targetT, time: \.t)
        let e1 = stream[i]
        let e2 = stream[i + 1]
        let dt = e2.t - e1.t
        guard dt > 1e-6, dt < maxSplineGapSeconds else {
            return InterpolatedCarData(
                speed: e1.speed, gear: e1.gear, throttle: e1.throttle, brake: e1.brake, drs: e1.drs, rpm: e1.rpm
            )
        }

        let u = min(max((targetT - e1.t) / dt, 0.0), 1.0)
        func lerpInt(_ a: Int, _ b: Int) -> Int {
            Int((Double(a) + (Double(b - a) * u)).rounded())
        }

        return InterpolatedCarData(
            speed: lerpInt(e1.speed, e2.speed),
            gear: e1.gear,
            throttle: lerpInt(e1.throttle, e2.throttle),
            brake: lerpInt(e1.brake, e2.brake),
            drs: e1.drs,
            rpm: lerpInt(e1.rpm, e2.rpm)
        )
    }
}
