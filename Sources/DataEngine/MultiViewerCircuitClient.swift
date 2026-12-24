import Foundation
import PitWallShared
import simd

/// Entry returned by MultiViewer `/api/v1/circuits` index endpoint.
public struct MultiViewerCircuitIndexEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { circuitKey }
    public let circuitKey: Int
    public let name: String
    public let countryName: String
    public let location: String
    public let years: [Int]

    public init(
        circuitKey: Int,
        name: String,
        countryName: String = "",
        location: String = "",
        years: [Int] = []
    ) {
        self.circuitKey = circuitKey
        self.name = name
        self.countryName = countryName
        self.location = location
        self.years = years
    }

    enum CodingKeys: String, CodingKey {
        case circuitKey
        case key
        case circuitKeySnake = "circuit_key"
        case name
        case circuitName
        case shortName
        case circuitShortName = "circuit_short_name"
        case countryName
        case country
        case countryNameSnake = "country_name"
        case location
        case city
        case years
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        if let intKey = try? c.decode(Int.self, forKey: .circuitKey) {
            self.circuitKey = intKey
        } else if let intKey = try? c.decode(Int.self, forKey: .key) {
            self.circuitKey = intKey
        } else if let intKey = try? c.decode(Int.self, forKey: .circuitKeySnake) {
            self.circuitKey = intKey
        } else if let strKey = try? c.decode(String.self, forKey: .circuitKey), let parsed = Int(strKey) {
            self.circuitKey = parsed
        } else if let strKey = try? c.decode(String.self, forKey: .key), let parsed = Int(strKey) {
            self.circuitKey = parsed
        } else if let strKey = try? c.decode(String.self, forKey: .circuitKeySnake), let parsed = Int(strKey) {
            self.circuitKey = parsed
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.circuitKey,
                .init(codingPath: decoder.codingPath, debugDescription: "Missing circuit key")
            )
        }

        self.name =
            (try? c.decodeIfPresent(String.self, forKey: .circuitName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .name))
            ?? (try? c.decodeIfPresent(String.self, forKey: .shortName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .circuitShortName))
            ?? "Circuit \(self.circuitKey)"

        self.countryName =
            (try? c.decodeIfPresent(String.self, forKey: .countryName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .country))
            ?? (try? c.decodeIfPresent(String.self, forKey: .countryNameSnake))
            ?? ""

        self.location =
            (try? c.decodeIfPresent(String.self, forKey: .location))
            ?? (try? c.decodeIfPresent(String.self, forKey: .city))
            ?? ""

        self.years = (try? c.decodeIfPresent([Int].self, forKey: .years)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(circuitKey, forKey: .circuitKey)
        try c.encode(name, forKey: .circuitName)
        try c.encode(countryName, forKey: .countryName)
        try c.encode(location, forKey: .location)
        try c.encode(years, forKey: .years)
    }

    /// Decodes a MultiViewer `/api/v1/circuits` response formatted as either a JSON dictionary
    /// keyed by circuit key string (`{"7": {...}}`) or a JSON array (`[{...}]`).
    public static func decodeIndex(from data: Data) throws -> [MultiViewerCircuitIndexEntry] {
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw CircuitDataError.decodingFailed("Invalid MultiViewer circuit index JSON: \(error.localizedDescription)")
        }

        var entries: [MultiViewerCircuitIndexEntry] = []

        if let dict = jsonObject as? [String: Any] {
            for (keyString, rawValue) in dict {
                guard let obj = rawValue as? [String: Any] else { continue }
                let fallbackKey = Int(keyString)
                let circuitKey = parseInt(obj["circuitKey"] ?? obj["key"] ?? obj["circuit_key"]) ?? fallbackKey
                guard let resolvedKey = circuitKey else { continue }

                let name = parseString(obj["circuitName"] ?? obj["name"] ?? obj["shortName"] ?? obj["circuit_short_name"])
                    ?? "Circuit \(resolvedKey)"
                let country = parseString(obj["countryName"] ?? obj["country"] ?? obj["country_name"]) ?? ""
                let location = parseString(obj["location"] ?? obj["city"]) ?? ""
                let years = parseIntArray(obj["years"])

                entries.append(
                    MultiViewerCircuitIndexEntry(
                        circuitKey: resolvedKey,
                        name: name,
                        countryName: country,
                        location: location,
                        years: years
                    )
                )
            }
        } else if let array = jsonObject as? [[String: Any]] {
            for obj in array {
                guard let resolvedKey = parseInt(obj["circuitKey"] ?? obj["key"] ?? obj["circuit_key"]) else {
                    continue
                }
                let name = parseString(obj["circuitName"] ?? obj["name"] ?? obj["shortName"] ?? obj["circuit_short_name"])
                    ?? "Circuit \(resolvedKey)"
                let country = parseString(obj["countryName"] ?? obj["country"] ?? obj["country_name"]) ?? ""
                let location = parseString(obj["location"] ?? obj["city"]) ?? ""
                let years = parseIntArray(obj["years"])

                entries.append(
                    MultiViewerCircuitIndexEntry(
                        circuitKey: resolvedKey,
                        name: name,
                        countryName: country,
                        location: location,
                        years: years
                    )
                )
            }
        } else {
            throw CircuitDataError.decodingFailed("Expected JSON dictionary or array for MultiViewer circuit index.")
        }

        return entries.sorted { $0.circuitKey < $1.circuitKey }
    }
}

