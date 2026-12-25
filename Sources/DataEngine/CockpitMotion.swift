import Foundation
import PitWallShared
import simd

/// Reconstruct from the replay clock so scrubs don't integrate forces across a seek.
public struct CockpitMotion: Sendable {
    public private(set) var forwardG: Float = 0
    public private(set) var leftG: Float = 0
    public private(set) var heat: Float = 0
    public private(set) var wingOpen = false
    public private(set) var rpm = 0
    public private(set) var heading: Float?
    public private(set) var speed: Float = 0

    public init() {}

    init(
        samples: [TelemetryFrame],
        points: [SIMD3<Float>],
        at time: Date,
        rotationDegrees: Float = 0,
        hasDRS: Bool = true
    ) {
        guard let current = samples.last, time.timeIntervalSince(current.timestamp) < 0.75 else { return }
        rpm = current.rpm
        speed = Float(current.speed) / 3.6
        // Same raw XY to rotated X/-Z conversion as TrackCoordinateNormalizer.
        // Ignore jitter while stationary and discontinuities at buffer boundaries.
        if points.count == 3, speed > 1.5, points[1] != .zero, points[2] != .zero {
            let delta = points[2] - points[1]
            let distance = hypot(delta.x, delta.y)
            let expected = speed * 0.4 * 10
            if distance > 3, distance < expected * 2.5 + 12 {
                heading = atan2(-delta.x, delta.y) + rotationDegrees * .pi / 180
            }
        }
        // DRS was removed for the 2026 F1 regulations.
        wingOpen = hasDRS && [10, 12, 14].contains(current.drs)
        let gravity: Float = 9.80665
        if let before = samples.last(where: { current.timestamp.timeIntervalSince($0.timestamp) >= 0.35 }) {
            let dt = Float(current.timestamp.timeIntervalSince(before.timestamp))
            if dt <= 0.9 {
                forwardG = min(3, max(-6, Float(current.speed - before.speed) / (3.6 * dt * gravity)))
            }
        }
        // F1 positions are in decimeters. Estimate curvature from consecutive chords.
        if points.count == 3, current.speed > 30, !points.contains(.zero) {
            let a = SIMD2<Float>(points[1].x - points[0].x, points[1].y - points[0].y)
            let b = SIMD2<Float>(points[2].x - points[1].x, points[2].y - points[1].y)
            let speed = Float(current.speed) / 3.6
            let expected = speed * 0.4 * 10
            if [a,b].allSatisfy({ (0.45 * expected ... 1.7 * expected).contains(simd_length($0)) }) {
                let angle = atan2(a.x * b.y - a.y * b.x, simd_dot(a, b))
                leftG = max(-6, min(6, speed * angle / (0.4 * gravity)))
            }
        }
        // Brake pressure can be binary. Weight recent applications by speed and cool over time.
        for sample in samples where sample.brake > 0 {
            let age = Float(time.timeIntervalSince(sample.timestamp))
            let load = min(1, Float(sample.speed) / 200)
            heat = max(heat, load * exp(-age / 1.35))
        }
    }
}
