import Foundation
import Testing
import PitWallShared
@testable import PitWallDataEngine

@Test("Cockpit follows brake, throttle, DRS and RPM without holding stale telemetry")
func cockpitSignals() {
    let start = Date(timeIntervalSince1970: 1000)
    func sample(_ t: Double, _ speed: Int, brake: Int = 0, drs: Int = 0) -> TelemetryFrame {
        TelemetryFrame(timestamp: start.addingTimeInterval(t), driverNumber: 1, position: .zero,
                       speed: speed, gear: 6, throttle: brake == 0 ? 100 : 0, brake: brake, drs: drs, rpm: 11900)
    }
    let frames = [sample(0, 280, drs: 12), sample(0.5, 200, brake: 100), sample(1, 225, drs: 8)]
    func motion(_ count: Int, _ t: Double) -> CockpitMotion {
        CockpitMotion(samples: Array(frames.prefix(count)), points: [], at: start.addingTimeInterval(t))
    }
    #expect(motion(1,0).wingOpen)
    #expect(motion(2,0.5).forwardG < -4)
    #expect(motion(2,0.5).heat == 1)
    #expect(!motion(2,0.5).wingOpen)
    #expect(motion(3,1).forwardG > 1)
    #expect(!motion(3,1).wingOpen)
    #expect(motion(3,1).rpm == 11900)
    #expect((0.5...0.9).contains(motion(3,1).heat))
    #expect(motion(3,5).rpm == 0)
    #expect(motion(1,0).heat == 0)
}

@Test("Cockpit lateral acceleration distinguishes left and right and ignores position jumps")
func cockpitTurns() {
    let now = Date()
    let frame = TelemetryFrame(timestamp: now, driverNumber: 3, position: .zero,
                               speed: 180, gear: 4, throttle: 40, brake: 0, drs: 0)
    func turn(_ offset: Float) -> Float {
        CockpitMotion(samples: [frame], points: [[10,10,0],[210,10,0],[410,10+offset,0]], at: now).leftG
    }
    #expect(turn(30) > 1)
    #expect(turn(-30) < -1)
    #expect(turn(0) == 0)
    #expect(turn(3000) == 0)
}

@Test("Cockpit heading follows the track coordinate transform through turns and rejects jitter")
func cockpitTrackHeading() throws {
    let now = Date()
    let origin = SIMD3<Float>(400, 500, 2)
    func direction(_ delta: SIMD3<Float>, speed: Int = 180, rotation: Float = 0) -> Float? {
        let frame = TelemetryFrame(timestamp: now, driverNumber: 1, position: origin + delta,
                                   speed: speed, gear: 4, throttle: 60, brake: 0, drs: 0)
        return CockpitMotion(samples: [frame], points: [origin - delta, origin, origin + delta],
                             at: now, rotationDegrees: rotation).heading
    }
    #expect(direction([0,200,0]) == 0)
    let right = try #require(direction([200,0,0]))
    let left = try #require(direction([-200,0,0]))
    #expect(abs(right + .pi / 2) < 0.001)
    #expect(abs(left - .pi / 2) < 0.001)
    let delta = SIMD3<Float>(80,-140,8)
    let map = TrackCoordinateNormalizer(points: [origin, origin + delta], rotationDegrees: 117)
    let offset = map.normalize(origin + delta) - map.normalize(origin)
    let heading = try #require(direction(delta, rotation: 117))
    #expect(abs(sin(heading) + offset.x / hypot(offset.x, offset.z)) < 0.001)
    #expect(abs(cos(heading) + offset.z / hypot(offset.x, offset.z)) < 0.001)
    #expect(direction([2,2,0]) == nil)
    #expect(direction([0,10,0], speed: 0) == nil)
    #expect(direction([0,1000,0]) == nil)
}

@Test("Cockpit keeps rear wing closed when DRS is disabled for 2026+ seasons")
func cockpitNoDRSFor2026() {
    let now = Date()
    let drsActive = TelemetryFrame(timestamp: now, driverNumber: 3, position: .zero,
                                   speed: 318, gear: 8, throttle: 100, brake: 0, drs: 12, rpm: 11800)
    #expect(CockpitMotion(samples: [drsActive], points: [], at: now, hasDRS: true).wingOpen)
    #expect(!CockpitMotion(samples: [drsActive], points: [], at: now, hasDRS: false).wingOpen)
}
