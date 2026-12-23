import Foundation

/// Flexible ISO-8601 / RFC-3339 date parser and JSON coder factory for OpenF1 and PitWall fixtures.
///
/// Handles fractional seconds of any precision (1–9 digits) as well as whole-second timestamps,
/// trailing `Z`, explicit timezone offsets (`+00:00`, `-04:00`, `+0200`), or space separators:
/// - `2025-07-27T13:04:00.250+00:00`
/// - `2025-07-27T13:04:00.250000Z`
/// - `2025-07-27T13:04:00Z`
public enum OpenF1DateParser: Sendable {
    private final class FormatterBox: @unchecked Sendable {
        let lock = NSLock()
        let baseFormatter: ISO8601DateFormatter
        let outputFormatter: ISO8601DateFormatter

        init() {
            let base = ISO8601DateFormatter()
            base.formatOptions = [.withInternetDateTime]
            self.baseFormatter = base

            let out = ISO8601DateFormatter()
            out.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            out.timeZone = TimeZone(secondsFromGMT: 0)
            self.outputFormatter = out
        }

        func parseBase(_ string: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return baseFormatter.date(from: string)
        }

        func format(_ date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return outputFormatter.string(from: date)
        }
    }

    private static let formatterBox = FormatterBox()

    /// Parses an OpenF1 ISO-8601 timestamp string into a `Date`.
    public static func parse(_ rawString: String) -> Date? {
        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Allow space separator between date and time (e.g., "2025-07-27 13:04:00.25Z").
        if let spaceIdx = trimmed.firstIndex(of: " "),
           trimmed.distance(from: trimmed.startIndex, to: spaceIdx) == 10 {
            trimmed.replaceSubrange(spaceIdx...spaceIdx, with: "T")
        }

        guard let tIdx = trimmed.firstIndex(of: "T") else {
            return formatterBox.parseBase(trimmed)
        }

        let datePart = String(trimmed[..<tIdx])
        let timeAndZone = String(trimmed[trimmed.index(after: tIdx)...])

        // Split timezone suffix ("Z", "z", "+HH:MM", "-HH:MM", "+HHMM", "-HHMM").
        let timePart: String
        let zonePart: String
        if timeAndZone.hasSuffix("Z") || timeAndZone.hasSuffix("z") {
            timePart = String(timeAndZone.dropLast())
            zonePart = "Z"
        } else if let plusIdx = timeAndZone.lastIndex(of: "+") {
            timePart = String(timeAndZone[..<plusIdx])
            zonePart = normalizeZoneOffset(String(timeAndZone[plusIdx...]))
        } else if let minusIdx = timeAndZone.lastIndex(of: "-"), minusIdx > timeAndZone.startIndex {
            timePart = String(timeAndZone[..<minusIdx])
            zonePart = normalizeZoneOffset(String(timeAndZone[minusIdx...]))
        } else {
            timePart = timeAndZone
            zonePart = "Z"
        }

        // Split optional fractional seconds so arbitrary digit counts (1..9+) keep full precision.
        let wholeTime: String
        let fractionalSeconds: TimeInterval
        if let dotIdx = timePart.firstIndex(of: ".") {
            wholeTime = String(timePart[..<dotIdx])
            let fracDigits = String(timePart[timePart.index(after: dotIdx)...])
            guard !fracDigits.isEmpty,
                  fracDigits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let frac = Double("0.\(fracDigits)") else {
                return nil
            }
            fractionalSeconds = frac
        } else {
            wholeTime = timePart
            fractionalSeconds = 0
        }

        let normalizedBase = "\(datePart)T\(wholeTime)\(zonePart)"
        guard let baseDate = formatterBox.parseBase(normalizedBase) else {
            return nil
        }
        return baseDate.addingTimeInterval(fractionalSeconds)
    }

    /// Formats a `Date` as UTC ISO-8601 with millisecond fractional seconds (`...Z`).
    public static func format(_ date: Date) -> String {
        formatterBox.format(date)
    }

    /// Returns a `JSONDecoder` configured for OpenF1 dates (fractional & whole ISO-8601)
    /// and standard `SIMD3<Float>` `[x, y, z]` array decoding.
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = OpenF1DateParser.parse(string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 date string: '\(string)'"
                )
            }
            return date
        }
        return decoder
    }

    /// Returns a `JSONEncoder` configured for OpenF1 ISO-8601 UTC dates with fractional seconds
    /// and standard `SIMD3<Float>` `[x, y, z]` array encoding.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(OpenF1DateParser.format(date))
        }
        return encoder
    }

    private static func normalizeZoneOffset(_ offset: String) -> String {
        if offset.count == 5, !offset.contains(":") {
            let signAndHour = offset.prefix(3)
            let minute = offset.suffix(2)
            return "\(signAndHour):\(minute)"
        }
        return offset
    }
}
