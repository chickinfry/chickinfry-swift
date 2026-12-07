import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Linux) && ClientTransport
import AsyncHTTPClient
import Glibc
import NIOCore
import NIOHTTP1
import NIOHTTPCompression
import NIOPosix
#elseif !canImport(Darwin)
#error("ClientTransport trait is required on this platform")
#endif

/// The JSON operation boundary used by generated clients.
public protocol Transport: Sendable {
    func invoke<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type
    ) async throws -> Output

    func invokePublic<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type
    ) async throws -> Output
}

extension Transport {
    public func invokePublic<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type
    ) async throws -> Output {
        try await invoke(operation, input: input, as: outputType)
    }
}

/// An HTTP implementation of the operation boundary.
public struct HTTPTransport: Transport, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let origin: String
    private let timeout: TimeInterval
    private let bearer: String?
    private let store: (any SessionStore)?
    private let signupScope: SignupDeviceScope?

    // Default reflection includes private credentials, so expose no stored properties.
    public var description: String { "HTTPTransport" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: EmptyCollection<Mirror.Child>(), displayStyle: .struct)
    }

    public init(origin: String, timeout: TimeInterval = 30) throws {
        self.origin = try Self.validateOrigin(origin)
        // The SDK deadline must also fit the monotonic nanosecond timer.
        guard timeout.isFinite, timeout > 0, timeout < Double(Int64.max) / 1_000_000_000 else {
            throw ClientError(code: "invalid_input", status: nil)
        }
        self.timeout = timeout
        self.bearer = nil
        self.store = nil
        self.signupScope = nil
    }

    private init(origin: String, timeout: TimeInterval, bearer: String?, store: (any SessionStore)?,
                 signupProject: String? = nil) {
        self.origin = origin
        self.timeout = timeout
        self.bearer = bearer
        self.store = store
        self.signupScope = signupProject.map { SignupDeviceScope(project: $0) }
    }

    @_spi(Generated)
    public func configuredSignupDevice(project: String) -> Self {
        #if os(iOS)
        guard store == nil, bearer == nil, !project.isEmpty else { return self }
        return Self(origin: origin, timeout: timeout, bearer: nil, store: nil, signupProject: project)
        #else
        return self
        #endif
    }

    @_spi(Generated)
    public func storedSignupAttempt() async throws -> (managed: Bool, attempt: String?) {
        guard let device = try await signupDevice() else { return (false, nil) }
        return (true, try await device.singleSignupAttempt())
    }

    private func signupDevice() async throws -> DeviceSessionStore? {
        if let device = store as? DeviceSessionStore { return device }
        guard let signupScope, store == nil, bearer == nil else { return nil }
        return try await signupScope.resolve(origin: origin)
    }

    /// Returns an explicit bearer copy, without session storage or automatic refresh.
    public func withBearer(_ token: String) throws -> Self {
        try Self.validateToken(token)
        return Self(origin: origin, timeout: timeout, bearer: token, store: nil)
    }

    /// Uses the store's shared refresh coordinator; the original transport is unchanged.
    public func withSession(_ store: any SessionStore) throws -> Self {
        guard store.origin == origin else { throw ClientError(code: "origin_mismatch", status: nil) }
        return Self(origin: origin, timeout: timeout, bearer: nil, store: store)
    }

    @_spi(DeviceStorage)
    public func rejectAuthentication(_ before: DeviceSnapshot) async throws {
        if let device = store as? any DeviceAuthenticationStore { try await device.rejectAuthentication(before) }
    }

    @_spi(DeviceStorage)
    public func acceptSession(_ session: SessionRecord, after before: DeviceSnapshot,
                               consuming attempt: DeviceAttempt? = nil,
                               confirmedEmail: String? = nil) async throws -> SessionRecord {
        guard session.origin == origin else { throw ClientError(code: "origin_mismatch", status: nil) }
        guard let store else { return session }
        _ = try await adoptDeviceSession(session, store: store, after: before,
                                         consuming: attempt, confirmedEmail: confirmedEmail)
        return session
    }

    private func adoptDeviceSession(_ session: SessionRecord, store: any SessionStore, after before: DeviceSnapshot,
                                    consuming attempt: DeviceAttempt? = nil,
                                    confirmedEmail: String? = nil) async throws -> SessionRecord? {
        var value = session
        value.deviceGeneration = before.generation
        value.deviceAuthGeneration = before.authGeneration
        let accepted = value
        let generation = try await store.coordinator.targetAuthenticationGeneration(before, session: session, consuming: attempt)
        let result = try await store.coordinator.acceptAuthenticated(accepted, store: store, authGeneration: generation,
                                                           localAuthGeneration: before.localAuthGeneration, lateIsEmpty: true,
                                                           recovery: DeviceRecovery(before: before, writtenSession: accepted, writtenAuthGeneration: generation, session: accepted,
                                                                                    authGeneration: generation, consuming: attempt,
                                                                                    consumingEmail: attempt?.email ?? confirmedEmail, ownsRefresh: false)) {
            if let device = store as? any DeviceAuthenticationStore {
                return try await store.coordinator.commitAuthentication(accepted, store: device, before: before,
                                                                         consuming: attempt, confirmedEmail: confirmedEmail)
            }
            try await store.save(accepted)
            return .persisted
        }
        if result != nil, let device = store as? DeviceSessionStore, let email = attempt?.email ?? confirmedEmail {
            await device.suppressConsumedSignup(email, after: before)
        }
        return result
    }

    static func validateToken(_ token: String) throws {
        guard token.utf8.count == 43,
              token.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw ClientError(code: "invalid_token", status: nil)
        }
    }

    public func invoke<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type = Output.self
    ) async throws -> Output {
        try await invoke(operation, input: input, as: outputType, isPublic: false)
    }

    public func invokePublic<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type = Output.self
    ) async throws -> Output {
        try await invoke(operation, input: input, as: outputType, isPublic: true)
    }

    func cachedRead<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type, isPublic: Bool, read: OfflineRead<Output>
    ) async throws -> Output {
        try await invoke(operation, input: input, as: outputType, isPublic: isPublic, read: read)
    }

    private func invoke<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type, isPublic: Bool, read: OfflineRead<Output>? = nil
    ) async throws -> Output {
        if store == nil, let device = try await signupDevice() {
            return try await withSession(device).invoke(operation, input: input, as: outputType, isPublic: isPublic, read: read)
        }
        let deadline = CallDeadline(timeout: timeout)
        #if CHICKINFRY_CONFORMANCE
        let observation = Conformance.call
        defer {
            observation?.select()
            observation?.observe("completed", immediate: true)
        }
        try await observation?.barrier("sdk-entered", nil)
        #endif
        _ = try deadline.remaining()
        guard operation.range(of: "\\A[A-Za-z_][A-Za-z0-9_]*\\.[A-Za-z_][A-Za-z0-9_]*\\z",
                              options: .regularExpression) != nil else {
            throw ClientError(code: "invalid_input", status: nil)
        }
        let body: Data
        do {
            let encoder = JSONEncoder()
            if read != nil { encoder.outputFormatting = .sortedKeys }
            body = try encoder.encode(input)
        } catch {
            throw ClientError(code: "invalid_input", status: nil)
        }
        guard body.count <= 4 * 1024 * 1024 else {
            throw ClientError(code: "request_too_large", status: nil)
        }
        guard (try? JSONSerialization.jsonObject(with: body)) is [String: Any],
              let url = URL(string: origin + "/" + operation) else {
            throw ClientError(code: "invalid_input", status: nil)
        }
        let signupDevice = store as? DeviceSessionStore
        let device = signupDevice.flatMap { $0.hasDurableState ? $0 : nil }
        if operation == "auth.logout", let signupDevice {
            return try await logout(device: signupDevice, url: url, body: body, deadline: deadline,
                                    as: outputType, isPublic: isPublic)
        }
        let authenticates = isPublic && ["auth.signin", "auth.signup", "auth.identity", "auth.verify_email"].contains(operation)
        let authInput = authenticates ? (try? JSONDecoder().decode(SignupTarget.self, from: body)) : nil
        let attemptID = authInput?.attempt
        let email = authInput?.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let started = Date()
        let signup = operation == "auth.signup" ? try await signupDevice?.reserveSignup(startedAt: started) : nil
        let switching = isPublic && ["auth.signin", "auth.identity", "auth.verify_email"].contains(operation)
            ? try await signupDevice?.prepareSignupAuthentication(verifying: operation == "auth.verify_email") : nil
        let snapshot = store == nil ? (record: nil, adopt: nil)
            : try await deadline.wait {
                try await invocationSession(authenticating: authenticates, attemptID: attemptID,
                                            confirmedEmail: email, prepared: switching)
            }
        let stored = snapshot.record
        guard store == nil || stored != nil || (isPublic && operation != "auth.refresh") else {
            throw ClientError(code: "missing_session", status: nil)
        }

        let cacheKey = device == nil ? nil : read.map { DeviceReadCache.key(operation: operation, revision: $0.revision, body: body) }

        func perform(_ session: SessionRecord?, adopt: SessionAdoption?, final: Bool) async throws -> Output {
            let accept: (@Sendable (Data, Int) async throws -> Void)?
            if let adopt {
                accept = { data, status in
                    if operation == "auth.signup", let pending = try? JSONDecoder().decode(PendingSignup.self, from: data) {
                        guard pending.accepted else { throw ClientError(code: "internal", status: status) }
                        if let signupDevice, let (before, reservation) = signup, let email {
                            try await signupDevice.saveSignup(id: pending.attempt, email: email, startedAt: started,
                                                              after: before, reservation: reservation)
                        }
                        return
                    }
                    guard let response = try? JSONDecoder().decode(RefreshOutput.self, from: data),
                          let record = try? response.record(origin: origin) else {
                        throw ClientError(code: "invalid_response", status: status)
                    }
                    #if CHICKINFRY_CONFORMANCE
                    Conformance.call?.credentials(record)
                    #endif
                    if let signupDevice, let (before, reservation) = signup {
                        do {
                            try await signupDevice.cancelSignup(reservation, after: before)
                        } catch let error as ClientError where error.detail == "device_storage_unavailable"
                            || error.detail == "device_storage_full" {
                            // The server already authenticated the client. Adoption can preserve the session in memory.
                        }
                    }
                    try await deadline.wait { try await adopt(record) }
                    if let signupDevice, let switching, let attemptID, operation == "auth.verify_email" {
                        do {
                            try await signupDevice.clearVerifiedOverflow(attemptID, after: switching)
                        } catch let error as ClientError where error.detail == "device_storage_unavailable"
                            || error.detail == "device_storage_full" {
                            // Keep the unconfirmed storage marker until it can be cleared or expires.
                        }
                    }
                }
            } else { accept = nil }
            let cacheSession = session.flatMap { $0.deviceAuthGeneration == nil ? nil : $0 }
            let transform: (@Sendable (Output, Data) async throws -> Output)?
            if let read, let device, let cacheKey, let cacheSession {
                transform = { output, wire in
                    let fields = try OfflineReadField.record(read.fields).project(JSONSerialization.jsonObject(with: wire))
                    let data = try JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes)
                    let entry = try await deadline.wait { try await device.readCache(cacheKey, session: cacheSession, response: data) }
                    return read.attach(output, entry?.metadata(fromCache: false) ?? .online)
                }
            } else if let read {
                transform = { output, _ in read.attach(output, .online) }
            } else { transform = nil }
            let output: Output
            do {
                output = try await exchange(url: url, body: body, bearer: operation == "auth.refresh" && store != nil
                                            ? nil : session?.accessToken ?? bearer,
                                            deadline: deadline, as: outputType, finalExchange: final,
                                            accept: accept, transform: transform)
            } catch let error as ClientError where error.connectionLoss && !final {
                guard let read, let device, let cacheKey, let cacheSession else { throw error }
                let entry = try await deadline.wait { try await device.readCache(cacheKey, session: cacheSession, response: nil) }
                guard let entry else { throw ClientError(code: "offline_cache_miss", status: nil) }
                guard let cached = try? JSONDecoder().decode(outputType, from: entry.data) else {
                    throw offlineStorageError(deviceError("device_storage_corrupt"))
                }
                return read.attach(cached, entry.metadata(fromCache: true))
            }
            if operation == "auth.logout", let store, let session {
                let removed = try await deadline.wait {
                    try await store.coordinator.clearAuthenticated(session, store: store)
                }
                #if CHICKINFRY_CONFORMANCE
                Conformance.call?.clear(session, removed)
                #endif
                _ = removed
            }
            return output
        }
        do {
            do {
                return try await perform(stored, adopt: snapshot.adopt, final: stored == nil || operation == "auth.refresh")
            } catch let rejection as ServerRejection where rejection.error.code == "invalid_token" && rejection.error.status == 401 {
                #if CHICKINFRY_CONFORMANCE
                try await observation?.barrier("both-originals-rejected", nil)
                #endif
                let error = rejection.error
                guard operation != "auth.refresh", let store, let stored else { throw error }
                let refreshed = try await deadline.wait {
                    try await refreshSession(stored, store: store)
                }
                let latest = try await deadline.wait {
                    try await invocationSession(authenticating: authenticates, attemptID: attemptID, confirmedEmail: email)
                }
                guard let refreshed, let session = latest.record, session.credential == refreshed.credential else {
                    throw ClientError(code: "session_changed", status: nil)
                }
                return try await perform(session, adopt: latest.adopt, final: true)
            }
        } catch let rejection as ServerRejection {
            if let signupDevice, let (before, reservation) = signup,
               let status = rejection.error.status, (400..<500).contains(status) {
                try await signupDevice.cancelSignup(reservation, after: before)
            }
            if let signupDevice, let switching, let status = rejection.error.status, (400..<500).contains(status) {
                try await signupDevice.rejectAuthentication(switching)
            }
            throw rejection.error
        }
    }

    private func logout<Output: Decodable & Sendable>(
        device: DeviceSessionStore, url: URL, body: Data, deadline: CallDeadline,
        as outputType: Output.Type, isPublic: Bool
    ) async throws -> Output {
        let before = try await deadline.wait { try await device.snapshot() }
        let stored = try before.session ?? before.state.session?.restore(generation: before.generation)
        var cleanupFailure: ClientError?
        do {
            guard try await deadline.wait({ try await device.logout(ifGeneration: before.generation) }) else {
                throw ClientError(code: "session_changed", status: nil)
            }
        } catch let failure as ClientError where failure.code == "offline_storage_error" {
            cleanupFailure = failure
        }
        #if CHICKINFRY_CONFORMANCE
        if let stored { Conformance.call?.clear(stored, true) }
        #endif
        guard stored != nil || isPublic else {
            throw cleanupFailure ?? ClientError(code: "missing_session", status: nil)
        }

        func revoke(_ session: SessionRecord?, final: Bool) async throws -> Output {
            try await exchange(url: url, body: body, bearer: session?.accessToken, deadline: deadline,
                               as: outputType, finalExchange: final)
        }
        let output: Output
        do {
            do { output = try await revoke(stored, final: stored == nil) }
            catch let rejection as ServerRejection
                where rejection.error.code == "invalid_token" && rejection.error.status == 401 {
                guard let stored, !before.state.refreshUncertain else { throw rejection }
                // Revoke with a rotated credential without restoring the signed-out login.
                let refreshed = try await exchangeRefresh(stored, deadline: deadline)
                guard stored.sameLogin(as: refreshed) else { throw ClientError(code: "session_changed", status: nil) }
                output = try await revoke(refreshed, final: true)
            }
        } catch {
            let remote = (error as? ServerRejection)?.error as (any Error)? ?? error
            if let cleanupFailure {
                throw ClientError(code: cleanupFailure.code, status: nil, underlying: remote, reason: cleanupFailure.reason)
            }
            throw remote
        }
        if let cleanupFailure { throw cleanupFailure }
        return output
    }

    private func refreshSession(_ stored: SessionRecord, store: any SessionStore) async throws -> SessionRecord? {
        try await store.coordinator.refresh(expected: stored, store: store) {
            try await exchangeRefresh(stored, deadline: CallDeadline(timeout: timeout))
        }
    }

    private func exchangeRefresh(_ stored: SessionRecord, deadline: CallDeadline) async throws -> SessionRecord {
        let bytes = try JSONEncoder().encode(RefreshInput(refresh_token: stored.refreshToken))
        let output: RefreshOutput = try await exchange(
            url: URL(string: origin + "/auth.refresh")!, body: bytes, bearer: nil,
            deadline: deadline, as: RefreshOutput.self)
        let refreshed = try output.record(origin: origin)
        #if CHICKINFRY_CONFORMANCE
        Conformance.call?.credentials(refreshed)
        #endif
        return refreshed
    }

    func realtimeRenewal() -> RealtimeRenewal? {
        guard let store else { return nil }
        return RealtimeRenewal(read: { try await invocationSession(authenticating: false).record },
                               refresh: { _ = try await refreshSession($0, store: store) })
    }

    private typealias SessionAdoption = @Sendable (SessionRecord) async throws -> Void

    private func invocationSession(authenticating: Bool, attemptID: String? = nil,
                                   confirmedEmail: String? = nil,
                                   prepared: DeviceSnapshot? = nil) async throws -> (record: SessionRecord?, adopt: SessionAdoption?) {
        guard let store else { return (nil, nil) }
        if let prepared {
            return (nil, { session in
                let consumed = prepared.attempts.first { $0.id == attemptID }
                let accepted = try await adoptDeviceSession(session, store: store, after: prepared,
                                                            consuming: consumed, confirmedEmail: confirmedEmail)
                guard accepted?.credential == session.credential else {
                    throw ClientError(code: "session_changed", status: nil)
                }
            })
        }
        if let memory = store as? MemoryStore {
            let snapshot = await memory.snapshot()
            try await store.coordinator.checkInvocation(snapshot.record)
            guard authenticating else { return (snapshot.record, nil) }
            return (snapshot.record, { try await memory.adopt($0, ifRevision: snapshot.revision) })
        }
        let epoch = authenticating ? await store.coordinator.authenticationEpoch : nil
        let record = try await loadSession(store, origin: origin, forInvocation: true)
        guard let epoch else { return (record, nil) }
        if let device = store as? any DeviceAuthenticationStore {
            let before = try await device.snapshot()
            guard !before.state.refreshUncertain, before.state.session == nil || before.session != nil else {
                throw ClientError(code: "refresh_blocked", status: nil)
            }
            guard before.session?.credential == record?.credential else {
                throw ClientError(code: "session_changed", status: nil)
            }
            return (record, { session in
                let consumed = before.attempts.first { $0.id == attemptID }
                let accepted = try await adoptDeviceSession(session, store: store, after: before,
                                                            consuming: consumed, confirmedEmail: confirmedEmail)
                guard accepted?.credential == session.credential else {
                    throw ClientError(code: "session_changed", status: nil)
                }
            })
        }
        return (record, { try await store.coordinator.adoptSession($0, store: store, expected: record, epoch: epoch) })
    }

    private func exchange<Output: Decodable & Sendable>(
        url: URL, body: Data, bearer: String?, deadline: CallDeadline, as outputType: Output.Type,
        finalExchange: Bool = false, accept: (@Sendable (Data, Int) async throws -> Void)? = nil,
        transform: (@Sendable (Output, Data) async throws -> Output)? = nil
    ) async throws -> Output {
        #if CHICKINFRY_CONFORMANCE
        let observation = Conformance.call
        observation?.exchange(immediate: finalExchange)
        #endif
        #if os(Linux) && ClientTransport
        let response = try await Self.exchangeLinux(url: url, body: body, bearer: bearer, deadline: deadline)
        #else
        let remaining = try deadline.remaining()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }

        let receiver = ResponseReceiver()
        #if CHICKINFRY_CONFORMANCE
        receiver.observation = observation
        #endif
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = remaining
        configuration.timeoutIntervalForResource = remaining
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        let networkTimeout = try deadline.remaining()
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(task: task, timeout: networkTimeout, continuation: continuation)
            }
        } onCancel: {
            receiver.fail(code: "cancelled")
        }
        #endif
        guard let status = response.status else {
            throw ClientError(code: "invalid_response", status: nil)
        }
        #if CHICKINFRY_CONFORMANCE
        observation?.inspect(Conformance.Buffers(
            exchange: response.observationID, response: { [weak response] in response?.body.count ?? 0 }, accumulated: { 0 },
            holdOwner: { [weak response] in
                guard let response else { return nil }
                return { withExtendedLifetime(response) {} }
            }))
        #endif
        guard Self.validUTF8(response.body) else {
            throw ClientError(code: "invalid_response", status: status)
        }
        if !(200..<300).contains(status) {
            let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: response.body)
            let code = envelope?.error
            let valid = code?.range(of: "\\A[a-z_]+\\z", options: .regularExpression) != nil
            guard valid else { throw ClientError(code: "invalid_response", status: status) }
            #if CHICKINFRY_CONFORMANCE
            observation?.confirmedOutcome()
            #endif
            throw ServerRejection(error: OperationError(code: code!, status: status, responseMessage: envelope?.message))
        }
        let output: Output
        do {
            guard (try JSONSerialization.jsonObject(with: response.body)) is [String: Any] else {
                throw ClientError(code: "invalid_response", status: status)
            }
            output = try JSONDecoder().decode(outputType, from: response.body)
        } catch {
            throw ClientError(code: "invalid_response", status: status)
        }
        do { _ = try deadline.remaining() }
        catch let error as ClientError { throw ClientError(code: error.detail, status: status) }
        #if CHICKINFRY_CONFORMANCE
        observation?.confirmedOutcome()
        #endif
        try await accept?(response.body, status)
        if let transform { return try await transform(output, response.body) }
        return output
    }

    private static func validUTF8(_ body: Data) -> Bool {
        var decoder = UTF8()
        var iterator = body.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let value): if value.value == 0 { return false }
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    static func validateOrigin(_ raw: String) throws -> String {
        let failure = ClientError(code: "invalid_origin", status: nil)
        // Inspect the raw authority before Foundation can normalize numeric hosts or escapes.
        guard !raw.contains("?"), !raw.contains("#"), !raw.contains("@"),
              !raw.contains("%"), !raw.contains("\\"),
              !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0)
                  || CharacterSet.controlCharacters.contains($0) }),
              let separator = raw.range(of: "://") else { throw failure }
        let scheme = String(raw[..<separator.lowerBound]).lowercased()
        guard scheme == "https" || scheme == "http" else { throw failure }
        let suffix = String(raw[separator.upperBound...])
        let authority = suffix.hasSuffix("/") ? String(suffix.dropLast()) : suffix
        guard !authority.isEmpty, !authority.contains("/"),
              let components = URLComponents(string: raw),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              components.url != nil else { throw failure }
        let rawHost: String
        let portText: String?
        if authority.hasPrefix("[") {
            guard let end = authority.firstIndex(of: "]") else { throw failure }
            rawHost = String(authority[...end])
            let remainder = String(authority[authority.index(after: end)...])
            guard remainder.isEmpty || remainder.hasPrefix(":") else { throw failure }
            portText = remainder.isEmpty ? nil : String(remainder.dropFirst())
        } else {
            let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count <= 2 else { throw failure }
            rawHost = String(pieces[0])
            portText = pieces.count == 2 ? String(pieces[1]) : nil
        }
        guard host.lowercased() == rawHost.lowercased() else { throw failure }
        if let portText {
            guard !portText.isEmpty, portText.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = Int(portText), (1...65535).contains(port), components.port == port else {
                throw failure
            }
        }
        if scheme == "http", rawHost != "[::1]" {
            let octets = rawHost.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4, octets.first == "127",
                  octets.allSatisfy({ part in
                      guard let value = Int(part), (0...255).contains(value) else { return false }
                      return String(value) == part
                  }) else { throw failure }
        }
        return scheme + "://" + authority
    }
}

