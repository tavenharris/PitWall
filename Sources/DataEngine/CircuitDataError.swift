import Foundation

public enum CircuitDataError: Error, Sendable, LocalizedError, Equatable {
    case httpStatus(Int, body: String?)
    case decodingFailed(String)
    case missingData(String)
    case invalidResponse
    case cancelled
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code, let body):
            if let body, !body.isEmpty {
                "HTTP \(code): \(body)"
            } else {
                "HTTP error \(code)"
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
