import Foundation

/// Rate-limited async client for the OpenF1 v1 REST API (`https://api.openf1.org/v1`).
///
/// Historical sessions (2024–2026 Replay Mode) require no API key. For real-time endpoints,
/// pass an optional Bearer token at initialization or via `setAPIToken(_:)`.
public actor OpenF1Client {
    public static let defaultBaseURL = URL(string: "https://api.openf1.org/v1")!

    public let baseURL: URL
    public let rateLimiter: RateLimiter

    private let session: URLSession
    private var apiToken: String?

    public init(
        baseURL: URL = OpenF1Client.defaultBaseURL,
        apiToken: String? = nil,
        session: URLSession = .shared,
        rateLimiter: RateLimiter = RateLimiter(requestsPerSecond: 3.0)
    ) {
        self.baseURL = baseURL
        self.apiToken = apiToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
        self.rateLimiter = rateLimiter
    }

    /// Updates or clears the Bearer API token sent on subsequent requests.
    public func setAPIToken(_ token: String?) {
        let cleaned = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiToken = (cleaned?.isEmpty == false) ? cleaned : nil
    }

    // MARK: - REST Endpoints

    public func fetchSessions(year: Int? = nil, sessionType: String? = nil) async throws -> [OpenF1Session] {
        var params: [(String, String, String)] = []
        if let year {
            params.append(("year", "=", "\(year)"))
        }
        if let sessionType, !sessionType.isEmpty {
            params.append(("session_type", "=", sessionType))
        }
        return try await get(path: "sessions", parameters: params)
    }

    public func fetchDrivers(sessionKey: Int) async throws -> [OpenF1Driver] {
        try await get(path: "drivers", parameters: [("session_key", "=", "\(sessionKey)")])
    }

    public func fetchLocations(
        sessionKey: Int,
        driverNumber: Int? = nil,
        from: Date? = nil,
        to: Date? = nil
    ) async throws -> [OpenF1Location] {
        var params: [(String, String, String)] = [("session_key", "=", "\(sessionKey)")]
        if let driverNumber {
            params.append(("driver_number", "=", "\(driverNumber)"))
        }
        if let from {
            params.append(("date", ">=", OpenF1DateParser.format(from)))
        }
        if let to {
            params.append(("date", "<", OpenF1DateParser.format(to)))
        }
        return try await get(path: "location", parameters: params)
    }

    public func fetchCarData(
        sessionKey: Int,
        driverNumber: Int? = nil,
        from: Date? = nil,
        to: Date? = nil
    ) async throws -> [OpenF1CarData] {
        var params: [(String, String, String)] = [("session_key", "=", "\(sessionKey)")]
        if let driverNumber {
            params.append(("driver_number", "=", "\(driverNumber)"))
        }
        if let from {
            params.append(("date", ">=", OpenF1DateParser.format(from)))
        }
        if let to {
            params.append(("date", "<", OpenF1DateParser.format(to)))
        }
        return try await get(path: "car_data", parameters: params)
    }

    func fetchResults(sessionKey: Int) async throws -> [OpenF1Result] {
        try await get(path: "session_result", parameters: [("session_key", "=", String(sessionKey))])
    }

    func fetchIntervals(sessionKey: Int) async throws -> ReplayIntervals {
        let rows: [OpenF1Interval] = try await get(path: "intervals", parameters: [("session_key", "=", String(sessionKey))])
        return ReplayIntervals(rows)
    }

    public func fetchPositions(sessionKey: Int) async throws -> [OpenF1Position] {
        try await get(path: "position", parameters: [("session_key", "=", String(sessionKey))])
    }

    public func fetchLaps(sessionKey: Int, driverNumber: Int? = nil) async throws -> [OpenF1Lap] {
        var params: [(String, String, String)] = [("session_key", "=", "\(sessionKey)")]
        if let driverNumber {
            params.append(("driver_number", "=", "\(driverNumber)"))
        }
        return try await get(path: "laps", parameters: params)
    }

    public func fetchStints(sessionKey: Int, driverNumber: Int? = nil) async throws -> [OpenF1Stint] {
        var params: [(String, String, String)] = [("session_key", "=", "\(sessionKey)")]
        if let driverNumber {
            params.append(("driver_number", "=", "\(driverNumber)"))
        }
        return try await get(path: "stints", parameters: params)
    }

    public func fetchPitStops(sessionKey: Int, driverNumber: Int? = nil) async throws -> [OpenF1Pit] {
        var params: [(String, String, String)] = [("session_key", "=", "\(sessionKey)")]
        if let driverNumber {
            params.append(("driver_number", "=", "\(driverNumber)"))
        }
        do {
            return try await get(path: "pit", parameters: params)
        } catch OpenF1Error.httpStatus(404, let body) where Self.isEmptyResultsBody(body) {
            // Some sessions (Austin qualifying 11392) have timing but no pit records.
            return []
        }
    }

    public func fetchRaceControl(sessionKey: Int) async throws -> [OpenF1RaceControl] {
        try await get(path: "race_control", parameters: [("session_key", "=", "\(sessionKey)")])
    }

    // MARK: - Chunked Replay Fetching

    /// Fetches location samples across `[from, to)` in rate-limited time slices.
    public func fetchChunkedLocations(
        sessionKey: Int,
        driverNumber: Int? = nil,
        from: Date,
        to: Date,
        chunkDurationSeconds: TimeInterval = 30.0
    ) async throws -> [OpenF1Location] {
        guard from < to else { return [] }
        let chunkDuration = max(chunkDurationSeconds, 1.0)
        var cursor = from
        var results: [OpenF1Location] = []

        while cursor < to {
            try Task.checkCancellation()
            let windowEnd = min(cursor.addingTimeInterval(chunkDuration), to)
            do {
                let chunk = try await fetchLocations(
                    sessionKey: sessionKey,
                    driverNumber: driverNumber,
                    from: cursor,
                    to: windowEnd
                )
                results.append(contentsOf: chunk)
            } catch OpenF1Error.httpStatus(404, let body) where Self.isEmptyResultsBody(body) {
                // OpenF1 returns 404 "No results found." for empty time windows.
            }
            cursor = windowEnd
        }

        return results.sorted { $0.date < $1.date }
    }

    /// Fetches car telemetry samples across `[from, to)` in rate-limited time slices.
    public func fetchChunkedCarData(
        sessionKey: Int,
        driverNumber: Int? = nil,
        from: Date,
        to: Date,
        chunkDurationSeconds: TimeInterval = 30.0
    ) async throws -> [OpenF1CarData] {
        guard from < to else { return [] }
        let chunkDuration = max(chunkDurationSeconds, 1.0)
        var cursor = from
        var results: [OpenF1CarData] = []

        while cursor < to {
            try Task.checkCancellation()
            let windowEnd = min(cursor.addingTimeInterval(chunkDuration), to)
            do {
                let chunk = try await fetchCarData(
                    sessionKey: sessionKey,
                    driverNumber: driverNumber,
                    from: cursor,
                    to: windowEnd
                )
                results.append(contentsOf: chunk)
            } catch OpenF1Error.httpStatus(404, let body) where Self.isEmptyResultsBody(body) {
                // OpenF1 returns 404 "No results found." for empty time windows.
            }
            cursor = windowEnd
        }

        return results.sorted { $0.date < $1.date }
    }

    // MARK: - Request Execution

    private func get<T: Decodable>(
        path: String,
        parameters: [(String, String, String)]
    ) async throws -> T {
        let url = try buildURL(path: path, parameters: parameters)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiToken, !apiToken.isEmpty {
            request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
        }

        let (data, _) = try await rateLimiter.fetch(request: request, session: session)
        let decoder = OpenF1DateParser.makeDecoder()
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw OpenF1Error.decodingFailed("\(path): \(error.localizedDescription)")
        }
    }

    private func buildURL(path: String, parameters: [(String, String, String)]) throws -> URL {
        let endpoint = baseURL.appendingPathComponent(path)
        guard !parameters.isEmpty else { return endpoint }

        // Encode keys, comparison operators (`>=`, `<`), and values per RFC 3986 so Swift 6
        // `URLComponents.percentEncodedQuery` accepts them cleanly while preserving OpenF1 semantics.
        var keyAndValueAllowed = CharacterSet.urlQueryAllowed
        keyAndValueAllowed.remove(charactersIn: "&=+<> ")
        var operatorAllowed = CharacterSet(charactersIn: "=")
        operatorAllowed.formIntersection(CharacterSet.urlQueryAllowed)

        let queryParts: [String] = parameters.map { key, op, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: keyAndValueAllowed) ?? key
            let encodedOp = op.addingPercentEncoding(withAllowedCharacters: operatorAllowed) ?? op
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: keyAndValueAllowed) ?? value
            return "\(encodedKey)\(encodedOp)\(encodedValue)"
        }

        let queryString = queryParts.joined(separator: "&")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw OpenF1Error.invalidURL(endpoint.absoluteString)
        }
        components.percentEncodedQuery = queryString
        guard let url = components.url else {
            throw OpenF1Error.invalidURL("\(endpoint.absoluteString)?\(queryString)")
        }
        return url
    }

    private static func isEmptyResultsBody(_ body: String?) -> Bool {
        guard let body = body?.lowercased() else { return false }
        return body.contains("no results")
    }
}