private actor SignupDeviceScope {
    let project: String
    private var store: DeviceSessionStore?

    init(project: String) { self.project = project }

    func resolve(origin: String) throws -> DeviceSessionStore {
        if let store { return store }
        let device = try DeviceSessionStore(origin: origin, app: "app", project: project, environment: "default")
        store = device
        return device
    }
}

private struct SignupTarget: Decodable {
    let email: String?
    let attempt: String?
}

private struct PendingSignup: Decodable {
    let accepted: Bool
    let attempt: String
}

private struct RefreshInput: Encodable { let refresh_token: String }
private struct RefreshOutput: Decodable, Sendable {
    let access_token: String
    let refresh_token: String
    let expires_at: String
    let refresh_expires_at: String
    let user_id: String
    let session_id: String

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        access_token = try values.decode(String.self, forKey: .access_token)
        refresh_token = try values.decode(String.self, forKey: .refresh_token)
        expires_at = try values.decode(String.self, forKey: .expires_at)
        refresh_expires_at = try values.decode(String.self, forKey: .refresh_expires_at)
        user_id = try values.decode(String.self, forKey: .user_id)
        session_id = try values.decode(String.self, forKey: .session_id)
        try HTTPTransport.validateToken(access_token)
        try HTTPTransport.validateToken(refresh_token)
        guard !expires_at.isEmpty, !refresh_expires_at.isEmpty, !user_id.isEmpty, !session_id.isEmpty else {
            throw ClientError(code: "invalid_response", status: nil)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case access_token, refresh_token, expires_at, refresh_expires_at, user_id, session_id
    }