/// Client for fetching and disk-caching F1 circuit geometries from the public MultiViewer API.
public actor MultiViewerCircuitClient {
    public static let defaultBaseURL = URL(string: "https://api.multiviewer.app/api/v1/circuits")!

    private let session: URLSession
    private let baseURL: URL
    public let cacheDirectory: URL

    public init(
        session: URLSession = .shared,
        cacheDirectory: URL? = nil,
        baseURL: URL = MultiViewerCircuitClient.defaultBaseURL
    ) {
        self.session = session
        self.baseURL = baseURL
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = cachesRoot
                .appendingPathComponent("PitWallSpatial", isDirectory: true)
                .appendingPathComponent("circuits", isDirectory: true)
        }
    }

    /// Returns the disk-cache URL for a specific `{circuit_key}_{year}.json` file.
    public func cachedCircuitURL(circuitKey: Int, year: Int) -> URL {
        cacheDirectory.appendingPathComponent("\(circuitKey)_\(year).json")
    }

    /// Fetches the list of available circuits from `https://api.multiviewer.app/api/v1/circuits`.
    public func fetchCircuitIndex() async throws -> [MultiViewerCircuitIndexEntry] {
        var request = URLRequest(url: baseURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await performRequest(request)
        guard (200..<300).contains(response.statusCode) else {
            throw CircuitDataError.httpStatus(response.statusCode, body: String(data: data, encoding: .utf8))
        }
        return try MultiViewerCircuitIndexEntry.decodeIndex(from: data)
    }

    /// Fetches circuit geometry for `(circuitKey, year)` from disk cache when present,
    /// otherwise queries MultiViewer and caches the raw JSON atomically on disk.
    public func fetchCircuit(circuitKey: Int, year: Int) async throws -> CircuitLayout {
        let fileURL = cachedCircuitURL(circuitKey: circuitKey, year: year)

        if FileManager.default.fileExists(atPath: fileURL.path),
           let cachedData = try? Data(contentsOf: fileURL),
           let cachedCircuit = try? Self.decodeCircuit(
               from: cachedData,
               fallbackCircuitKey: circuitKey,
               fallbackYear: year
           ) {
            return cachedCircuit
        }

        let endpointURL = baseURL
            .appendingPathComponent("\(circuitKey)")
            .appendingPathComponent("\(year)")

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await performRequest(request)
        guard (200..<300).contains(response.statusCode) else {
            throw CircuitDataError.httpStatus(response.statusCode, body: String(data: data, encoding: .utf8))
        }

        let layout = try Self.decodeCircuit(
            from: data,
            fallbackCircuitKey: circuitKey,
            fallbackYear: year
        )

        // Persist raw JSON only after successful decode so corrupt responses never poison cache.
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Caching failure should not break returning a valid decoded layout.
        }

        return layout
    }

    /// Flexible decoder supporting MultiViewer circuit JSON shapes:
    /// - Top-level `x`, `y`, optional `z`, `rotation`, `circuitKey`, `circuitName`, `countryName`, `location`
    /// - `corners` with nested `trackPosition: {x, y}` or flat `X`/`Y`/`x`/`y`
    /// - `marshalSectors` mapped to wrapped closed-circuit index/fraction ranges
    public static func decodeCircuit(
        from data: Data,
        fallbackCircuitKey: Int = 0,
        fallbackYear: Int = 2025
    ) throws -> CircuitLayout {
        let rootObject: Any
        do {
            rootObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw CircuitDataError.decodingFailed("Invalid MultiViewer circuit JSON: \(error.localizedDescription)")
        }

        guard let root = rootObject as? [String: Any] else {
            throw CircuitDataError.decodingFailed("Expected top-level JSON object for MultiViewer circuit.")
        }

        let xs = parseDoubleArray(root["x"] ?? root["X"])
        let ys = parseDoubleArray(root["y"] ?? root["Y"])
        let zs = parseDoubleArray(root["z"] ?? root["Z"])

        let pointCount = min(xs.count, ys.count)
        guard pointCount > 0 else {
            throw CircuitDataError.missingData("MultiViewer circuit payload contains no track x/y coordinates.")
        }

        var trackPoints: [SIMD3<Float>] = []
        trackPoints.reserveCapacity(pointCount)
        for i in 0..<pointCount {
            let zVal = i < zs.count ? zs[i] : 0.0
            trackPoints.append(SIMD3<Float>(Float(xs[i]), Float(ys[i]), Float(zVal)))
        }

        let circuitKey = parseInt(root["circuitKey"] ?? root["key"] ?? root["circuit_key"]) ?? fallbackCircuitKey
        let year = parseInt(root["year"]) ?? fallbackYear
        let name = parseString(root["circuitName"] ?? root["name"] ?? root["shortName"] ?? root["circuit_short_name"])
            ?? "Circuit \(circuitKey)"
        let country = parseString(root["countryName"] ?? root["country"] ?? root["country_name"]) ?? ""
        let location = parseString(root["location"] ?? root["city"]) ?? ""
        let rotation = Float(parseDouble(root["rotation"]) ?? 0.0)

        let rawCorners = (root["corners"] as? [[String: Any]]) ?? []
        let corners: [CircuitCorner] = rawCorners.enumerated().compactMap { index, obj in
            guard let parsedPos = extractPosition(from: obj) else { return nil }
            let number = parseInt(obj["number"]) ?? (index + 1)
            let letter = parseString(obj["letter"]) ?? ""
            let angle = Float(parseDouble(obj["angle"]) ?? 0.0)
            let length = Float(parseDouble(obj["length"]) ?? 0.0)
            let zValue: Float
            if parsedPos.hasZ {
                zValue = parsedPos.point.z
            } else {
                let nearestIdx = nearestTrackPointIndex(to: parsedPos.point, in: trackPoints)
                zValue = trackPoints[nearestIdx].z
            }
            return CircuitCorner(
                number: number,
                letter: letter,
                position: SIMD3<Float>(parsedPos.point.x, parsedPos.point.y, zValue),
                angle: angle,
                length: length
            )
        }

        let rawSectors = (root["marshalSectors"] as? [[String: Any]]) ?? []
        let arc = closedLoopArcLengths(for: trackPoints)
        let marshalSectors = buildMarshalSectors(from: rawSectors, trackPoints: trackPoints, arc: arc)
        // The sampled racing line uses decimeters and can differ from official lap length.
        let kilometers = arc.total / 10_000

        return CircuitLayout(
            circuitKey: circuitKey,
            year: year,
            name: name,
            country: country,
            location: location,
            rotation: rotation,
            trackPoints: trackPoints,
            estimatedLapKilometers: kilometers.isFinite && kilometers > 0 ? kilometers : nil,
            corners: corners,
            marshalSectors: marshalSectors
        )
    }

    // MARK: - Private Helpers

    private func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CircuitDataError.cancelled
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                throw CircuitDataError.cancelled
            }
            throw CircuitDataError.transportError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CircuitDataError.invalidResponse
        }
        return (data, httpResponse)
    }

    private struct ExtractedPoint {
        let point: SIMD3<Float>
        let hasZ: Bool
    }

    private static func extractPosition(from obj: [String: Any]) -> ExtractedPoint? {
        if let nested = obj["trackPosition"] as? [String: Any] {
            return parseXYObject(nested)
        }
        return parseXYObject(obj)
    }

    private static func parseXYObject(_ obj: [String: Any]) -> ExtractedPoint? {
        guard let x = parseDouble(obj["x"] ?? obj["X"]),
              let y = parseDouble(obj["y"] ?? obj["Y"]) else {
            return nil
        }
        let zOpt = parseDouble(obj["z"] ?? obj["Z"])
        return ExtractedPoint(
            point: SIMD3<Float>(Float(x), Float(y), Float(zOpt ?? 0.0)),
            hasZ: zOpt != nil
        )
    }

    private static func buildMarshalSectors(
        from rawSectors: [[String: Any]],
        trackPoints: [SIMD3<Float>],
        arc: (cumulative: [Double], total: Double)
    ) -> [MarshalSector] {
        guard !rawSectors.isEmpty, !trackPoints.isEmpty else { return [] }

        let n = trackPoints.count
        let (cumulativeDistances, totalLength) = arc

        struct IntermediateSector {
            let number: Int
            let position: SIMD3<Float>
            let angle: Float
            let length: Float
            let nearestIndex: Int
        }

        var intermediates: [IntermediateSector] = []
        intermediates.reserveCapacity(rawSectors.count)

        for (index, obj) in rawSectors.enumerated() {
            guard let parsedPos = extractPosition(from: obj) else { continue }
            let number = parseInt(obj["number"]) ?? (index + 1)
            let angle = Float(parseDouble(obj["angle"]) ?? 0.0)
            let length = Float(parseDouble(obj["length"]) ?? 0.0)
            let nearestIdx = nearestTrackPointIndex(to: parsedPos.point, in: trackPoints)
            let zVal = parsedPos.hasZ ? parsedPos.point.z : trackPoints[nearestIdx].z

            intermediates.append(
                IntermediateSector(
                    number: number,
                    position: SIMD3<Float>(parsedPos.point.x, parsedPos.point.y, zVal),
                    angle: angle,
                    length: length,
                    nearestIndex: nearestIdx
                )
            )
        }

        guard !intermediates.isEmpty else { return [] }

        // Sort around the closed circuit centerline so adjacent sectors define contiguous ranges.
        let ordered = intermediates.sorted {
            if $0.nearestIndex != $1.nearestIndex {
                return $0.nearestIndex < $1.nearestIndex
            }
            return $0.number < $1.number
        }

        var built: [MarshalSector] = []
        built.reserveCapacity(ordered.count)

        for i in ordered.indices {
            let current = ordered[i]
            let startIdx = current.nearestIndex
            let endIdx: Int
            let fracStart: Float
            let fracEnd: Float

            if ordered.count == 1 {
                endIdx = n - 1
                fracStart = 0.0
                fracEnd = 1.0
            } else {
                let nextIdx = ordered[(i + 1) % ordered.count].nearestIndex
                if nextIdx == startIdx {
                    endIdx = startIdx
                    let f = totalLength > 0 ? Float(cumulativeDistances[startIdx] / totalLength) : 0.0
                    fracStart = f
                    fracEnd = f
                } else {
                    endIdx = (nextIdx - 1 + n) % n
                    fracStart = totalLength > 0 ? Float(cumulativeDistances[startIdx] / totalLength) : Float(startIdx) / Float(max(n, 1))
                    if nextIdx == 0 {
                        fracEnd = 1.0
                    } else {
                        fracEnd = totalLength > 0 ? Float(cumulativeDistances[nextIdx] / totalLength) : Float(nextIdx) / Float(max(n, 1))
                    }
                }
            }

            built.append(
                MarshalSector(
                    number: current.number,
                    position: current.position,
                    angle: current.angle,
                    length: current.length,
                    trackStartIndex: startIdx,
                    trackEndIndex: endIdx,
                    trackFractionStart: min(max(fracStart, 0), 1),
                    trackFractionEnd: min(max(fracEnd, 0), 1)
                )
            )
        }

        return built.sorted { $0.number < $1.number }
    }

    private static func nearestTrackPointIndex(to point: SIMD3<Float>, in trackPoints: [SIMD3<Float>]) -> Int {
        var bestIndex = 0
        var bestDistSq = Float.greatestFiniteMagnitude
        for i in trackPoints.indices {
            let tp = trackPoints[i]
            let dx = tp.x - point.x
            let dy = tp.y - point.y
            let d2 = dx * dx + dy * dy
            if d2 < bestDistSq {
                bestDistSq = d2
                bestIndex = i
            }
        }
        return bestIndex
    }

    private static func closedLoopArcLengths(for points: [SIMD3<Float>]) -> (cumulative: [Double], total: Double) {
        guard !points.isEmpty else { return ([], 0) }
        var cumulative = Array(repeating: 0.0, count: points.count)
        var total = 0.0
        if points.count > 1 {
            for i in 1..<points.count {
                let d = Double(simd_distance(SIMD2<Float>(points[i - 1].x, points[i - 1].y), SIMD2<Float>(points[i].x, points[i].y)))
                total += d
                cumulative[i] = total
            }
            let closeD = Double(simd_distance(SIMD2<Float>(points[points.count - 1].x, points[points.count - 1].y), SIMD2<Float>(points[0].x, points[0].y)))
            total += closeD
        }
        return (cumulative, total)
    }
}

// MARK: - Loose JSON Value Parsers

private func parseInt(_ value: Any?) -> Int? {
    if let int = value as? Int { return int }
    if let num = value as? NSNumber { return num.intValue }
    if let str = value as? String { return Int(str.trimmingCharacters(in: .whitespaces)) }
    return nil
}

private func parseDouble(_ value: Any?) -> Double? {
    if let d = value as? Double { return d }
    if let f = value as? Float { return Double(f) }
    if let i = value as? Int { return Double(i) }
    if let num = value as? NSNumber { return num.doubleValue }
    if let str = value as? String { return Double(str.trimmingCharacters(in: .whitespaces)) }
    return nil
}

private func parseString(_ value: Any?) -> String? {
    if let s = value as? String { return s }
    return nil
}

private func parseIntArray(_ value: Any?) -> [Int] {
    guard let array = value as? [Any] else { return [] }
    return array.compactMap { parseInt($0) }
}

private func parseDoubleArray(_ value: Any?) -> [Double] {
    guard let array = value as? [Any] else { return [] }
    return array.compactMap { parseDouble($0) }
}
