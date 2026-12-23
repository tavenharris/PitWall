/// Display preferences only. Stored telemetry always uses km/h.
public enum TelemetryUnits: String, Sendable {
    case metric, imperial

    public var speedSymbol: String { self == .metric ? "km/h" : "mph" }
    public var distanceSymbol: String { self == .metric ? "km" : "mi" }
    public var speedDescription: String { self == .metric ? "kilometers per hour" : "miles per hour" }

    public func distance(kilometers: Double) -> Double {
        self == .metric ? kilometers : kilometers / 1.609344
    }

    public func speed(kmh: Int) -> Double {
        distance(kilometers: Double(kmh))
    }

    public func roundedSpeed(kmh: Int) -> Int {
        Int(speed(kmh: kmh).rounded())
    }
}