    func record(origin: String) throws -> SessionRecord {
        try SessionRecord(origin: origin, accessToken: access_token, refreshToken: refresh_token,
                          expiresAt: expires_at, refreshExpiresAt: refresh_expires_at,
                          userID: user_id, sessionID: session_id)
    }
}

// Only a fully received and decoded server error envelope carries this provenance.
struct ServerRejection: Error { let error: OperationError }

private struct ErrorEnvelope: Decodable {
    let error: String
    let message: String?

    private enum CodingKeys: String, CodingKey { case error, message }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        error = try container.decode(String.self, forKey: .error)
        message = try? container.decode(String.self, forKey: .message)
    }
}
private final class ReceivedResponse: @unchecked Sendable {
    let body: Data
    let status: Int?
    #if CHICKINFRY_CONFORMANCE
    var observation: Conformance.Call?
    var observationID = UUID()
    deinit { observation?.account(-body.count) }
    #endif

    init(body: Data, status: Int?) {
        self.body = body
        self.status = status
    }
}

#if os(Linux) && ClientTransport
extension HTTPTransport {
    private static func isConnectionLoss(_ error: any Error) -> Bool {
        if (error as? HTTPClientError) == .remoteConnectionClosed { return true }
        if let error = error as? IOError {
            return [ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNREFUSED, ECONNRESET, ETIMEDOUT].contains(error.errnoCode)
        }
        if case .unknown = error as? SocketAddressError { return true }
        guard let connection = error as? NIOConnectionError else { return false }
        let failures = connection.connectionErrors.map(\.error) + [connection.dnsAError, connection.dnsAAAAError].compactMap { $0 }
        return !failures.isEmpty && failures.allSatisfy(isConnectionLoss)
    }

