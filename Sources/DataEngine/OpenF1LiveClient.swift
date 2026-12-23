import Foundation

/// Typed real-time telemetry packet yielded by `LiveTelemetryTransport`.
public enum LiveTelemetryPacket: Sendable {
    case location(OpenF1Location)
    case carData(OpenF1CarData)
    case raceControl(OpenF1RaceControl)
    case lap(OpenF1Lap)
    case stint(OpenF1Stint)
    case pit(OpenF1Pit)
    case status(String)
}

/// Abstract streaming transport so `LiveTelemetryStore` can swap live WebSocket ingestion with fakes in tests.
public protocol LiveTelemetryTransport: Sendable {
    func connect(sessionKey: Int?, apiToken: String?) -> AsyncStream<LiveTelemetryPacket>
    func disconnect()
}

/// OpenF1 live WebSocket / MQTT-over-WSS client yielding parsed `LiveTelemetryPacket` events.
///
/// Supports both enveloped topic JSON objects (`{"topic": "v1/location", "payload": {...}}` or
/// `{"type": "car_data", "data": [...]}`) and raw OpenF1 JSON objects/arrays detected by keys.
public final class OpenF1LiveClient: LiveTelemetryTransport, Sendable {
    public static let defaultWebSocketURL = URL(string: "wss://mqtt.openf1.org:8084/mqtt")!
    public static let defaultTopics: [String] = [
        "v1/location",
        "v1/car_data",
        "v1/race_control",
        "v1/laps",
        "v1/stints",
        "v1/pit"
    ]

    public let endpointURL: URL
    public let defaultAPIToken: String?
    public let topics: [String]
    private let session: URLSession
    private let state = ConnectionState()

    private final class ConnectionState: @unchecked Sendable {
        let lock = NSLock()
        var webSocketTask: URLSessionWebSocketTask?
        var readerTask: Task<Void, Never>?

        func replace(webSocketTask: URLSessionWebSocketTask?, readerTask: Task<Void, Never>?) {
            lock.lock()
            let oldReader = self.readerTask
            let oldSocket = self.webSocketTask
            self.webSocketTask = webSocketTask
            self.readerTask = readerTask
            lock.unlock()

            oldReader?.cancel()
            oldSocket?.cancel(with: .goingAway, reason: nil)
        }

        func clearIfCurrent(_ socket: URLSessionWebSocketTask) {
            lock.lock()
            if self.webSocketTask === socket {
                self.webSocketTask = nil
                self.readerTask = nil
            }
            lock.unlock()
        }

        func cancelAll() {
            replace(webSocketTask: nil, readerTask: nil)
        }
    }

    public init(
        endpointURL: URL = OpenF1LiveClient.defaultWebSocketURL,
        apiToken: String? = nil,
        session: URLSession = .shared,
        topics: [String] = OpenF1LiveClient.defaultTopics
    ) {
        self.endpointURL = endpointURL
        self.defaultAPIToken = apiToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
        self.topics = topics
    }

    public func connect(sessionKey: Int? = nil, apiToken: String? = nil) -> AsyncStream<LiveTelemetryPacket> {
        let resolvedToken: String? = {
            if let provided = apiToken?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
                return provided
            }
            if let def = defaultAPIToken, !def.isEmpty {
                return def
            }
            return nil
        }()

