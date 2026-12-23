import Foundation
import simd
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("Bundled SampleRaceData.json End-to-End")
struct BundledDemoSampleIntegrationTests {
    private func sampleDataURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DataEngineTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Sources/App/Resources/SampleRaceData.json")
    }

    @Test("Loads 2-minute Spa-Francorchamps dataset and shifts cars with delay scrubber")
    @MainActor
    func loadsSpaDemoAndVerifiesDelayScrubber() throws {
        let url = sampleDataURL()
        #expect(FileManager.default.fileExists(atPath: url.path))

        let store = LiveTelemetryStore()
        try store.loadBundledDemo(from: url)

        let circuit = try #require(store.circuit)
        #expect(circuit.circuitKey == 7)
        #expect(circuit.trackPoints.count == 240)
        #expect(circuit.corners.count == 19)
        #expect(circuit.marshalSectors.count == 12)
        #expect(store.drivers.count == 20)
        #expect(store.timingSnapshot.positions.count == 20)

        // Verify normalization fits within centered 1.0 x 1.0m box with visible Spa elevation relief
        let normalizer = TrackCoordinateNormalizer(circuit: circuit)
        var maxExtent: Float = 0
        var maxElev: Float = 0
        for pt in circuit.trackPoints {
            let n = normalizer.normalize(pt)
            maxExtent = max(maxExtent, abs(n.x), abs(n.z))
            maxElev = max(maxElev, n.y)
        }
        #expect(maxExtent <= 0.501)
        #expect(maxElev > 0.05)

        // Seek to t = 50s into the demo replay with 0s delay
        let t50 = store.syncClock.sessionStartTime.addingTimeInterval(50.0)
        store.seek(to: t50)
        store.setDelayOffset(0.0)
        let posAtZeroDelay = try #require(store.interpolatedPosition(for: 1, at: store.effectiveTimestamp))

        // Shift delay scrubber to -45.0s -> cars must smoothly shift to an earlier track position!
        store.setDelayOffset(-45.0)
        let posAt45Delay = try #require(store.interpolatedPosition(for: 1, at: store.effectiveTimestamp))
        let displacement = simd_length(posAtZeroDelay - posAt45Delay)
        #expect(displacement > 200.0)

        // Verify smooth 90fps intermediate spline query produces finite positions between 3.7 Hz samples
        let tMid = store.effectiveTimestamp.addingTimeInterval(0.011)
        let posMid = try #require(store.interpolatedPosition(for: 1, at: tMid))
        #expect(posMid.x.isFinite && posMid.y.isFinite && posMid.z.isFinite)

        // Verify Race Control flag transition at t = 22s (Sector 5 YELLOW) and t = 78s (VSC)
        store.setDelayOffset(0.0)
        store.seek(to: store.syncClock.sessionStartTime.addingTimeInterval(22.0))
        #expect(store.timingSnapshot.sectorFlags[5] == .yellow)

        store.seek(to: store.syncClock.sessionStartTime.addingTimeInterval(78.0))
        #expect(store.timingSnapshot.flagStatus == .virtualSafetyCar)
    }
}
