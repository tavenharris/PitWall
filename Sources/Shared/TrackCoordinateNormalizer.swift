import Foundation
import simd

/// Canonical coordinate normalizer shared by `DataEngine` (tests & alignment) and `SpatialTrack` (RealityKit).
///
/// Transforms raw MultiViewer / OpenF1 coordinates `(x, y, z)` into a centered `1.0m x 1.0m`
/// volumetric footprint in RealityKit coordinates:
/// - RealityKit `+X`: rotated east/horizontal track axis
/// - RealityKit `+Y`: scaled elevation (`z` above minimum circuit elevation, >= 0)
/// - RealityKit `+Z`: negated rotated north/vertical track axis (preserves right-handed top-down orientation)
public struct TrackCoordinateNormalizer: Codable, Hashable, Sendable {
    /// Target horizontal footprint edge length in meters (default `1.0m`).
    public let boundingBoxSize: Float
    /// Inner fill fraction so beveled track ribbon edges stay strictly inside the volume.
    public let fillFactor: Float
    /// Clockwise map rotation angle in radians (from MultiViewer `rotation` degrees).
    public let rotationRadians: Float
    /// Pre-rotation horizontal centroid `(cx, cy)` computed from track centerline.
    public let rawCenter: SIMD2<Float>
    /// Post-rotation horizontal center `(rcx, rcy)` used to center the bounding box at origin.
    public let rotatedCenter: SIMD2<Float>
    /// Uniform horizontal scale factor (`meters / rawUnit`).
    public let horizontalScale: Float
    /// Minimum raw elevation `z` mapped to `y = 0`.
    public let minElevation: Float
    /// Vertical elevation exaggeration multiplier relative to `horizontalScale` so hills like Spa/COTA pop visually.
    public let elevationScale: Float
    /// Computed maximum normalized elevation in meters after scaling.
    public let maxNormalizedElevation: Float

    public init(
        points: [SIMD3<Float>],
        rotationDegrees: Float = 0,
        boundingBoxSize: Float = 1.0,
        fillFactor: Float = 0.88,
        elevationExaggeration: Float = 2.6,
        maxNormalizedHeight: Float = 0.14
    ) {
        self.boundingBoxSize = boundingBoxSize
        self.fillFactor = min(max(fillFactor, 0.1), 1.0)
        self.rotationRadians = rotationDegrees * .pi / 180.0

        guard !points.isEmpty else {
            self.rawCenter = .zero
            self.rotatedCenter = .zero
            self.horizontalScale = 1.0
            self.minElevation = 0
            self.elevationScale = 0
            self.maxNormalizedElevation = 0
            return
        }

        // Compute raw horizontal center & elevation bounds.
        var minX = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var minY = Float.greatestFiniteMagnitude
        var maxY = -Float.greatestFiniteMagnitude
        var minZ = Float.greatestFiniteMagnitude
        var maxZ = -Float.greatestFiniteMagnitude

        for p in points {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
            minZ = min(minZ, p.z)
            maxZ = max(maxZ, p.z)
        }

        let center = SIMD2<Float>((minX + maxX) * 0.5, (minY + maxY) * 0.5)
        self.rawCenter = center

        // Rotate all points about rawCenter to measure rotated AABB.
        let cosA = cos(rotationRadians)
        let sinA = sin(rotationRadians)

        var rMinX = Float.greatestFiniteMagnitude
        var rMaxX = -Float.greatestFiniteMagnitude
        var rMinY = Float.greatestFiniteMagnitude
        var rMaxY = -Float.greatestFiniteMagnitude

        for p in points {
            let dx = p.x - center.x
            let dy = p.y - center.y
            let rx = dx * cosA - dy * sinA
            let ry = dx * sinA + dy * cosA
            rMinX = min(rMinX, rx)
            rMaxX = max(rMaxX, rx)
            rMinY = min(rMinY, ry)
            rMaxY = max(rMaxY, ry)
        }

        let spanX = max(rMaxX - rMinX, 1e-4)
        let spanY = max(rMaxY - rMinY, 1e-4)
        let maxSpan = max(spanX, spanY)
        let usableSize = boundingBoxSize * self.fillFactor
        let hScale = usableSize / maxSpan

        self.rotatedCenter = SIMD2<Float>((rMinX + rMaxX) * 0.5, (rMinY + rMaxY) * 0.5)
        self.horizontalScale = hScale
        self.minElevation = minZ

        let elevationRange = max(maxZ - minZ, 0)
        if elevationRange > 1e-3 {
            let rawVScale = hScale * elevationExaggeration
            let clampedVScale = min(rawVScale, maxNormalizedHeight / elevationRange)
            self.elevationScale = clampedVScale
            self.maxNormalizedElevation = elevationRange * clampedVScale
        } else {
            self.elevationScale = 0
            self.maxNormalizedElevation = 0
        }
    }

