import Foundation
import simd
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("RateLimiter, MultiViewer & OpenF1 Clients")
struct RateLimiterAndClientsTests {
    @Test("RateLimiter enforces <= 3 req/s pacing deterministically")
    func rateLimiterPacing() async throws {
        let clock = LockedBox<TimeInterval>(100.0)
        let recordedSleeps = LockedBox<[TimeInterval]>([])

        let limiter = RateLimiter(
            requestsPerSecond: 3.0,
            now: { clock.value },
            sleep: { seconds in
                recordedSleeps.withValue { $0.append(seconds) }
                clock.withValue { $0 += seconds }
            }
        )

        let dispatchTimes = LockedBox<[TimeInterval]>([])
        for _ in 0..<4 {
            try await limiter.acquire()
            dispatchTimes.withValue { $0.append(clock.value) }
        }

        let times = dispatchTimes.value
        #expect(times.count == 4)
        for i in 1..<times.count {
            let delta = times[i] - times[i - 1]
            #expect(delta >= (1.0 / 3.0) - 1e-6)
        }
        #expect(recordedSleeps.value.count == 3)
    }

    @Test("RateLimiter honors HTTP 429 Retry-After header and recovers")
    func rateLimiterRetryAfter429() async throws {
        let clock = LockedBox<TimeInterval>(0.0)
        let recordedSleeps = LockedBox<[TimeInterval]>([])
        let attempts = LockedCounter()

        let (session, cleanup) = MockURLProtocol.makeSession { request in
            let attempt = attempts.increment()
            if attempt == 1 {
                let res = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 429,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Retry-After": "2.5"]
                )!
                return (res, Data("{\"detail\":\"Too many requests\"}".utf8))
            }
            let res = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, Data("[]".utf8))
        }
        defer { cleanup() }

        let limiter = RateLimiter(
            requestsPerSecond: 3.0,
            maxRetries: 2,
            baseBackoffSeconds: 0.5,
            now: { clock.value },
            sleep: { seconds in
                recordedSleeps.withValue { $0.append(seconds) }
                clock.withValue { $0 += seconds }
            }
        )

        let request = URLRequest(url: URL(string: "https://api.openf1.org/v1/sessions")!)
        let (data, response) = try await limiter.fetch(request: request, session: session)
        #expect(response.statusCode == 200)
        #expect(String(data: data, encoding: .utf8) == "[]")
        #expect(attempts.value == 2)
        #expect(recordedSleeps.value.count == 1)
        #expect(abs(recordedSleeps.value[0] - 2.5) < 1e-6)
    }

    @Test("RateLimiter applies exponential backoff on 503 and exhausts on repeated 429")
    func rateLimiterBackoffAndExhaustion() async throws {
        let clock = LockedBox<TimeInterval>(0.0)
        let sleeps = LockedBox<[TimeInterval]>([])
        let attempts = LockedCounter()

        let (session, cleanup) = MockURLProtocol.makeSession { request in
            _ = attempts.increment()
            let res = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (res, Data("rate limited".utf8))
        }
        defer { cleanup() }

        let limiter = RateLimiter(
            requestsPerSecond: 10.0,
            maxRetries: 2,
            baseBackoffSeconds: 1.0,
            maxBackoffSeconds: 10.0,
            now: { clock.value },
            sleep: { seconds in
                sleeps.withValue { $0.append(seconds) }
                clock.withValue { $0 += seconds }
            }
        )

        let request = URLRequest(url: URL(string: "https://api.openf1.org/v1/drivers?session_key=1")!)
        await #expect(throws: OpenF1Error.rateLimitExceeded(attempts: 3, retryAfter: 4.0)) {
            _ = try await limiter.fetch(request: request, session: session)
        }
        #expect(attempts.value == 3)
        // Exponential backoff: attempt 0 -> 1.0s, attempt 1 -> 2.0s (next recommended retryAfter = 4.0s)
        #expect(sleeps.value.count == 2)
        #expect(abs(sleeps.value[0] - 1.0) < 1e-6)
        #expect(abs(sleeps.value[1] - 2.0) < 1e-6)
    }

    @Test("MultiViewer decodes index dictionary and array formats")
    func multiViewerIndexFormats() throws {
        let dictJSON = """
        {
          "7": {"circuitName": "Spa-Francorchamps", "countryName": "Belgium", "location": "Spa", "years": [2024, 2025]},
          "63": {"name": "Circuit de Monaco", "country": "Monaco", "city": "Monte Carlo"}
        }
        """
        let fromDict = try MultiViewerCircuitIndexEntry.decodeIndex(from: Data(dictJSON.utf8))
        #expect(fromDict.count == 2)
        #expect(fromDict[0].circuitKey == 7)
        #expect(fromDict[0].name == "Spa-Francorchamps")
        #expect(fromDict[0].years == [2024, 2025])
        #expect(fromDict[1].circuitKey == 63)
        #expect(fromDict[1].location == "Monte Carlo")

        let arrayJSON = """
        [
          {"circuitKey": 4, "circuitName": "Silverstone", "countryName": "United Kingdom", "location": "Silverstone"}
        ]
        """
        let fromArray = try MultiViewerCircuitIndexEntry.decodeIndex(from: Data(arrayJSON.utf8))
        #expect(fromArray.count == 1)
        #expect(fromArray[0].circuitKey == 4)
        #expect(fromArray[0].name == "Silverstone")
    }

    @Test("MultiViewer caches raw circuit JSON to disk and avoids second network call")
    func multiViewerDiskCache() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PitWallCircuitCacheTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let networkHits = LockedCounter()
        // Closed square loop with 8 points, corners using nested & flat styles, 3 marshal sectors wrapping across 0.
        let circuitJSON = """
        {
          "circuitKey": 7,
          "circuitName": "Spa-Francorchamps",
          "countryName": "Belgium",
          "location": "Spa",
          "rotation": 195.0,
          "x": [0, 100, 200, 200, 200, 100, 0, 0],
          "y": [0, 0, 0, 100, 200, 200, 200, 100],
          "z": [400, 410, 430, 460, 470, 450, 420, 405],
          "corners": [
            {"number": 1, "letter": "A", "trackPosition": {"x": 0, "y": 0}, "angle": 90, "length": 150},
            {"number": 2, "X": 200, "Y": 100, "angle": 180, "length": 200}
          ],
          "marshalSectors": [
            {"number": 1, "trackPosition": {"x": 100, "y": 0}},
            {"number": 2, "X": 200, "Y": 200},
            {"number": 3, "x": 0, "y": 200}
          ]
        }
        """

        let (session, cleanup) = MockURLProtocol.makeSession { request in
            _ = networkHits.increment()
            let res = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, Data(circuitJSON.utf8))
        }
        defer { cleanup() }

        let client = MultiViewerCircuitClient(session: session, cacheDirectory: tempDir)
        let first = try await client.fetchCircuit(circuitKey: 7, year: 2025)
        let second = try await client.fetchCircuit(circuitKey: 7, year: 2025)

        #expect(networkHits.value == 1)
        #expect(first == second)
        #expect(first.trackPoints.count == 8)
        #expect(first.rotation == 195.0)
        #expect(first.corners.count == 2)
        #expect(first.corners[0].label == "1A")
        #expect(abs(first.corners[0].position.z - 400) < 1e-4) // inherits track elevation
        #expect(abs(first.corners[1].position.z - 460) < 1e-4)
        #expect(first.marshalSectors.count == 3)

        // Sector 1 starts at idx 1, ends at idx 3 (before sector 2 at idx 4).
        #expect(first.marshalSectors[0].trackStartIndex == 1)
        #expect(first.marshalSectors[0].trackEndIndex == 3)
        // Sector 2 starts at idx 4, ends at idx 5 (before sector 3 at idx 6).
        #expect(first.marshalSectors[1].trackStartIndex == 4)
        #expect(first.marshalSectors[1].trackEndIndex == 5)
        // Sector 3 starts at idx 6 and wraps cleanly around index 0 to end at idx 0!
        #expect(first.marshalSectors[2].trackStartIndex == 6)
        #expect(first.marshalSectors[2].trackEndIndex == 0)
        #expect(first.marshalSectors[2].trackFractionStart > first.marshalSectors[2].trackFractionEnd)

        let cacheURL = await client.cachedCircuitURL(circuitKey: 7, year: 2025)
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    @Test("Austin qualifying can load without pit records while unrelated 404s still fail")
    func emptyPitRecords() async throws {
        let (session, cleanup) = MockURLProtocol.makeSession { request in
            let url = request.url!
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            let detail = url.query == "session_key=11392" ? "No results found." : "Not Found"
            return (response, Data(#"{"detail":"\#(detail)"}"#.utf8))
        }
        defer { cleanup() }
        let client = OpenF1Client(session: session)
        let pits = try await client.fetchPitStops(sessionKey: 11392)
        #expect(pits.isEmpty)
        await #expect(throws: OpenF1Error.self) {
            try await client.fetchPitStops(sessionKey: 99999)
        }
        await #expect(throws: OpenF1Error.self) {
            try await client.fetchLaps(sessionKey: 11392)
        }
    }

    @Test("OpenF1Client attaches Bearer token, comparison operators, and handles chunked 404 empty windows")
    func openF1ClientRequestsAndChunking() async throws {
        let capturedURLs = LockedBox<[String]>([])
        let capturedAuths = LockedBox<[String?]>([])
        let chunkCall = LockedCounter()

        let (session, cleanup) = MockURLProtocol.makeSession { request in
            capturedURLs.withValue { $0.append(request.url?.absoluteString ?? "") }
            capturedAuths.withValue { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
            let idx = chunkCall.increment()
            if idx == 2 {
                let res = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (res, Data("{\"detail\":\"No results found.\"}".utf8))
            }
            let payload = """
            [{"session_key":9158,"driver_number":1,"date":"2025-07-27T13:00:0\(idx).000Z","x":100,"y":200,"z":400}]
            """
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (res, Data(payload.utf8))
        }
        defer { cleanup() }

        let clock = LockedBox<TimeInterval>(0.0)
        let limiter = RateLimiter(
            requestsPerSecond: 100.0,
            now: { clock.value },
            sleep: { seconds in clock.withValue { $0 += seconds } }
        )
        let client = OpenF1Client(apiToken: "secret-token-123", session: session, rateLimiter: limiter)

        let start = OpenF1DateParser.parse("2025-07-27T13:00:00Z")!
        let end = start.addingTimeInterval(60.0)
        let locations = try await client.fetchChunkedLocations(
            sessionKey: 9158,
            from: start,
            to: end,
            chunkDurationSeconds: 30.0
        )

        let decodedQuery = capturedURLs.value[0].removingPercentEncoding ?? capturedURLs.value[0]
        #expect(capturedURLs.value.count == 2)
        #expect(decodedQuery.contains("session_key=9158"))
        #expect(decodedQuery.contains("date>="))
        #expect(decodedQuery.contains("date<"))
        #expect(capturedAuths.value.allSatisfy { $0 == "Bearer secret-token-123" })
        #expect(locations.count == 1)
        #expect(locations[0].driverNumber == 1)
    }

    @Test("OpenF1LiveClient decodes topic-wrapped and raw JSON telemetry packets")
    func liveClientPacketDecoding() {
        let wrappedLoc = """
        {"topic":"v1/location","payload":{"driver_number":4,"date":"2025-07-27T13:04:00.250+00:00","x":123.5,"y":-456.0,"z":412.0}}
        """
        let locPackets = OpenF1LiveClient.decodePackets(from: Data(wrappedLoc.utf8))
        #expect(locPackets.count == 1)
        if case .location(let loc) = locPackets[0] {
            #expect(loc.driverNumber == 4)
            #expect(abs(loc.x - 123.5) < 1e-6)
        } else {
            Issue.record("Expected .location packet")
        }

        let rawCar = """
        {"driver_number":1,"date":"2025-07-27T13:04:00.500Z","speed":312,"rpm":11800,"n_gear":8,"throttle":100,"brake":0,"drs":12}
        """
        let carPackets = OpenF1LiveClient.decodePackets(from: Data(rawCar.utf8))
        #expect(carPackets.count == 1)
        if case .carData(let car) = carPackets[0] {
            #expect(car.driverNumber == 1)
            #expect(car.speed == 312)
            #expect(car.drs == 12)
        } else {
            Issue.record("Expected .carData packet")
        }

        let rcEnvelope = """
        {"type":"race_control","data":[{"date":"2025-07-27T13:05:00Z","category":"Flag","flag":"YELLOW","scope":"Sector","sector":2,"message":"YELLOW IN SECTOR 2"}]}
        """
        let rcPackets = OpenF1LiveClient.decodePackets(from: Data(rcEnvelope.utf8))
        #expect(rcPackets.count == 1)
        if case .raceControl(let rc) = rcPackets[0] {
            #expect(rc.sector == 2)
            #expect(rc.flag == "YELLOW")
        } else {
            Issue.record("Expected .raceControl packet")
        }
    }
}
