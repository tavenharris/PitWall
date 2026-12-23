import Foundation
import simd
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("TelemetryRingBuffer")
struct TelemetryRingBufferTests {
    private let baseDate = OpenF1DateParser.parse("2025-07-27T13:00:00Z")!

    @Test("Emits exact delayed frame for -45.0s broadcast sync offset")
    func delayBufferAccuracy() {
        let buffer = TelemetryRingBuffer(maxSamplesPerDriver: 200)

        for second in 0...90 {
            let ts = baseDate.addingTimeInterval(TimeInterval(second))
            buffer.appendFrame(
                TelemetryFrame(
                    timestamp: ts,
                    driverNumber: 1,
                    position: SIMD3<Float>(Float(second) * 10.0, 0, 0),
                    speed: 200 + second,
                    gear: 6,
                    throttle: 100,
                    brake: 0,
                    drs: 10,
                    rpm: 11000
                )
            )
        }

        let referenceNow = baseDate.addingTimeInterval(90.0)
        let emitted = buffer.emittedFrames(referenceNow: referenceNow, delayOffsetSeconds: -45.0)
        let frame = emitted[1]
        #expect(frame != nil)
        #expect(abs(frame!.position.x - 450.0) < 1e-3)
        #expect(frame!.speed == 245)
        #expect(frame!.timestamp == baseDate.addingTimeInterval(45.0))
    }

    @Test("Catmull-Rom spline curves smoothly inside 4 tight points while passing through knots")
    func catmullRomVsLinear() {
        let buffer = TelemetryRingBuffer()
        let pts: [SIMD3<Float>] = [
            SIMD3(0, 0, 0),
            SIMD3(10, 0, 0),
            SIMD3(20, 10, 0),
            SIMD3(30, 10, 0)
        ]

        for (i, p) in pts.enumerated() {
            buffer.appendLocation(
                driverNumber: 4,
                timestamp: baseDate.addingTimeInterval(TimeInterval(i)),
                position: p
            )
        }

        // Exact knot positions match p1 and p2.
        let at1 = buffer.interpolatedPosition(for: 4, at: baseDate.addingTimeInterval(1.0))!
        let at2 = buffer.interpolatedPosition(for: 4, at: baseDate.addingTimeInterval(2.0))!
        #expect(simd_distance(at1, pts[1]) < 1e-3)
        #expect(simd_distance(at2, pts[2]) < 1e-3)

        // Check continuity and boundedness across segment [1, 2].
        var previous = at1
        for step in 1...20 {
            let t = 1.0 + Double(step) * 0.05
            let p = buffer.interpolatedPosition(for: 4, at: baseDate.addingTimeInterval(t))!
            #expect(p.x >= 9.9 && p.x <= 20.1)
            #expect(p.y >= -0.5 && p.y <= 10.5)
            #expect(simd_distance(previous, p) < 2.0)
            previous = p
        }
    }

    @Test("Falls back to linear interpolation with 2 samples and across sparse >3s gaps")
    func linearFallbackAndEdgeClamping() {
        let buffer = TelemetryRingBuffer()
        buffer.appendLocation(driverNumber: 16, timestamp: baseDate, position: SIMD3(0, 0, 0))
        buffer.appendLocation(driverNumber: 16, timestamp: baseDate.addingTimeInterval(2.0), position: SIMD3(100, 20, 10))

        // Midpoint linear interpolation
        let mid = buffer.interpolatedPosition(for: 16, at: baseDate.addingTimeInterval(1.0))!
        #expect(simd_distance(mid, SIMD3(50, 10, 5)) < 1e-3)

        // Clamping before first and after last
        let before = buffer.interpolatedPosition(for: 16, at: baseDate.addingTimeInterval(-10.0))!
        let after = buffer.interpolatedPosition(for: 16, at: baseDate.addingTimeInterval(100.0))!
        #expect(simd_distance(before, SIMD3(0, 0, 0)) < 1e-4)
        #expect(simd_distance(after, SIMD3(100, 20, 10)) < 1e-4)

        // Sparse gap (> 3.0s) with 4 points should fall back cleanly to linear between p1 and p2.
        let gapBuffer = TelemetryRingBuffer()
        gapBuffer.appendLocation(driverNumber: 44, timestamp: baseDate.addingTimeInterval(0.0), position: SIMD3(0, 0, 0))
        gapBuffer.appendLocation(driverNumber: 44, timestamp: baseDate.addingTimeInterval(1.0), position: SIMD3(10, 0, 0))
        gapBuffer.appendLocation(driverNumber: 44, timestamp: baseDate.addingTimeInterval(6.0), position: SIMD3(60, 40, 0))
        gapBuffer.appendLocation(driverNumber: 44, timestamp: baseDate.addingTimeInterval(7.0), position: SIMD3(70, 0, 0))

        let gapMid = gapBuffer.interpolatedPosition(for: 44, at: baseDate.addingTimeInterval(3.5))!
        #expect(simd_distance(gapMid, SIMD3(35, 20, 0)) < 1e-3)
    }

