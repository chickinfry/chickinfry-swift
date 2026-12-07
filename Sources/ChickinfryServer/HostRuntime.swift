#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

@_spi(Generated) public struct HostRequest: Sendable {
    @TaskLocal fileprivate static var boundRequest: HostRequest?
    public static var current: HostRequest? { boundRequest }
    private let runtime: HostRuntime
    private let invocation: Int32
    let rid: UInt64

    fileprivate init(runtime: HostRuntime, invocation: Int32, rid: UInt64) {
        self.runtime = runtime
        self.invocation = invocation
        self.rid = rid
    }

    fileprivate func owns(_ runtime: HostRuntime, invocation: Int32) -> Bool {
        self.runtime === runtime && self.invocation == invocation
    }

    public func database(_ frame: Data) async throws -> Data {
        try await runtime.perform(invocation, channel: .database, bytes: frame)
    }

    public func environment(_ name: String) async throws -> Data {
        try await runtime.perform(invocation, channel: .environment, bytes: HostFrame.encode(["name": .string(name)]))
    }

    func storage(_ frame: [String: HostValue]) async throws -> Data {
        try await runtime.perform(invocation, channel: .storage, bytes: HostFrame.encode(frame))
    }

    func realtime(_ frame: [String: HostValue]) async throws {
        _ = try await runtime.perform(invocation, channel: .realtime, bytes: HostFrame.encode(frame))
    }

    public func log(level: String, message: String, fields: [String: LogValue]? = nil) async {
        struct Record: Encodable {
            let level: String
            let message: String
            let fields: [String: LogValue]?
        }
        guard ["debug", "info", "warn", "error"].contains(level),
              let bytes = try? JSONEncoder().encode(Record(level: level, message: message, fields: fields)),
              bytes.count <= 4 << 20 else { return }
        _ = try? await runtime.perform(invocation, channel: .log, bytes: bytes)
    }
}

struct HostCall: Sendable {
    let id: Int32
    let channel: HostChannel
    let bytes: Data
}

enum CommitTransmission: Int32, Sendable { case unobserved = 0, notStarted = 1, mayHaveStarted = 2 }
enum RequestPhase: Sendable, Equatable { case running, finishing, stopping }
enum TransactionPhase: Sendable, Equatable {
    case idle, beginning, active(UInt64), committing(UInt64), rollingBack(UInt64)
    case committed, rolledBack, commitUnknown, discarded
}

struct RequestSnapshot: Sendable, Equatable {
    var phase: RequestPhase = .running
    var transaction: TransactionPhase = .idle
    var outcomeUnknown: Bool? = false
    var cleanupComplete = false
}

enum HostRequestAccess: Sendable {
    case operation
    case authHook(lease: UInt64?)
}