    public init(circuit: CircuitLayout, boundingBoxSize: Float = 1.0, fillFactor: Float = 0.88) {
        self.init(
            points: circuit.trackPoints,
            rotationDegrees: circuit.rotation,
            boundingBoxSize: boundingBoxSize,
            fillFactor: fillFactor
        )
    }

    /// Maps a raw MultiViewer / OpenF1 `(x, y, z)` point into RealityKit volumetric space `(x, y_up, -z_north)`.
    public func normalize(_ rawPoint: SIMD3<Float>) -> SIMD3<Float> {
        let cosA = cos(rotationRadians)
        let sinA = sin(rotationRadians)
        let dx = rawPoint.x - rawCenter.x
        let dy = rawPoint.y - rawCenter.y
        let rx = dx * cosA - dy * sinA - rotatedCenter.x
        let ry = dx * sinA + dy * cosA - rotatedCenter.y

        let normX = rx * horizontalScale
        let normY = max(0, (rawPoint.z - minElevation) * elevationScale)
        let normZ = -ry * horizontalScale
        return SIMD3<Float>(normX, normY, normZ)
    }

    /// Inverse mapping from normalized RealityKit coordinates back to raw `(x, y, z)` coordinates.
    public func denormalize(_ normalizedPoint: SIMD3<Float>) -> SIMD3<Float> {
        guard horizontalScale > 0 else { return .zero }
        let rx = normalizedPoint.x / horizontalScale + rotatedCenter.x
        let ry = -normalizedPoint.z / horizontalScale + rotatedCenter.y

        let cosA = cos(-rotationRadians)
        let sinA = sin(-rotationRadians)
        let dx = rx * cosA - ry * sinA
        let dy = rx * sinA + ry * cosA

        let rawZ = elevationScale > 0 ? (normalizedPoint.y / elevationScale) + minElevation : minElevation
        return SIMD3<Float>(dx + rawCenter.x, dy + rawCenter.y, rawZ)
    }

    /// Normalizes a collection of raw points.
    public func normalize(_ rawPoints: [SIMD3<Float>]) -> [SIMD3<Float>] {
        rawPoints.map { normalize($0) }
    }

    /// Utility to apply circuit elevation data from OpenF1 3D track points onto flat MultiViewer 2D track points.
    public static func applyElevation(
        to trackPoints: [SIMD3<Float>],
        from reference3DPoints: [SIMD3<Float>]
    ) -> [SIMD3<Float>] {
        guard !reference3DPoints.isEmpty else { return trackPoints }
        return trackPoints.map { pt in
            var bestDistSq = Float.greatestFiniteMagnitude
            var bestZ = pt.z
            for ref in reference3DPoints {
                let dx = pt.x - ref.x
                let dy = pt.y - ref.y
                let d2 = dx * dx + dy * dy
                if d2 < bestDistSq {
                    bestDistSq = d2
                    bestZ = ref.z
                }
            }
            return SIMD3<Float>(pt.x, pt.y, bestZ)
        }
    }
}