    @Test("Handles out-of-order insertion and bounded capacity eviction")
    func outOfOrderAndEviction() {
        let buffer = TelemetryRingBuffer(maxSamplesPerDriver: 5)
        // Insert out of order
        for s in [4, 2, 0, 3, 1, 5, 6] {
            buffer.appendLocation(
                driverNumber: 81,
                timestamp: baseDate.addingTimeInterval(TimeInterval(s)),
                position: SIMD3(Float(s) * 10, 0, 0)
            )
        }

        // Only newest 5 retained (seconds 2, 3, 4, 5, 6)
        #expect(buffer.sampleCount(for: 81) == 5)
        let clampedLow = buffer.interpolatedPosition(for: 81, at: baseDate.addingTimeInterval(0.0))!
        #expect(abs(clampedLow.x - 20.0) < 1e-3)
        let high = buffer.interpolatedPosition(for: 81, at: baseDate.addingTimeInterval(6.0))!
        #expect(abs(high.x - 60.0) < 1e-3)
    }

    @Test("Retention seconds window evicts samples older than newest - window")
    func retentionWindowPruning() {
        let buffer = TelemetryRingBuffer(maxSamplesPerDriver: 1000, maxRetentionSeconds: 10.0)
        for s in 0...25 {
            buffer.appendLocation(
                driverNumber: 55,
                timestamp: baseDate.addingTimeInterval(TimeInterval(s)),
                position: SIMD3(Float(s), 0, 0)
            )
        }
        // Seconds 15...25 retained (11 samples)
        #expect(buffer.sampleCount(for: 55) == 11)
        #expect(buffer.timeRange?.lowerBound == baseDate.addingTimeInterval(15.0))
        #expect(buffer.timeRange?.upperBound == baseDate.addingTimeInterval(25.0))
    }

    @Test("Thread-safe concurrent reads and writes complete cleanly")
    func concurrentAccessSafety() async {
        let buffer = TelemetryRingBuffer(maxSamplesPerDriver: 100)
        let start = baseDate

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<200 {
                    buffer.appendLocation(
                        driverNumber: 1,
                        timestamp: start.addingTimeInterval(TimeInterval(i) * 0.25),
                        position: SIMD3(Float(i), 0, 0)
                    )
                }
            }
            group.addTask {
                for i in 0..<200 {
                    _ = buffer.interpolatedPosition(
                        for: 1,
                        at: start.addingTimeInterval(TimeInterval(i) * 0.2)
                    )
                }
            }
        }
        #expect(buffer.sampleCount(for: 1) == 100)
    }
}

@Test("Replay refetches evicted positions and keeps them after a backward seek")
@MainActor
func replayWindowRetention() {
    let store = LiveTelemetryStore(ringBuffer: TelemetryRingBuffer(maxSamplesPerDriver: 4))
    func time(_ n: Int) -> Date { Date(timeIntervalSinceReferenceDate: Double(n)) }
    func load(_ seconds: ClosedRange<Int>) {
        let samples = seconds.map {
            OpenF1Location(driverNumber: 1, date: time($0), x: Double($0), y: 0, z: 0)
        }
        store.installWindow(time(seconds.lowerBound)...time(seconds.upperBound), locations: samples, cars: [])
    }
    load(0...3)
    load(3...6)
    #expect(!store.isWindowCovered(time(0)...time(2)))
    #expect(store.isWindowCovered(time(3)...time(6)))
    load(0...3)
    #expect(store.interpolatedPosition(for: 1, at: time(1))?.x == 1)
    #expect(!store.isWindowCovered(time(4)...time(6)))
    load(100...103)
    #expect(!store.isWindowCovered(time(1)...time(2)))
    #expect(store.isWindowCovered(time(100)...time(103)))
}
