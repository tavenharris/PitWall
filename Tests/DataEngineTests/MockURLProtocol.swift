import Foundation

/// Thread-safe `URLProtocol` mock for unit tests with zero live network access.
///
/// Each mock `URLSession` stamps requests with a unique `X-PitWall-MockID` HTTP header so
/// concurrent Swift Testing tests stay completely isolated.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    static let mockIDHeader = "X-PitWall-MockID"

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var handlers: [String: Handler] = [:]

        func set(_ handler: @escaping Handler, for id: String) {
            lock.lock()
            handlers[id] = handler
            lock.unlock()
        }

        func handler(for id: String) -> Handler? {
            lock.lock()
            let h = handlers[id]
            lock.unlock()
            return h
        }

        func remove(for id: String) {
            lock.lock()
            handlers.removeValue(forKey: id)
            lock.unlock()
        }
    }

    private static let registry = Registry()

    static func makeSession(handler: @escaping Handler) -> (URLSession, () -> Void) {
        let id = UUID().uuidString
        registry.set(handler, for: id)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [mockIDHeader: id]
        let session = URLSession(configuration: config)

        let cleanup: () -> Void = {
            session.invalidateAndCancel()
            registry.remove(for: id)
        }
        return (session, cleanup)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: mockIDHeader) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: Self.mockIDHeader),
              let handler = Self.registry.handler(for: id) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        _value += 1
        return _value
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    func withValue<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&_value)
    }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
}