    @TaskLocal static var inspectLinuxResponseBuffer: (@Sendable (Int) -> Void)?

    private static func exchangeLinux(url: URL, body: Data, bearer: String?,
                                      deadline: CallDeadline) async throws -> ReceivedResponse {
        _ = try deadline.remaining()
        var headers = HTTPHeaders([("Content-Type", "application/json")])
        if let bearer { headers.add(name: "Authorization", value: "Bearer " + bearer) }
        let request: HTTPClient.Request
        do {
            request = try HTTPClient.Request(url: url, method: .POST, headers: headers, body: .bytes(body))
        } catch {
            throw ClientError(code: "invalid_request", status: nil)
        }
        let remaining = try deadline.remaining()
        // A pool can continue opening a connection after its queued request expires.
        var configuration = HTTPClient.Configuration(
            redirectConfiguration: .disallow,
            timeout: .init(connect: .nanoseconds(Int64(remaining * 1_000_000_000))),
            decompression: .enabled(limit: .size(LinuxResponseReceiver.limit))
        )
        configuration.connectionPool.retryConnectionEstablishment = false
        let client = HTTPClient(configuration: configuration)
        let receiver = LinuxResponseReceiver(inspect: inspectLinuxResponseBuffer)
        let result: Result<ReceivedResponse, ClientError>
        do {
            let response = try await withTaskCancellationHandler {
                let task = try receiver.submit {
                    _ = try deadline.remaining()
                    return client.execute(request: request, delegate: receiver,
                                          deadline: .uptimeNanoseconds(deadline.uptimeNanoseconds))
                }
                return try await task.futureResult.get()
            } onCancel: {
                receiver.cancel()
            }
            result = .success(response)
        } catch let error as ClientError {
            result = .failure(error)
        } catch {
            let reason: String
            switch (error as? HTTPClientError, error as? NIOHTTPDecompression.DecompressionError) {
            case (.deadlineExceeded, _), (.connectTimeout, _), (.readTimeout, _), (.writeTimeout, _):
                reason = "timeout"
            case (.cancelled, _):
                reason = "cancelled"
            case (_, .limit):
                reason = "response_too_large"
            default:
                if Task.isCancelled {
                    reason = "cancelled"
                } else if DispatchTime.now().uptimeNanoseconds >= deadline.uptimeNanoseconds {
                    reason = "timeout"
                } else {
                    reason = "transport_error"
                }
            }
            result = .failure(ClientError(code: reason, status: receiver.status,
                                          connectionLoss: reason == "transport_error" && isConnectionLoss(error)))
        }
        receiver.releaseTask()
        // An in-flight connection may need its own deadline to finish closing.
        client.shutdown { [client] _ in withExtendedLifetime(client) {} }
        return try result.get()
    }
}