        var url = endpointURL
        if let sessionKey, var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false) {
            var items = components.queryItems ?? []
            items.append(URLQueryItem(name: "session_key", value: "\(sessionKey)"))
            components.queryItems = items
            if let updated = components.url {
                url = updated
            }
        }

        var request = URLRequest(url: url)
        if let resolvedToken {
            request.setValue("Bearer \(resolvedToken)", forHTTPHeaderField: "Authorization")
        }

        let session = self.session
        let state = self.state
        let topics = self.topics

        return AsyncStream { continuation in
            continuation.yield(.status("Connecting to live feed..."))

            let socketTask = session.webSocketTask(with: request)
            socketTask.resume()

            let reader = Task {
                // Send optional JSON topic subscription handshake for WSS JSON relays.
                if !topics.isEmpty {
                    let subscribePayload: [String: Any] = [
                        "action": "subscribe",
                        "topics": topics,
                        "session_key": sessionKey as Any
                    ]
                    if let handshake = try? JSONSerialization.data(withJSONObject: subscribePayload),
                       let text = String(data: handshake, encoding: .utf8) {
                        try? await socketTask.send(.string(text))
                    }
                }

                continuation.yield(.status("Live stream connected"))

                while !Task.isCancelled {
                    do {
                        let message = try await socketTask.receive()
                        let payloadData: Data
                        switch message {
                        case .data(let data):
                            payloadData = data
                        case .string(let text):
                            payloadData = Data(text.utf8)
                        @unknown default:
                            continue
                        }

                        let packets = Self.decodePackets(from: payloadData)
                        for packet in packets {
                            continuation.yield(packet)
                        }
                    } catch is CancellationError {
                        break
                    } catch {
                        continuation.yield(.status("Live stream disconnected: \(error.localizedDescription)"))
                        break
                    }
                }

                state.clearIfCurrent(socketTask)
                continuation.finish()
            }

            state.replace(webSocketTask: socketTask, readerTask: reader)

            continuation.onTermination = { _ in
                reader.cancel()
                socketTask.cancel(with: .goingAway, reason: nil)
                state.clearIfCurrent(socketTask)
            }
        }
    }

    public func disconnect() {
        state.cancelAll()
    }

    // MARK: - Payload Decoding

    /// Decodes one or more `LiveTelemetryPacket` items from a raw JSON message payload.
    public static func decodePackets(from data: Data) -> [LiveTelemetryPacket] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        let decoder = OpenF1DateParser.makeDecoder()

        if let array = root as? [[String: Any]] {
            return array.flatMap { decodeObject($0, hint: nil, decoder: decoder) }
        }

        if let dict = root as? [String: Any] {
            // Check for wrapper envelope (`topic` / `type` + `payload` / `data`).
            let hint = (dict["topic"] as? String) ?? (dict["type"] as? String)
            if let payload = dict["payload"] ?? dict["data"] {
                if let nestedObj = payload as? [String: Any] {
                    return decodeObject(nestedObj, hint: hint, decoder: decoder)
                }
                if let nestedArr = payload as? [[String: Any]] {
                    return nestedArr.flatMap { decodeObject($0, hint: hint, decoder: decoder) }
                }
                if let nestedString = payload as? String,
                   let nestedData = nestedString.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: nestedData) {
                    if let nestedObj = parsed as? [String: Any] {
                        return decodeObject(nestedObj, hint: hint, decoder: decoder)
                    }
                    if let nestedArr = parsed as? [[String: Any]] {
                        return nestedArr.flatMap { decodeObject($0, hint: hint, decoder: decoder) }
                    }
                }
            }

            return decodeObject(dict, hint: hint, decoder: decoder)
        }

        return []
    }

    private static func decodeObject(
        _ obj: [String: Any],
        hint: String?,
        decoder: JSONDecoder
    ) -> [LiveTelemetryPacket] {
        guard let objectData = try? JSONSerialization.data(withJSONObject: obj) else {
            return []
        }

        let lowerHint = (hint ?? "").lowercased()

        if lowerHint.contains("location") {
            if let loc = try? decoder.decode(OpenF1Location.self, from: objectData) {
                return [.location(loc)]
            }
        } else if lowerHint.contains("car_data") || lowerHint.contains("cardata") {
            if let car = try? decoder.decode(OpenF1CarData.self, from: objectData) {
                return [.carData(car)]
            }
        } else if lowerHint.contains("race_control") || lowerHint.contains("racecontrol") {
            if let rc = try? decoder.decode(OpenF1RaceControl.self, from: objectData) {
                return [.raceControl(rc)]
            }
        } else if lowerHint.contains("lap") {
            if let lap = try? decoder.decode(OpenF1Lap.self, from: objectData) {
                return [.lap(lap)]
            }
        } else if lowerHint.contains("stint") {
            if let stint = try? decoder.decode(OpenF1Stint.self, from: objectData) {
                return [.stint(stint)]
            }
        } else if lowerHint.contains("pit") {
            if let pit = try? decoder.decode(OpenF1Pit.self, from: objectData) {
                return [.pit(pit)]
            }
        } else if lowerHint.contains("status"), let message = obj["message"] as? String {
            return [.status(message)]
        }

        // Structural detection for un-enveloped OpenF1 JSON payloads.
        if obj["x"] != nil && obj["y"] != nil && obj["driver_number"] != nil {
            if let loc = try? decoder.decode(OpenF1Location.self, from: objectData) {
                return [.location(loc)]
            }
        }
        if (obj["n_gear"] != nil || obj["throttle"] != nil || obj["drs"] != nil || obj["rpm"] != nil)
            && obj["driver_number"] != nil {
            if let car = try? decoder.decode(OpenF1CarData.self, from: objectData) {
                return [.carData(car)]
            }
        }
        if obj["lap_number"] != nil
            && (obj["duration_sector_1"] != nil || obj["lap_duration"] != nil || obj["segments_sector_1"] != nil) {
            if let lap = try? decoder.decode(OpenF1Lap.self, from: objectData) {
                return [.lap(lap)]
            }
        }
        if obj["stint_number"] != nil || obj["compound"] != nil || obj["tyre_age_at_start"] != nil {
            if let stint = try? decoder.decode(OpenF1Stint.self, from: objectData) {
                return [.stint(stint)]
            }
        }
        if obj["pit_duration"] != nil || obj["stop_duration"] != nil {
            if let pit = try? decoder.decode(OpenF1Pit.self, from: objectData) {
                return [.pit(pit)]
            }
        }
        if obj["message"] != nil && (obj["category"] != nil || obj["flag"] != nil || obj["scope"] != nil) {
            if let rc = try? decoder.decode(OpenF1RaceControl.self, from: objectData) {
                return [.raceControl(rc)]
            }
        }

        return []
    }
}
