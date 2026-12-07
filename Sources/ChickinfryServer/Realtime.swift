#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// The grant returned by a declared realtime subscription operation.
public struct RealtimeSubscription: Sendable {
    fileprivate let channel: String
    fileprivate let requestID: UInt64?

    @_spi(Generated) public func _grant() throws -> [String: String] {
        guard let requestID, requestID == HostRequest.current?.rid else {
            throw OperationError(code: "operation_failed", status: 500)
        }
        guard !channel.isEmpty else { throw OperationError(code: "invalid_argument", status: 400) }
        return ["channel": channel]
    }
}

/// Realtime operations scoped to the current request.
public struct Realtime: Sendable {
    let host: HostRequest?

    /// Publishes one event on a channel and completes once the engine confirmed
    /// it. The payload is any encodable JSON value; engine rejections keep their
    /// public code and status, and an unconfirmed outcome reads as
    /// realtime_publish_outcome_unknown.
    public func publish(_ channel: String, _ payload: some Encodable) async throws {
        let value: HostValue
        do {
            value = try JSONDecoder().decode(HostValue.self, from: JSONEncoder().encode(payload))
        } catch {
            throw OperationError(code: "operation_failed", status: 500)
        }
        try await invoke("publish", ["channel": .string(channel), "payload": value])
    }

    /// Grants access to the channel selected by the current operation.
    public func subscribe(_ channel: String) -> RealtimeSubscription {
        RealtimeSubscription(channel: channel, requestID: host?.rid)
    }

    /// Closes the user's open connections in the current project.
    public func disconnect(_ userId: String) async throws {
        guard !userId.isEmpty else { throw OperationError(code: "invalid_argument", status: 400) }
        try await invoke("disconnect", ["userId": .string(userId)])
    }

    private func invoke(_ operation: String, _ input: [String: HostValue]) async throws {
        try Task.checkCancellation()
        guard let host else { throw OperationError(code: "service_unavailable", status: 503) }
        do {
            try await host.realtime(["op": .string(operation), "input": .object(input)])
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as OperationError {
            throw error
        } catch let error as HostFailure {
            if error.code == "binding_unavailable" {
                throw OperationError(code: "service_unavailable", status: 503)
            }
            if let status = Self.errorStatuses[error.code] {
                throw OperationError(code: error.code, status: status)
            }
            throw OperationError(code: "operation_failed", status: 500)
        } catch {
            throw OperationError(code: "operation_failed", status: 500)
        }
    }

    static let errorStatuses: [String: Int] = [
        "invalid_argument": 400, "unauthenticated": 401, "unauthorized_project": 403, "origin_denied": 403,
        "not_found": 404, "conflict": 409, "realtime_busy": 409, "realtime_route_expired": 409,
        "request_too_large": 413, "realtime_publish_outcome_unknown": 503, "realtime_unavailable": 503,
    ]
}