// The delegate receives response parts serially. Status is read after its future is resolved.
private final class LinuxResponseReceiver: HTTPClientResponseDelegate, @unchecked Sendable {
    static let limit = 1024 * 1024
    private let inspect: (@Sendable (Int) -> Void)?
    private let submissionLock = NSLock()
    private var task: HTTPClient.Task<ReceivedResponse>?
    private var cancelled = false
    private(set) var status: Int?
    private var body = Data()

    init(inspect: (@Sendable (Int) -> Void)?) {
        self.inspect = inspect
    }

    func submit(_ start: () throws -> HTTPClient.Task<ReceivedResponse>) throws -> HTTPClient.Task<ReceivedResponse> {
        try submissionLock.withLock {
            guard !cancelled, !Task.isCancelled else { throw ClientError(code: "cancelled", status: nil) }
            let task = try start()
            self.task = task
            return task
        }
    }

    func cancel() {
        let task = submissionLock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    func releaseTask() {
        submissionLock.withLock { task = nil }
    }

    func didReceiveHead(task: HTTPClient.Task<ReceivedResponse>, _ head: HTTPResponseHead) -> EventLoopFuture<Void> {
        let code = Int(head.status.code)
        status = code
        inspect?(body.count)
        if (300..<400).contains(code) {
            return task.eventLoop.makeFailedFuture(ClientError(code: "invalid_response", status: code))
        }
        return task.eventLoop.makeSucceededFuture(())
    }

    func didReceiveBodyPart(task: HTTPClient.Task<ReceivedResponse>, _ buffer: ByteBuffer) -> EventLoopFuture<Void> {
        guard buffer.readableBytes <= Self.limit - body.count else {
            return task.eventLoop.makeFailedFuture(ClientError(code: "response_too_large", status: status))
        }
        body.append(contentsOf: buffer.readableBytesView)
        inspect?(body.count)
        return task.eventLoop.makeSucceededFuture(())
    }

    func didFinishRequest(task: HTTPClient.Task<ReceivedResponse>) throws -> ReceivedResponse {
        ReceivedResponse(body: body, status: status)
    }
}
#endif

// All delegate, cancellation, and deadline state is protected by the same lock.
private final class ResponseReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var body = Data()
    private var status: Int?
    private var task: URLSessionDataTask?
    private var deadline: Task<Void, Never>?
    private var continuation: CheckedContinuation<ReceivedResponse, any Error>?
    private var finished = false
    #if CHICKINFRY_CONFORMANCE
    var observation: Conformance.Call?
    private let construction = Conformance.construction
    private let refreshTransmission = Conformance.refreshTransmission
    private let observationID = UUID()
    private var immediate = false
    private var observationIsImmediate: Bool { lock.withLock { immediate } }
    #endif