actor HostRuntime {
    private struct Request {
        let rid: UInt64
        let access: HostRequestAccess
        var state = RequestSnapshot()
        var task: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var response: ServerResponse?
        var finish: Int32?
        var cancellingFinish = false
    }
    private struct Pending {
        let invocation: Int32
        let operation: String
        let continuation: CheckedContinuation<Data, any Error>?
        let requestedCapabilities: Bool
        var transmission: CommitTransmission = .unobserved
        var responseComplete = false
    }

    private let send: @Sendable (HostCall) -> Void
    private let settle: @Sendable (Int32, ServerResponse) -> Void
    private var requests: [Int32: Request] = [:]
    private var pending: [Int32: Pending] = [:]
    private var nextCall: Int32 = 1
    private var lastInvocation: Int32 = 0

    init(send: @escaping @Sendable (HostCall) -> Void, settle: @escaping @Sendable (Int32, ServerResponse) -> Void) {
        self.send = send
        self.settle = settle
    }

    func start(_ invocation: Int32, rid: UInt64, deadlineNanoseconds: UInt64? = nil, cancelled: Bool = false,
               access: HostRequestAccess = .operation,
               operation: @escaping @Sendable () async throws -> ServerResponse) throws {
        guard invocation > lastInvocation, rid > 0, rid <= 9_007_199_254_740_991,
              !requests.values.contains(where: { $0.rid == rid }) else { throw HostFailure.invalidFrame }
        lastInvocation = invocation
        requests[invocation] = Request(rid: rid, access: access)
        let host = HostRequest(runtime: self, invocation: invocation, rid: rid)
        requests[invocation]?.task = Task {
            let response: ServerResponse
            do {
                try Task.checkCancellation()
                response = try await HostRequest.$boundRequest.withValue(host) { try await operation() }
            }
            catch { response = .failure("operation_failed", status: 500) }
            taskCompleted(invocation, response: response)
        }
        if let deadlineNanoseconds {
            requests[invocation]?.deadline = Task {
                do { try await Task.sleep(nanoseconds: deadlineNanoseconds) }
                catch { return }
                cancel(invocation)
            }
        }
        if cancelled || Task.isCancelled { cancel(invocation) }
    }

    func snapshot(_ invocation: Int32) -> RequestSnapshot? { requests[invocation]?.state }

    func perform(_ invocation: Int32, channel: HostChannel, bytes: Data) async throws -> Data {
        try Task.checkCancellation()
        guard requests[invocation]?.state.phase == .running else { throw CancellationError() }
        guard HostRequest.current?.owns(self, invocation: invocation) == true else { throw HostFailure.invalidFrame }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    try Task.checkCancellation()
                    guard let request = requests[invocation], request.state.phase == .running else { throw CancellationError() }
                    let (frame, operation, requestedCapabilities) = try HostFrame.request(channel, bytes: bytes, rid: request.rid)
                    let call = try allocateCall()
                    switch request.access {
                    case .operation:
                        if channel == .database {
                            try transition(invocation, operation: operation, frame: bytes)
                        }
                    case .authHook(let borrowed):
                        guard channel == .database, operation == "exec", let borrowed,
                              try HostFrame.decode(bytes)["lease"]?.handle == borrowed else {
                            throw HostFailure.invalidFrame
                        }
                    }
                    pending[call] = Pending(invocation: invocation, operation: operation, continuation: continuation,
                                            requestedCapabilities: requestedCapabilities)
                    send(HostCall(id: call, channel: channel, bytes: frame))
                } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            if channel != .log { Task { await self.cancel(invocation) } }
        }
    }

    private func transition(_ invocation: Int32, operation: String, frame: Data) throws {
        guard var request = requests[invocation] else { throw CancellationError() }
        let lease = try HostFrame.decode(frame)["lease"]?.handle
        switch operation {
        case "begin":
            guard [.idle, .committed, .rolledBack].contains(request.state.transaction) else { throw HostFailure.invalidFrame }
            request.state.transaction = .beginning
        case "exec", "commit", "rollback":
            guard let lease, request.state.transaction == .active(lease) else { throw HostFailure.invalidFrame }
            if operation == "commit" { request.state.transaction = .committing(lease) }
            if operation == "rollback" { request.state.transaction = .rollingBack(lease) }
        default: break
        }
        requests[invocation] = request
    }

    func observeCommit(_ call: Int32, transmission: CommitTransmission, responseComplete: Bool) {
        guard var value = pending[call], value.operation == "commit" else { return }
        // Evidence can advance to transmission/response, never erase an earlier observation.
        if transmission != .unobserved, value.transmission != .mayHaveStarted { value.transmission = transmission }
        value.responseComplete = value.responseComplete || responseComplete
        pending[call] = value
    }

    func receive(_ call: Int32, succeeded: Bool, bytes: Data) {
        guard let value = pending.removeValue(forKey: call), var request = requests[value.invocation] else { return }
        if value.operation == "finish" {
            guard request.finish == call else { return }
            if succeeded, (try? HostFrame.response("finish", bytes: bytes)) == [:] {
                request.state.cleanupComplete = true
                requests[value.invocation] = request
                settleIfComplete(value.invocation)
            } else {
                request.state.phase = .stopping
                requests[value.invocation] = request
            }
            return
        }
        do {
            guard succeeded else { throw HostFailure.transport }
            let frame = try HostFrame.response(value.operation, bytes: bytes, requestedCapabilities: value.requestedCapabilities)
            let code: String?
            if case .string(let error) = frame["error"] { code = error } else { code = nil }
            switch value.operation {
            // An explicit invalid_host_call opened nothing, so the guest may retry begin without capabilities.
            case "begin": request.state.transaction = code == nil ? .active(frame["lease"]!.handle!) : code == "invalid_host_call" ? .idle : .discarded
            case "commit":
                request.state.transaction = code == "commit_unknown" ? .commitUnknown : code == nil ? .committed : .discarded
                request.state.outcomeUnknown = code == "commit_unknown"
            case "rollback": request.state.transaction = code == nil ? .rolledBack : .discarded
            default: break
            }
            requests[value.invocation] = request
            if let code { value.continuation?.resume(throwing: HostFailure(code: code)) }
            else { value.continuation?.resume(returning: bytes) }
        } catch {
            if value.operation == "log" {
                value.continuation?.resume(throwing: error)
                return
            }
            classifyInterruptedCommit(value, state: &request.state)
            if value.operation == "begin" || value.operation == "rollback" { request.state.transaction = .discarded }
            requests[value.invocation] = request
            value.continuation?.resume(throwing: error)
            cancel(value.invocation)
        }
    }

    func cancel(_ invocation: Int32) {
        guard var request = requests[invocation] else { return }
        request.state.phase = .stopping
        request.deadline?.cancel()
        let interrupted = pending.filter { $0.value.invocation == invocation && $0.value.operation != "finish" }
        for (call, value) in interrupted {
            pending.removeValue(forKey: call)
            classifyInterruptedCommit(value, state: &request.state)
            value.continuation?.resume(throwing: CancellationError())
        }
        switch request.state.transaction {
        case .beginning, .active, .rollingBack: request.state.transaction = .discarded
        default: break
        }
        request.task?.cancel()
        if case .authHook = request.access {
            requests.removeValue(forKey: invocation)
            settle(invocation, .failure("operation_failed", status: 500))
            return
        }
        requests[invocation] = request
        beginFinish(invocation, cancel: true)
    }

    private func classifyInterruptedCommit(_ value: Pending, state: inout RequestSnapshot) {
        guard value.operation == "commit" else { return }
        if value.responseComplete || value.transmission == .notStarted {
            state.outcomeUnknown = false
            state.transaction = .discarded
        } else if value.transmission == .mayHaveStarted {
            state.outcomeUnknown = true
            state.transaction = .commitUnknown
        } else {
            state.outcomeUnknown = nil
            state.transaction = .discarded
        }
    }

    private func taskCompleted(_ invocation: Int32, response: ServerResponse) {
        guard var request = requests[invocation] else { return }
        for (call, value) in pending where value.invocation == invocation && value.operation == "log" {
            pending.removeValue(forKey: call)
            value.continuation?.resume(throwing: CancellationError())
        }
        let hasPendingCalls = pending.values.contains(where: { $0.invocation == invocation })
        if case .authHook = request.access {
            if hasPendingCalls {
                cancel(invocation)
            } else {
                request.deadline?.cancel()
                requests.removeValue(forKey: invocation)
                settle(invocation, response)
            }
            return
        }
        request.response = request.state.phase == .stopping || hasPendingCalls ? .failure("operation_failed", status: 500) : response
        request.task = nil
        request.deadline?.cancel()
        requests[invocation] = request
        if request.state.phase == .running {
            if hasPendingCalls {
                cancel(invocation)
            } else {
                requests[invocation]?.state.phase = .finishing
                if case .active = request.state.transaction { requests[invocation]?.state.transaction = .discarded }
                beginFinish(invocation, cancel: false)
            }
        }
        settleIfComplete(invocation)
    }

    private func beginFinish(_ invocation: Int32, cancel: Bool) {
        guard var request = requests[invocation], !request.state.cleanupComplete,
              request.finish == nil || (cancel && !request.cancellingFinish) else { return }
        if let old = request.finish { pending.removeValue(forKey: old) }
        guard let call = try? allocateCall(), let frame = try? HostFrame.encode([
            "rid": .integer(Int64(request.rid)), "cancel": .bool(cancel)
        ]) else { return }
        request.finish = call
        request.cancellingFinish = cancel
        requests[invocation] = request
        pending[call] = Pending(invocation: invocation, operation: "finish", continuation: nil, requestedCapabilities: false)
        send(HostCall(id: call, channel: .finish, bytes: frame))
    }

    private func settleIfComplete(_ invocation: Int32) {
        guard let request = requests[invocation], request.state.cleanupComplete, let response = request.response else { return }
        requests.removeValue(forKey: invocation)
        settle(invocation, response)
    }

    private func allocateCall() throws -> Int32 {
        guard nextCall < Int32.max else { throw HostFailure.invalidFrame }
        defer { nextCall += 1 }
        return nextCall
    }
}
