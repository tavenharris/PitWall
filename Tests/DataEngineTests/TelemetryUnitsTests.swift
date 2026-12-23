import Foundation
import PitWallDataEngine
import PitWallShared
import Testing

@Test("Speed values, gauge marks and signed speed differences use the selected units")
func telemetrySpeedUnits() {
    #expect(TelemetryUnits.metric.speed(kmh: 300) == 300)
    #expect(TelemetryUnits.imperial.roundedSpeed(kmh: 300) == 186)
    #expect(TelemetryUnits.imperial.roundedSpeed(kmh: 180) == 112)
    #expect(TelemetryUnits.imperial.roundedSpeed(kmh: 360) == 224)
    #expect(TelemetryUnits.imperial.roundedSpeed(kmh: -10) == -6)
    #expect(TelemetryUnits.imperial.roundedSpeed(kmh: 0) == 0)
}

@Test("Estimated lap distance includes the closing segment and converts to miles")
func telemetryLapUnits() throws {
    let data = Data(#"{"x":[0,15000,15000],"y":[0,0,20000]}"#.utf8)
    let circuit = try MultiViewerCircuitClient.decodeCircuit(from: data)
    let km = try #require(circuit.estimatedLapKilometers)
    #expect(TelemetryUnits.metric.distance(kilometers: km) == 6)
    #expect(abs(TelemetryUnits.imperial.distance(kilometers: km) - 3.728227) < 0.000001)
    let point = try MultiViewerCircuitClient.decodeCircuit(from: Data(#"{"x":[0],"y":[0]}"#.utf8))
    #expect(point.estimatedLapKilometers == nil)
}
