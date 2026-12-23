import Foundation
import PitWallShared

struct OpenF1Interval: Decodable, Sendable {
    let date: Date
    let driverNumber: Int
    let interval: Margin?
    let gapToLeader: Margin?

    enum CodingKeys: String, CodingKey {
        case date, interval
        case driverNumber = "driver_number"
        case gapToLeader = "gap_to_leader"
    }

    enum Margin: Decodable, Sendable {
        case seconds(Double)
        case laps(String)
        case unavailable

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            let text = (try? value.decode(String.self))?.trimmingCharacters(in: .whitespaces).uppercased() ?? ""
            if let seconds = (try? value.decode(Double.self)) ?? Double(text), seconds.isFinite, seconds > 0 {
                self = .seconds(seconds)
            } else if text.hasSuffix(" LAP") || text.hasSuffix(" LAPS") {
                self = .laps(text)
            } else {
                // Zero is also sent for leaders and pre-race placeholders.
                self = .unavailable
            }
        }

        var seconds: Double? {
            if case .seconds(let value) = self { return value }
            return nil
        }

        var display: String {
            if case .laps(let text) = self { return text }
            return TimingFormatter.formatInterval(seconds)
        }
    }
}

/// Sorted once per session. Each driver updates independently, including after a seek.
public struct ReplayIntervals: Sendable {
    private let samples: [Int: [OpenF1Interval]]

    init(_ updates: [OpenF1Interval]) {
        samples = Dictionary(grouping: updates, by: \.driverNumber)
            .mapValues { $0.sorted { $0.date < $1.date } }
    }

    func latest(for driver: Int, at time: Date) -> OpenF1Interval? {
        guard let rows = samples[driver] else { return nil }
        var low = 0
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].date <= time { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? rows[low - 1] : nil
    }
}
