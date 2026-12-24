import Foundation

/// One authenticated SignalR session. Credentials stay on the F1 timing host.
public final class F1TimingConnection: NSObject, URLSessionTaskDelegate, Sendable {
    public enum Failure: LocalizedError {
        case rejected(Int), invalid, unavailable, disconnected
        public var errorDescription: String? {
            switch self {
            case .rejected(let code) where [401, 403].contains(code):
                "F1 declined live timing access. Check your subscription and sign in again."
            case .rejected(let code): "F1 timing returned HTTP \(code)."
            case .invalid: "F1 returned an unexpected timing response."
            case .unavailable: "No live F1 session is available right now."
            case .disconnected: "F1 timing disconnected. Reconnect from Race Hub."
            }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static let topics = ["SessionInfo", "SessionStatus", "DriverList", "TimingData", "TimingAppData",
                         "ExtrapolatedClock", "TrackStatus", "RaceControlMessages", "LapCount", "Position.z", "CarData.z"]
    static let separator = "\u{1e}"

    func messages(token: String) -> (stream: AsyncThrowingStream<Data, Error>, cancel: @Sendable () -> Void) {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = Task {
            defer { session.invalidateAndCancel() }
            do {
                try await receive(token: token, session: session, stream: continuation)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel(); session.invalidateAndCancel() }
        return (stream, { continuation.finish() })
    }

    private func receive(token: String, session: URLSession,
                         stream: AsyncThrowingStream<Data, Error>.Continuation) async throws {
        var request = URLRequest(url: URL(string: "https://livetiming.formula1.com/signalrcore/negotiate?negotiateVersion=1")!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
        guard http.statusCode == 200 else { throw Failure.rejected(http.statusCode) }
        guard let negotiation = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = (negotiation["connectionToken"] ?? negotiation["connectionId"]) as? String
        else { throw Failure.invalid }
        var url = URLComponents(string: "wss://livetiming.formula1.com/signalrcore")!
        url.queryItems = [URLQueryItem(name: "id", value: id)]
        request.url = url.url
        request.httpMethod = "GET"
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 8 * 1024 * 1024
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        try await socket.send(.string(#"{"protocol":"json","version":1}"# + Self.separator))
        var handshake = true
        var pending = Data()
        let ping = Task {
            do {
                try await Task.sleep(for: .seconds(20))
                while !Task.isCancelled {
                    try await socket.send(.string(#"{"type":6}"# + Self.separator))
                    try await Task.sleep(for: .seconds(12))
                }
            } catch {}
        }
        defer { ping.cancel() }
        while !Task.isCancelled {
            switch try await socket.receive() {
            case .data(let bytes): pending.append(bytes)
            case .string(let text): pending.append(contentsOf: text.utf8)
            @unknown default: throw Failure.invalid
            }
            guard pending.count <= socket.maximumMessageSize else { throw Failure.invalid }
            while let end = pending.firstIndex(of: 30) {
                let record = Data(pending[..<end])
                pending.removeSubrange(...end)
                if handshake {
                    guard let response = try JSONSerialization.jsonObject(with: record) as? [String: Any],
                          response["error"] == nil else { throw Failure.invalid }
                    handshake = false
                    let subscription: [String: Any] = ["type": 1, "invocationId": "1",
                                                       "target": "Subscribe", "arguments": [Self.topics]]
                    let payload = try JSONSerialization.data(withJSONObject: subscription)
                    try await socket.send(.string(String(decoding: payload, as: UTF8.self) + Self.separator))
                } else {
                    stream.yield(record)
                }
            }
        }
    }
}
