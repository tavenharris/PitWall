import Foundation

/// Errors thrown by OpenF1 and MultiViewer ingestion clients.
public enum OpenF1Error: Error, Sendable, LocalizedError, Equatable {
    case invalidURL(String)
    case httpStatus(Int, body: String?)
    case rateLimitExceeded(attempts: Int, retryAfter: TimeInterval?)
    case decodingFailed(String)
    case missingData(String)
    case invalidResponse
    case cancelled
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            "Invalid URL: \(url)"
        case .httpStatus(let code, let body):
            if let body, !body.isEmpty {
                "HTTP \(code): \(body)"
            } else {
                "HTTP error \(code)"
            }
        case .rateLimitExceeded(let attempts, let retryAfter):
            if let retryAfter {
                "Rate limit exceeded after \(attempts) attempts (retry after \(String(format: "%.1f", retryAfter))s)."
            } else {
                "Rate limit exceeded after \(attempts) attempts."
            }
        case .decodingFailed(let detail):
            "Failed to decode response: \(detail)"
        case .missingData(let detail):
            "Missing data: \(detail)"
        case .invalidResponse:
            "Received invalid HTTP response."
        case .cancelled:
            "Request was cancelled."
        case .transportError(let detail):
            "Network transport error: \(detail)"
        }
    }
}

/// Thread-safe actor enforcing request pacing (default <= 3 req/s) and exponential backoff
/// with `Retry-After` handling for HTTP 429 and 503 responses.
public actor RateLimiter {
    public let requestsPerSecond: Double
    public let minInterval: TimeInterval
    public let maxRetries: Int
    public let baseBackoffSeconds: TimeInterval
    public let maxBackoffSeconds: TimeInterval

    private let nowProvider: @Sendable () -> TimeInterval
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private var nextAllowedTime: TimeInterval?

    public init(
        requestsPerSecond: Double = 3.0,
        maxRetries: Int = 3,
        baseBackoffSeconds: TimeInterval = 1.0,
        maxBackoffSeconds: TimeInterval = 30.0,
        now: (@Sendable () -> TimeInterval)? = nil,
        sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil
    ) {
        let safeRPS = max(requestsPerSecond, 0.001)
        self.requestsPerSecond = safeRPS
        self.minInterval = 1.0 / safeRPS
        self.maxRetries = max(maxRetries, 0)
        self.baseBackoffSeconds = max(baseBackoffSeconds, 0)
        self.maxBackoffSeconds = max(maxBackoffSeconds, 0)
        self.nowProvider = now ?? { ProcessInfo.processInfo.systemUptime }
        self.sleeper = sleep ?? { seconds in
            guard seconds > 0 else { return }
            let nanos = UInt64((seconds * 1_000_000_000.0).rounded())
            try await Task.sleep(nanoseconds: nanos)
        }
    }

    /// Reserves a request slot and sleeps as needed so average dispatch rate stays <= `requestsPerSecond`.
    public func acquire() async throws {
        try Task.checkCancellation()
        let current = nowProvider()
        let scheduled: TimeInterval
        if let next = nextAllowedTime, next > current {
            scheduled = next
        } else {
            scheduled = current
        }
        nextAllowedTime = scheduled + minInterval

        let waitDuration = scheduled - current
        if waitDuration > 0 {
            try await sleeper(waitDuration)
            try Task.checkCancellation()
        }
    }

    /// Pushes the earliest next allowed request forward (e.g., when a server replies with 429 `Retry-After`).
    public func notifyBackoff(seconds: TimeInterval) {
        guard seconds > 0 else { return }
        let target = nowProvider() + min(seconds, maxBackoffSeconds)
        if let next = nextAllowedTime {
            nextAllowedTime = max(next, target)
        } else {
            nextAllowedTime = target
        }
    }

    /// Computes retry wait time for HTTP 429 / 503, honoring `Retry-After` (seconds or HTTP-date) when present.
    public func retryDelay(
        forAttempt attempt: Int,
        statusCode: Int,
        retryAfterHeader: String?
    ) -> TimeInterval? {
        guard statusCode == 429 || statusCode == 503 else { return nil }
        if let parsed = Self.parseRetryAfter(retryAfterHeader, now: Date()) {
            return min(max(parsed, 0), maxBackoffSeconds)
        }
        let exponential = baseBackoffSeconds * pow(2.0, Double(max(attempt, 0)))
        return min(exponential, maxBackoffSeconds)
    }

    /// Executes an HTTP request through `session`, enforcing pacing and retrying 429/503 responses.
    public func fetch(
        request: URLRequest,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        var lastRetryAfter: TimeInterval?

        for attempt in 0...maxRetries {
            try await acquire()

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch is CancellationError {
                throw OpenF1Error.cancelled
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    throw OpenF1Error.cancelled
                }
                throw OpenF1Error.transportError(error.localizedDescription)
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw OpenF1Error.invalidResponse
            }

            let status = httpResponse.statusCode
            if (200..<300).contains(status) {
                return (data, httpResponse)
            }

            let retryHeader = httpResponse.value(forHTTPHeaderField: "Retry-After")
            if status == 429 || status == 503 {
                let delay = retryDelay(
                    forAttempt: attempt,
                    statusCode: status,
                    retryAfterHeader: retryHeader
                ) ?? min(baseBackoffSeconds, maxBackoffSeconds)
                lastRetryAfter = delay

                if attempt < maxRetries {
                    notifyBackoff(seconds: delay)
                    continue
                }

                if status == 429 {
                    throw OpenF1Error.rateLimitExceeded(attempts: attempt + 1, retryAfter: lastRetryAfter)
                }
            }

            let bodyText = String(data: data, encoding: .utf8)
            throw OpenF1Error.httpStatus(status, body: bodyText)
        }

        throw OpenF1Error.rateLimitExceeded(attempts: maxRetries + 1, retryAfter: lastRetryAfter)
    }

    /// Parses an HTTP `Retry-After` header formatted as delta-seconds or RFC-7231 HTTP-date.
    public static func parseRetryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }

        if let seconds = TimeInterval(raw), seconds.isFinite {
            return max(0, seconds)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }
}