    func start(task: URLSessionDataTask, timeout: TimeInterval,
               continuation: CheckedContinuation<ReceivedResponse, any Error>) {
        let alreadyCancelled = lock.withLock {
            guard !finished else { return true }
            self.task = task
            self.continuation = continuation
            let deadlineTime = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
            deadline = Task {
                let now = DispatchTime.now().uptimeNanoseconds
                do { try await Task.sleep(nanoseconds: deadlineTime > now ? deadlineTime - now : 0) }
                catch { return }
                self.fail(code: "timeout")
            }
            #if CHICKINFRY_CONFORMANCE
            construction?.networkEntry()
            #endif
            task.resume()
            return false
        }
        if alreadyCancelled {
            #if CHICKINFRY_CONFORMANCE
            observation?.observe("cancel-requested", immediate: true)
            #endif
            task.cancel()
            continuation.resume(throwing: ClientError(code: "cancelled", status: nil))
        }
    }

    func fail(code: String) { finish(code: code) }

    private func finish(code: String?, cancelTask: Bool = true, connectionLoss: Bool = false) {
        let completion = lock.withLock { () -> (
            CheckedContinuation<ReceivedResponse, any Error>?, URLSessionDataTask?, Task<Void, Never>?,
            ReceivedResponse
        )? in
            guard !finished else { return nil }
            finished = true
            if status == nil { status = (task?.response as? HTTPURLResponse)?.statusCode }
            let response = ReceivedResponse(body: body, status: status)
            #if CHICKINFRY_CONFORMANCE
            response.observation = observation
            response.observationID = observationID
            #endif
            let result = (continuation, task, deadline, response)
            continuation = nil
            task = nil
            deadline = nil
            body = Data()
            return result
        }
        guard let (continuation, task, deadline, response) = completion else { return }
        deadline?.cancel()
        if let code {
            if cancelTask, let task {
                #if CHICKINFRY_CONFORMANCE
                observation?.observe("cancel-requested", immediate: observationIsImmediate)
                #endif
                task.cancel()
            }
            continuation?.resume(throwing: ClientError(code: code, status: response.status, connectionLoss: connectionLoss))
        } else {
            continuation?.resume(returning: response)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let active = lock.withLock {
            guard !finished else { return false }
            status = (response as? HTTPURLResponse)?.statusCode
            #if CHICKINFRY_CONFORMANCE
            immediate = status.map {
                (300..<400).contains($0) || ($0 != 401 && refreshTransmission == nil)
            } ?? false
            #endif
            return true
        }
        #if CHICKINFRY_CONFORMANCE
        if active {
            observation?.observe("headers", status: (response as? HTTPURLResponse)?.statusCode,
                                 immediate: observationIsImmediate)
        }
        #endif
        if active, let status = (response as? HTTPURLResponse)?.statusCode, (300..<400).contains(status) {
            fail(code: "invalid_response")
            completionHandler(.cancel)
        } else {
            completionHandler(active ? .allow : .cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        #if CHICKINFRY_CONFORMANCE
        observation?.observe("read", bytes: data.count)
        #endif
        let reception = lock.withLock { () -> Bool? in
            guard !finished else { return nil }
            guard data.count <= 1024 * 1024 - body.count else { return true }
            body.append(data)
            #if CHICKINFRY_CONFORMANCE
            observation?.account(data.count)
            #endif
            return false
        }
        guard let overflow = reception else { return }
        #if CHICKINFRY_CONFORMANCE
        observation?.inspect(Conformance.Buffers(
            exchange: observationID, response: { 0 }, accumulated: { [weak self] in
                guard let self else { return 0 }
                return self.lock.withLock { self.body.count }
            }, holdOwner: { [weak self] in
                guard let self else { return nil }
                return { withExtendedLifetime(self) {} }
            }))
        if overflow { observation?.observe("limit", immediate: true) }
        #endif
        if overflow { fail(code: "response_too_large") }
    }

    #if CHICKINFRY_CONFORMANCE
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if bytesSent > 0 {
            observation?.transmitted()
            refreshTransmission?.finish(true)
        }
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // URLSession can accumulate the declined body before delivering data callbacks.
        lock.withLock {
            if !finished {
                status = response.statusCode
                #if CHICKINFRY_CONFORMANCE
                immediate = true
                #endif
            }
        }
        #if CHICKINFRY_CONFORMANCE
        observation?.observe("headers", status: response.statusCode, immediate: true)
        #endif
        fail(code: "invalid_response")
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        #if CHICKINFRY_CONFORMANCE
        if (error as? URLError)?.code == .cancelled {
            observation?.observe("cancel-observed", immediate: observationIsImmediate)
        }
        observation?.observe("reader-closed", immediate: observationIsImmediate)
        #endif
        if let error {
            let urlError = error as? URLError
            let code = urlError?.code == .timedOut ? "timeout"
                : urlError?.code == .cancelled ? "cancelled" : "transport_error"
            let connectionLoss = urlError.map {
                [URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                 .networkConnectionLost, .internationalRoamingOff, .dataNotAllowed].contains($0.code)
            } ?? false
            finish(code: code, cancelTask: false, connectionLoss: connectionLoss)
        } else {
            finish(code: nil)
        }
    }
}
