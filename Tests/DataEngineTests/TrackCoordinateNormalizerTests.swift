import Foundation
import simd
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("TrackCoordinateNormalizer")
struct TrackCoordinateNormalizerTests {
    @Test("Centered 1.0x1.0m footprint preserves aspect ratio and bounds")
    func centeredBoundsAndAspectRatio() {
        // 4000 x 2000 rectangular circuit (2:1 aspect ratio) with 100m elevation range
        let rawPoints: [SIMD3<Float>] = [
            SIMD3(1000, 500, 200),
            SIMD3(5000, 500, 250),
            SIMD3(5000, 2500, 300),
            SIMD3(1000, 2500, 220)
        ]
        let normalizer = TrackCoordinateNormalizer(
            points: rawPoints,
            rotationDegrees: 0,
            boundingBoxSize: 1.0,
            fillFactor: 0.88
        )

        let normalized = normalizer.normalize(rawPoints)
        let xs = normalized.map(\.x)
        let ys = normalized.map(\.y)
        let zs = normalized.map(\.z)

        let spanX = xs.max()! - xs.min()!
        let spanZ = zs.max()! - zs.min()!

        // Longest axis equals boundingBoxSize * fillFactor = 0.88m
        #expect(abs(spanX - 0.88) < 1e-4)
        // Aspect ratio preserved (2:1 -> spanZ == 0.44m)
        #expect(abs(spanZ - 0.44) < 1e-4)
        // Centered at horizontal origin (0, 0)
        #expect(abs((xs.max()! + xs.min()!) * 0.5) < 1e-4)
        #expect(abs((zs.max()! + zs.min()!) * 0.5) < 1e-4)
        // Strictly inside 1.0m x 1.0m bounds
        #expect(xs.min()! >= -0.5 && xs.max()! <= 0.5)
        #expect(zs.min()! >= -0.5 && zs.max()! <= 0.5)
        // Elevation starts at 0 and scales positively
        #expect(abs(ys.min()!) < 1e-5)
        #expect(ys.max()! > 0)
        #expect(ys.max()! <= 0.14 + 1e-5)
    }

    @Test("Rotation by 90 degrees swaps horizontal axes properly")
    func rotation90Degrees() {
        let rawPoints: [SIMD3<Float>] = [
            SIMD3(0, 0, 0),
            SIMD3(2000, 0, 0),
            SIMD3(2000, 500, 0),
            SIMD3(0, 500, 0)
        ]
        let normalizer = TrackCoordinateNormalizer(
            points: rawPoints,
            rotationDegrees: 90,
            boundingBoxSize: 1.0,
            fillFactor: 0.8
        )
        let normalized = normalizer.normalize(rawPoints)
        let spanX = normalized.map(\.x).max()! - normalized.map(\.x).min()!
        let spanZ = normalized.map(\.z).max()! - normalized.map(\.z).min()!

        // After 90 deg rotation, long axis (2000) maps along Z, short axis (500) along X.
        #expect(abs(spanZ - 0.8) < 1e-4)
        #expect(abs(spanX - 0.2) < 1e-4)
    }

    @Test("Round-trip normalize -> denormalize recovers original 3D coordinates")
    func roundTripInverse() {
        let rawPoints: [SIMD3<Float>] = [
            SIMD3(-3200, 1400, 385),
            SIMD3(1800, 4600, 488),
            SIMD3(5400, -1200, 412),
            SIMD3(-1000, -2900, 395)
        ]
        let normalizer = TrackCoordinateNormalizer(
            points: rawPoints,
            rotationDegrees: 37.5,
            boundingBoxSize: 1.0,
            fillFactor: 0.88,
            elevationExaggeration: 2.6,
            maxNormalizedHeight: 0.14
        )

        for raw in rawPoints {
            let norm = normalizer.normalize(raw)
            let recovered = normalizer.denormalize(norm)
            #expect(simd_distance(raw, recovered) < 0.05)
        }
    }

    @Test("Elevation exaggeration respects maxNormalizedHeight cap")
    func elevationCap() {
        let rawPoints: [SIMD3<Float>] = [
            SIMD3(0, 0, 0),
            SIMD3(1000, 0, 5000) // Extreme vertical range should clamp to maxNormalizedHeight
        ]
        let normalizer = TrackCoordinateNormalizer(
            points: rawPoints,
            rotationDegrees: 0,
            boundingBoxSize: 1.0,
            fillFactor: 0.88,
            elevationExaggeration: 2.6,
            maxNormalizedHeight: 0.12
        )
        let normHigh = normalizer.normalize(rawPoints[1])
        #expect(abs(normHigh.y - 0.12) < 1e-4)
        #expect(abs(normalizer.maxNormalizedElevation - 0.12) < 1e-4)
    }

    @Test("applyElevation projects nearest 3D reference z onto flat track points")
    func applyElevationHelper() {
        let flat: [SIMD3<Float>] = [
            SIMD3(0, 0, 0),
            SIMD3(100, 0, 0)
        ]
        let refs: [SIMD3<Float>] = [
            SIMD3(2, -1, 410),
            SIMD3(98, 3, 475)
        ]
        let elevated = TrackCoordinateNormalizer.applyElevation(to: flat, from: refs)
        #expect(abs(elevated[0].z - 410) < 1e-4)
        #expect(abs(elevated[1].z - 475) < 1e-4)
    }
}
