import Foundation

/// Omit this setting to use the application's device storage.
public enum Persist: Sendable {
    /// Keep authentication state only for this run.
    case disabled
    /// Use an absolute, private application state directory.
    case dir(String)
}

private func resolvedPersistence(_ value: Persist?) throws -> Persist? {
    guard case .some(.dir(let path)) = value else { return value }
    guard !path.isEmpty, !path.contains("\0") else { throw deviceError() }
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return .dir(URL(fileURLWithPath: path, relativeTo: base).absoluteURL.path)
}

private func deviceStateRoot(_ persist: Persist?) throws -> String {
    if case .some(.dir(let path)) = persist { return path }
    #if os(Linux)
    if let xdg = ProcessInfo.processInfo.environment["XDG_STATE_HOME"], xdg.hasPrefix("/") {
        return xdg + "/chickinfry"
    }
    return FileManager.default.homeDirectoryForCurrentUser.path + "/.local/state/chickinfry"
    #else
    guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
        throw deviceError()
    }
    return support.resolvingSymlinksInPath().appendingPathComponent("chickinfry").path
    #endif
}

struct DeviceScope: Codable, Equatable, Sendable {
    let origin: String
    let app: String
    let project: String
    let environment: String
}

func validDeviceComponent(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 128 && value != "." && value != ".."
        && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || [45, 46, 95].contains($0) }
}

@_spi(DeviceStorage)
public struct DeviceSnapshot: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let generation: UInt64
    public var authGeneration: UInt64
    let localAuthGeneration: UInt64
    public var session: SessionRecord?
    public let attempts: [DeviceAttempt]
    var userID: String?
    var sessionID: String?
    var authenticationSwitchID: String?
    let state: DeviceState
    public var description: String { "DeviceSnapshot" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

@_spi(DeviceStorage)
public struct DeviceAttempt: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let id: String
    public let email: String
    public let screen: String
    public let acceptedAt: String
    public let expiresAt: String
    let sequence: UInt64
    public var description: String { "DeviceAttempt" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }

    func expiry() throws -> Int64 {
        min(try deviceTimestamp(expiresAt), try deviceTimestamp(acceptedAt) + DeviceLimits.attemptLifetime)
    }

    func validate() throws {
        guard id.utf8.count == DeviceLimits.identifierBytes, UUID(uuidString: id) != nil,
              !email.isEmpty, email.count <= DeviceLimits.emailCharacters,
              !email.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !screen.isEmpty, screen.utf8.count <= DeviceLimits.screenBytes,
              screen.utf8.allSatisfy({ (33...126).contains($0) }),
              try deviceTimestamp(expiresAt) > deviceTimestamp(acceptedAt) else {
            throw deviceError("device_storage_corrupt")
        }
    }
}

struct StoredSession: Codable, Equatable, Sendable {
    let origin: String
    let accessToken: String
    let refreshToken: String
    let expiresAt: String
    let refreshExpiresAt: String
    let userID: String
    let sessionID: String

    init(_ value: SessionRecord) {
        origin = value.origin; accessToken = value.accessToken; refreshToken = value.refreshToken
        expiresAt = value.expiresAt; refreshExpiresAt = value.refreshExpiresAt
        userID = value.userID; sessionID = value.sessionID
    }

    func restore(generation: UInt64, authGeneration: UInt64? = nil) throws -> SessionRecord {
        guard userID.utf8.count == DeviceLimits.identifierBytes, UUID(uuidString: userID) != nil,
              sessionID.utf8.count == DeviceLimits.identifierBytes, UUID(uuidString: sessionID) != nil else {
            throw deviceError("device_storage_corrupt")
        }
        var value = try SessionRecord(origin: origin, accessToken: accessToken, refreshToken: refreshToken,
                                      expiresAt: expiresAt, refreshExpiresAt: refreshExpiresAt,
                                      userID: userID, sessionID: sessionID)
        value.deviceGeneration = generation
        value.deviceAuthGeneration = authGeneration
        return value
    }
}

struct DeviceState: Codable, Sendable {
    struct AuthenticationSwitch: Codable, Equatable, Sendable { let id: String; let generation: UInt64 }
    var version = 1
    let scope: DeviceScope
    let installation: String?
    var generation: UInt64 = 0
    var authGeneration: UInt64 = 0
    var authenticationSwitches: [AuthenticationSwitch] = []
    var session: StoredSession?
    var attempts: [DeviceAttempt] = []
    var signupOverflow: [String: Int64]? {
        didSet {
            guard let acceptedOverflowEmails else { return }
            let retained = acceptedOverflowEmails.filter { signupOverflow?[$0.key] != nil }
            self.acceptedOverflowEmails = retained.isEmpty ? nil : retained
        }
    }
    var acceptedOverflowEmails: [String: String]?
    var refreshUncertain = false
    var refreshRequestID: String?
    var observedAt: Int64 = 0

    mutating func advance() throws {
        guard generation < UInt64.max else { throw deviceError("device_storage_full") }
        generation += 1
    }

    mutating func advanceAuthentication(after floor: UInt64 = 0) throws {
        let current = max(authGeneration, floor)
        guard current < UInt64.max else { throw deviceError("device_storage_full") }
        authGeneration = current + 1
    }

    mutating func prune(now: Int64) throws {
        let time = max(observedAt, now)
        attempts = try attempts.filter { try $0.expiry() > time }
        if let signupOverflow {
            let live = signupOverflow.filter { $0.value > time }
            self.signupOverflow = live.isEmpty ? nil : live
        }
        observedAt = time
    }

    func validatePayload() throws {
        guard attempts.count <= DeviceLimits.attempts else { throw deviceError("device_storage_full") }
        guard observedAt >= 0,
              signupOverflow?.allSatisfy({ UUID(uuidString: $0.key) != nil && $0.value >= 0 }) ?? true,
              acceptedOverflowEmails?.allSatisfy({ id, email in
                  signupOverflow?[id] != nil && !email.isEmpty && email.count <= DeviceLimits.emailCharacters
                      && !email.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
              }) ?? true,
              session != nil || !refreshUncertain,
              session?.origin == nil || session?.origin == scope.origin,
              Set(attempts.map(\.screen)).count == attempts.count else { throw deviceError("device_storage_corrupt") }
        if let refreshRequestID {
            guard refreshUncertain, UUID(uuidString: refreshRequestID) != nil else { throw deviceError("device_storage_corrupt") }
        }
        guard Set(authenticationSwitches.map(\.id)).count == authenticationSwitches.count,
              authenticationSwitches.allSatisfy({ UUID(uuidString: $0.id) != nil && $0.generation <= authGeneration }) else {
            throw deviceError("device_storage_corrupt")
        }
        for attempt in attempts { try attempt.validate() }
        do { _ = try session?.restore(generation: generation) }
        catch { throw deviceError("device_storage_corrupt") }
    }

    func encoded() throws -> Data {
        try validatePayload()
        guard installation != nil else { throw deviceError("device_storage_corrupt") }
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= DeviceLimits.bundleBytes else { throw deviceError("device_storage_full") }
        return bytes
    }
}

private struct DeviceIdentity: Codable {
    let installation: String
    let backend: String
}

private final class DeviceContext: @unchecked Sendable {
    let coordinator = SessionCoordinator()
    private let lock = NSLock()
    private var blocked: ClientError?
    private var installation: String?
    private var liveSwitches: Set<String> = []
    private var signupGeneration: UInt64?
    private var signups: [DeviceAttempt] = []
    private var consumedEmails: Set<String> = []
    private var signupReservations: [String: String] = [:]
    func check() throws { try lock.withLock { if let blocked { throw blocked } } }
    func block(_ error: ClientError) {
        var blockedError = error
        blockedError.devicePreparation = true
        lock.withLock { blocked = blockedError }
    }
    func bindInstallation(_ value: String) -> Bool {
        lock.withLock {
            let changed = installation != nil && installation != value
            installation = value
            if changed { signups = []; signupGeneration = nil; consumedEmails = []; signupReservations = [:] }
            return changed
        }
    }
    func rememberSwitch(_ id: String) { lock.withLock { _ = liveSwitches.insert(id) } }
    func knowsSwitch(_ id: String) -> Bool { lock.withLock { liveSwitches.contains(id) } }
    func forgetSwitch(_ id: String) { lock.withLock { _ = liveSwitches.remove(id) } }

    func rememberSignup(_ attempt: DeviceAttempt, reservation: String?, installation expected: String?, generation: UInt64) {
        lock.withLock {
            guard installation == expected else { return }
            guard signupGeneration.map({ $0 <= generation }) ?? true else { return }
            if signupGeneration != generation {
                signups = []; consumedEmails = []; signupReservations = [:]; signupGeneration = generation
            }
            signups.removeAll { $0.id == attempt.id }
            signups.append(attempt)
            if let reservation { signupReservations[reservation] = attempt.id }
        }
    }

    func knowsSignups(_ ids: Dictionary<String, Int64>.Keys, generation: UInt64) -> Bool {
        lock.withLock {
            guard signupGeneration == generation else { return ids.isEmpty }
            let active = Set(signups.map(\.id))
            return ids.allSatisfy { active.contains($0) || signupReservations[$0].map(active.contains) == true }
        }
    }

    func rebaseSignups(from: UInt64, to: UInt64) {
        lock.withLock { if signupGeneration == from { signupGeneration = to } }
    }

    func reservations(for attempts: Set<String>) -> Set<String> {
        lock.withLock { Set(signupReservations.filter { attempts.contains($0.value) }.keys) }
    }

    func suppressSignup(email: String, installation expected: String?, generation: UInt64) {
        lock.withLock {
            guard installation == expected, signupGeneration.map({ $0 <= generation }) ?? true else { return }
            if signupGeneration != generation {
                signups = []; consumedEmails = []; signupReservations = [:]; signupGeneration = generation
            }
            consumedEmails.insert(email)
        }
    }

    func consumedSignups(generation: UInt64) -> Set<String> {
        lock.withLock { signupGeneration == generation ? consumedEmails : [] }
    }

    func pendingSignups(generation: UInt64) -> [DeviceAttempt] {
        lock.withLock {
            guard generation == signupGeneration else { return [] }
            let now = Int64(Date().timeIntervalSince1970)
            signups.removeAll { ((try? $0.expiry()) ?? 0) <= now }
            return signups
        }
    }

    func removeSignups(email: String? = nil, through generation: UInt64) {
        lock.withLock {
            guard let cached = signupGeneration, cached <= generation else { return }
            if let email { signups.removeAll { $0.email == email } }
            else { signups = []; consumedEmails = []; signupReservations = [:] }
        }
    }
}

private final class DeviceContexts: @unchecked Sendable {
    static let shared = DeviceContexts()
    private let lock = NSLock()
    private var values: [String: DeviceContext] = [:]
    func context(_ key: String) -> DeviceContext {
        lock.withLock {
            if let existing = values[key] { return existing }
            let value = DeviceContext()
            values[key] = value
            return value
        }
    }
}

@_spi(DeviceStorage)
public actor DeviceSessionStore: SessionStore, DeviceRefreshing, DeviceAuthenticationStore, CustomStringConvertible,
                                 CustomDebugStringConvertible, CustomReflectable {
    public nonisolated let origin: String
    public nonisolated let coordinator: SessionCoordinator
    private let scope: DeviceScope
    private let persist: Persist?
    private let context: DeviceContext
    private let keychainCalls: (any DeviceKeychainCalls)?
    private let usesKeychain: Bool
    private var memory: DeviceState
    private var boundInstallation: String?
    private var rejoinSwitches: Set<String> = []
    private var rejoinAuthGeneration: UInt64?

    public init(origin: String, app: String, project: String, environment: String, persist: Persist? = nil) throws {
        try self.init(origin: origin, app: app, project: project, environment: environment,
                      persist: persist, keychainCalls: nil)
    }

    init(origin: String, app: String, project: String, environment: String, persist: Persist?,
         keychainCalls: (any DeviceKeychainCalls)?, protected: Bool? = nil) throws {
        self.origin = try HTTPTransport.validateOrigin(origin)
        for component in [app, project, environment] {
            guard validDeviceComponent(component) else {
                throw ClientError(code: "invalid_input", status: nil)
            }
        }
        scope = DeviceScope(origin: self.origin, app: app, project: project, environment: environment)
        self.persist = try resolvedPersistence(persist)
        #if os(iOS)
        if case .some(.dir(_)) = persist { throw deviceError() }
        #endif
        self.keychainCalls = keychainCalls
        #if os(macOS)
        usesKeychain = protected ?? false
        #elseif canImport(Security)
        usesKeychain = true
        #else
        usesKeychain = false
        #endif
        memory = DeviceState(scope: scope, installation: UUID().uuidString)
        if case .some(.disabled) = self.persist {
            context = DeviceContext()
        } else {
            let root = try deviceStateRoot(self.persist)
            guard root.hasPrefix("/"), !root.contains("\0") else { throw deviceError() }
            let base = URL(fileURLWithPath: root).standardizedFileURL.path
            context = DeviceContexts.shared.context([base, app, project, environment, self.origin].joined(separator: "\0"))
        }
        coordinator = context.coordinator
        if case .some(.disabled) = self.persist {} else {
            if case .some(.dir(let path)) = self.persist { _ = try DeviceFiles(path: path, baseDirectory: true) }
            _ = try DeviceFiles(path: location())
        }
    }

    public func snapshot() async throws -> DeviceSnapshot {
        try await snapshot(preparingAuthentication: false)
    }

    public func snapshot(preparingAuthentication: Bool) async throws -> DeviceSnapshot {
        try await snapshot(preparingAuthentication: preparingAuthentication, clearingRetiredSignups: false,
                           reservesEmptySession: false)
    }

    func prepareSignupAuthentication(verifying: Bool) async throws -> DeviceSnapshot {
        try await snapshot(preparingAuthentication: true, clearingRetiredSignups: true,
                           reservesEmptySession: verifying)
    }

    private func snapshot(preparingAuthentication: Bool, clearingRetiredSignups: Bool,
                          reservesEmptySession: Bool) async throws -> DeviceSnapshot {
        do {
        let floor = await coordinator.authenticationGenerationFloor()
        let prepared = try transaction { state in
            var changed = false
            let clearsPeer = preparingAuthentication && (recoveryBlocked(state)
                || state.authenticationSwitches.contains(where: { !context.knowsSwitch($0.id) }))
            if clearsPeer {
                if clearingRetiredSignups, state.session != nil { state.attempts = []; state.signupOverflow = nil }
                state.session = nil
                state.authenticationSwitches = []
                state.refreshUncertain = false
                state.refreshRequestID = nil
                try state.advanceAuthentication(after: floor)
                try state.advance()
                changed = true
            }
            var switchID: String?
            if preparingAuthentication, state.session != nil || reservesEmptySession {
                switchID = UUID().uuidString
                state.authenticationSwitches.append(.init(id: switchID!, generation: state.authGeneration))
                try state.advance()
                changed = true
            }
            return ((state: state, switchID: switchID, clearsPeer: clearsPeer), changed)
        }
        if prepared.clearsPeer {
            rejoinSwitches = []
            rejoinAuthGeneration = nil
            await coordinator.discardVolatileSession()
        }
        let snapshot = try snapshotValue(prepared.state, switchID: prepared.switchID)
        if let id = snapshot.authenticationSwitchID { context.rememberSwitch(id) }
        return try await coordinator.authenticationSnapshot(snapshot, store: self)
        } catch {
            guard preparingAuthentication else { throw error }
            if let error = error as? ClientError,
               error.detail == "device_storage_corrupt" || error.detail == "device_storage_version_unsupported" { throw error }
            var failure = deviceError()
            failure.devicePreparation = true
            throw failure
        }
    }

    public func rejectAuthentication(_ before: DeviceSnapshot) async throws {
        guard let id = before.authenticationSwitchID else { return }
        try transaction { state in
            guard state.authGeneration == before.authGeneration,
                  state.authenticationSwitches.contains(where: { $0.id == id }) else { return ((), false) }
            state.authenticationSwitches.removeAll { $0.id == id }
            try state.advance()
            return ((), true)
        }
        context.forgetSwitch(id)
    }

    func prepareInstallation() async throws {
        guard usesKeychain else { return }
        if case .some(.disabled) = persist { return }
        #if canImport(Security)
        let appFiles = try DeviceFiles(path: appLocation())
        let changed = try appFiles.locked { try establishInstallation(appFiles).changed }
        if changed { await coordinator.discardVolatileSession() }
        #endif
    }

    #if canImport(Security)
    private func establishInstallation(_ files: DeviceFiles) throws -> (id: String, changed: Bool) {
        let id = try DeviceInstallation(app: scope.app, files: files,
                                         calls: keychainCalls ?? SystemDeviceKeychainCalls()).prepare()
        guard boundInstallation == nil || boundInstallation == id else {
            throw ClientError(code: "session_changed", status: nil)
        }
        boundInstallation = id
        return (id, context.bindInstallation(id))
    }
    #endif

    public func load() async throws -> SessionRecord? {
        try load(rejectBlocked: false)
    }

    func loadForInvocation() throws -> SessionRecord? {
        try load(rejectBlocked: true)
    }

    private func load(rejectBlocked: Bool) throws -> SessionRecord? {
        try transaction { state in
            if recoveryBlocked(state) {
                if rejectBlocked { throw ClientError(code: "invalid_token", status: 401) }
                return (nil, false)
            }
            if state.authenticationSwitches.contains(where: { !context.knowsSwitch($0.id) }) {
                state.session = nil
                state.authenticationSwitches = []
                state.attempts = []
                state.signupOverflow = nil
                state.refreshUncertain = false
                state.refreshRequestID = nil
                try state.advanceAuthentication()
                try state.advance()
                return (nil, true)
            }
            guard !state.refreshUncertain else { throw ClientError(code: "invalid_token", status: 401) }
            return (try state.session?.restore(generation: state.generation, authGeneration: state.authGeneration), false)
        }
    }

    private func recoveryBlocked(_ state: DeviceState) -> Bool {
        if rejoinAuthGeneration != state.authGeneration { rejoinSwitches = [] }
        rejoinSwitches.formIntersection(state.authenticationSwitches.map(\.id))
        if rejoinSwitches.isEmpty { rejoinAuthGeneration = nil }
        return !rejoinSwitches.isEmpty
    }

    private func snapshotValue(_ state: DeviceState, switchID: String? = nil) throws -> DeviceSnapshot {
        let blocked = recoveryBlocked(state)
        let session = state.refreshUncertain || blocked ? nil
            : try state.session?.restore(generation: state.generation, authGeneration: state.authGeneration)
        return DeviceSnapshot(generation: state.generation, authGeneration: state.authGeneration,
                              localAuthGeneration: state.authGeneration, session: session, attempts: signupAttempts(in: state),
                              userID: state.session?.userID, sessionID: state.session?.sessionID,
                              authenticationSwitchID: switchID, state: state)
    }

    func recover(_ recovery: DeviceRecovery, observing snapshot: DeviceSnapshot) async throws -> DeviceRecoveryResult {
        var pending = recovery
        var observed = snapshot
        func applied(_ state: DeviceState) -> Bool {
            state.authGeneration == pending.writtenAuthGeneration && state.session == StoredSession(pending.writtenSession)
                && !state.refreshUncertain
                && !state.authenticationSwitches.contains(where: { $0.id == pending.before.authenticationSwitchID })
        }
        func classify(_ state: DeviceState) -> Bool {
            let base = pending.before.state
            guard state.scope == base.scope, state.installation == base.installation,
                  applied(state) || state.authGeneration == base.authGeneration else { return false }
            if !applied(state) {
                let switchID = pending.before.authenticationSwitchID
                let ownsSwitch = switchID == nil || state.authenticationSwitches.contains(where: { $0.id == switchID })
                let ownsAttempt = pending.consuming == nil || signupAttempts(in: state).contains(where: {
                    $0.id == pending.consuming?.id && $0.screen == pending.consuming?.screen
                })
                let ownsRefresh = !pending.ownsRefresh || (pending.refreshRequestID != nil
                    && state.refreshRequestID == pending.refreshRequestID)
                let sameRefresh = pending.ownsRefresh || state.refreshRequestID == base.refreshRequestID
                if state.session != base.session || state.refreshUncertain != (pending.ownsRefresh || base.refreshUncertain)
                    || !ownsSwitch || !ownsAttempt
                    || !ownsRefresh || !sameRefresh {
                    pending.installsSession = false
                }
            }
            let peers = state.authenticationSwitches.filter { $0.id != pending.before.authenticationSwitchID }
            rejoinSwitches = Set(peers.map(\.id))
            rejoinAuthGeneration = state.authGeneration
            return true
        }
        guard classify(snapshot.state) else { return .stale(snapshot) }
        do {
            let outcome: DeviceRecoveryResult = try transaction { state in
                observed = try snapshotValue(state)
                guard classify(state) else { return (.stale(observed), false) }
                observed = try snapshotValue(state)
                let reflected = applied(state)
                let sameSession = state.session == StoredSession(pending.session)
                let consumes = pending.consumingEmail.map { email in signupAttempts(in: state).contains { $0.email == email } } ?? false
                if pending.installsSession, recoveryBlocked(state), !(reflected && sameSession) {
                    return (.memory(observed, blocked: true, recovery: pending), false)
                }
                if !pending.installsSession && !consumes { return (.stale(observed), false) }
                if reflected && sameSession && !consumes { return (.settled(observed), false) }
                if let email = recovery.consumingEmail { removeSignups(email: email, from: &state) }
                if pending.installsSession {
                    if pending.before.authenticationSwitchID != nil,
                       let user = state.session?.userID, user != pending.session.userID {
                        state.attempts = []
                        state.signupOverflow = nil
                    }
                    if reflected {
                        // Rebase only after the complete credential transition proves our previous write applied.
                        pending.before = observed
                        pending.ownsRefresh = false
                        pending.consuming = nil
                        pending.consumingEmail = nil
                    }
                    state.authGeneration = pending.authGeneration
                    state.session = StoredSession(pending.session)
                    state.refreshUncertain = false
                    state.refreshRequestID = nil
                    state.authenticationSwitches.removeAll { $0.id == pending.before.authenticationSwitchID }
                    pending.writtenSession = pending.session
                    pending.writtenAuthGeneration = pending.authGeneration
                }
                try state.advance()
                try state.prune(now: Int64(Date().timeIntervalSince1970))
                return (.settled(try snapshotValue(state)), true)
            }
            if case .settled = outcome, let email = recovery.consumingEmail {
                context.removeSignups(email: email, through: recovery.before.localAuthGeneration)
            }
            if case .settled(let latest) = outcome,
               recovery.before.userID == nil || recovery.before.userID == latest.userID {
                context.rebaseSignups(from: recovery.before.localAuthGeneration, to: latest.localAuthGeneration)
            }
            return outcome
        } catch let error as ClientError
            where error.detail == "device_storage_unavailable" || error.detail == "device_storage_full" {
            let blocked = !pending.installsSession || recoveryBlocked(observed.state)
                || (observed.state.refreshUncertain && !pending.ownsRefresh)
            return .memory(observed, blocked: blocked, recovery: pending)
        }
    }

    public func save(_ session: SessionRecord) async throws {
        guard session.origin == origin else { throw ClientError(code: "origin_mismatch", status: nil) }
        try transaction { state in
            if state.session?.sessionID != session.sessionID { try state.advanceAuthentication() }
            try state.advance()
            state.session = StoredSession(session)
            state.authenticationSwitches = []
            state.refreshUncertain = false
            state.refreshRequestID = nil
            return ((), true)
        }
        await coordinator.discardVolatileSession()
    }

    public func replace(_ session: SessionRecord, ifMatching expected: SessionRecord) async throws -> Bool {
        guard session.origin == origin else { throw ClientError(code: "origin_mismatch", status: nil) }
        let replaced = try transaction { state in
            guard try matches(state, expected) else { return (false, false) }
            if state.session?.sessionID != session.sessionID { try state.advanceAuthentication() }
            try state.advance()
            state.session = StoredSession(session)
            state.refreshUncertain = false
            state.refreshRequestID = nil
            return (true, true)
        }
        if replaced { await coordinator.discardVolatileSession() }
        return replaced
    }

    public func clear(ifMatching expected: SessionRecord) async throws -> Bool {
        let floor = await coordinator.authenticationGenerationFloor()
        do {
            let removed = try transaction { state in
                guard try matches(state, expected) else { return (false, false) }
                try state.advanceAuthentication(after: floor)
                try state.advance()
                state.session = nil
                state.authenticationSwitches = []
                state.refreshUncertain = false
                state.refreshRequestID = nil
                return (true, true)
            }
            if removed { await coordinator.discardVolatileSession() }
            return removed
        } catch let error as ClientError {
            context.block(error)
            await coordinator.discardVolatileSession()
            throw error
        }
    }

    public func beginRefresh(ifMatching expected: SessionRecord) async throws -> Bool {
        try await beginRefresh(ifMatching: expected, requestID: UUID().uuidString)
    }

    func beginRefresh(ifMatching expected: SessionRecord, requestID: String) async throws -> Bool {
        try transaction { state in
            guard !state.refreshUncertain, try matches(state, expected) else { return (false, false) }
            state.refreshUncertain = true
            state.refreshRequestID = requestID
            return (true, true)
        }
    }

    func refreshCandidate(ifMatching expected: SessionRecord) async throws -> SessionRecord? {
        try transaction { state in
            guard state.refreshUncertain, state.authGeneration == expected.deviceAuthGeneration,
                  let requestID = expected.deviceRefreshRequestID, state.refreshRequestID == requestID,
                  let current = try state.session?.restore(generation: state.generation, authGeneration: state.authGeneration),
                  current.credential == expected.credential else { return (nil, false) }
            var candidate = current
            candidate.deviceRefreshRequestID = requestID
            return (candidate, false)
        }
    }

    public func install(_ session: SessionRecord, consumingEmail: String?, ifGeneration: UInt64,
                        authGeneration: UInt64? = nil) async throws -> Bool {
        guard session.origin == origin else { throw ClientError(code: "origin_mismatch", status: nil) }
        var originalAuthGeneration: UInt64 = 0
        var nextAuthGeneration: UInt64 = 0
        var switchedAccount = false
        let installed = try transaction { state in
            guard state.generation == ifGeneration else { return (false, false) }
            originalAuthGeneration = state.authGeneration
            switchedAccount = state.session.map { $0.userID != session.userID } ?? false
            if !state.authenticationSwitches.isEmpty, switchedAccount {
                state.attempts = []
                state.signupOverflow = nil
            }
            if let consumingEmail { removeSignups(email: consumingEmail, from: &state) }
            if let authGeneration {
                guard authGeneration >= state.authGeneration else { return (false, false) }
                state.authGeneration = authGeneration
            } else if state.session?.sessionID != session.sessionID {
                try state.advanceAuthentication()
            }
            try state.advance()
            nextAuthGeneration = state.authGeneration
            state.session = StoredSession(session)
            state.authenticationSwitches = []
            state.refreshUncertain = false
            state.refreshRequestID = nil
            return (true, true)
        }
        if installed {
            if let consumingEmail { context.removeSignups(email: consumingEmail, through: originalAuthGeneration) }
            if !switchedAccount { context.rebaseSignups(from: originalAuthGeneration, to: nextAuthGeneration) }
            await coordinator.discardVolatileSession()
        }
        return installed
    }

    nonisolated var hasDurableState: Bool {
        if case .some(.disabled) = persist { return false }
        return true
    }

    func readCache(_ key: String, session expected: SessionRecord, response: Data?,
                   now: Date = Date()) throws -> DeviceReadCache.Entry? {
        var expired = false
        let entry: DeviceReadCache.Entry?
        do {
            entry = try transactionWithFiles { state, files in
                guard !Task.isCancelled else { throw ClientError(code: "cancelled", status: nil) }
                guard let files, let session = state.session, session.origin == expected.origin,
                      session.userID == expected.userID, session.sessionID == expected.sessionID,
                      state.authGeneration == expected.deviceAuthGeneration,
                      state.authenticationSwitches.isEmpty, !state.refreshUncertain, !recoveryBlocked(state) else {
                    throw ClientError(code: "session_changed", status: nil)
                }
                var cache = try DeviceReadCache.load(from: files, state: state, session: session)
                let previousTime = max(cache.observedAt, Date(timeIntervalSince1970: Double(state.observedAt)))
                cache.observedAt = max(now, previousTime)
                if let response {
                    let entry = DeviceReadCache.Entry(storedAt: now, data: response)
                    cache.entries[key] = entry
                    try cache.save(to: files, keeping: key)
                    return (entry, false)
                }
                expired = try now < previousTime || cache.observedAt >= deviceDate(session.expiresAt)
                if cache.observedAt > previousTime { try cache.save(to: files) }
                return (expired ? nil : cache.entries[key], false)
            }
        } catch let error as ClientError where !DeviceLimits.errorCodes.contains(error.detail) {
            throw error
        } catch {
            throw offlineStorageError(error)
        }
        if expired { throw ClientError(code: "refresh_blocked", status: nil) }
        return entry
    }

    public func logout(ifGeneration: UInt64) async throws -> Bool {
        let floor = await coordinator.authenticationGenerationFloor()
        do {
            var originalAuthGeneration: UInt64 = 0
            let removed = try transactionWithFiles(purgeReadCache: true) { state, _ in
                guard state.generation == ifGeneration else { return (false, false) }
                originalAuthGeneration = state.authGeneration
                try state.advanceAuthentication(after: floor)
                try state.advance()
                state.session = nil
                state.authenticationSwitches = []
                state.attempts = []
                state.signupOverflow = nil
                state.refreshUncertain = false
                state.refreshRequestID = nil
                return (true, true)
            }
            if removed {
                context.removeSignups(through: originalAuthGeneration)
                await coordinator.discardVolatileSession()
            }
            return removed
        } catch let error as ClientError {
            if error.code != "offline_storage_error" { context.block(error) }
            await coordinator.discardVolatileSession()
            throw error
        }
    }

    public func saveAttempt(id: String, email: String, screen: String, acceptedAt: String,
                            expiresAt: String, ifGeneration: UInt64) async throws -> Bool {
        try transaction { state in
            guard state.generation == ifGeneration else { return (false, false) }
            try state.prune(now: Int64(Date().timeIntervalSince1970))
            try state.advance()
            let attempt = DeviceAttempt(id: id, email: email, screen: screen, acceptedAt: acceptedAt,
                                        expiresAt: expiresAt, sequence: state.generation)
            try attempt.validate()
            state.attempts.removeAll { $0.screen == screen }
            state.attempts.append(attempt)
            return (true, true)
        }
    }

    func reserveSignup(startedAt: Date) throws -> (DeviceSnapshot, String) {
        try transaction { state in
            let reservation = UUID().uuidString
            var pending = state.signupOverflow ?? [:]
            pending[reservation] = Int64(startedAt.timeIntervalSince1970) + 86_400
            state.signupOverflow = pending
            try state.advance()
            return ((try snapshotValue(state), reservation), true)
        }
    }

    func cancelSignup(_ reservation: String, after before: DeviceSnapshot) throws {
        try transaction { state in
            guard state.installation == before.state.installation,
                  state.signupOverflow?.removeValue(forKey: reservation) != nil else { return ((), false) }
            try state.advance()
            return ((), true)
        }
    }

    func saveSignup(id: String, email: String, startedAt: Date, after before: DeviceSnapshot,
                    reservation: String? = nil) throws {
        let formatter = ISO8601DateFormatter()
        let acceptedAt = formatter.string(from: startedAt)
        let expiresAt = formatter.string(from: startedAt.addingTimeInterval(86_400))
        let pending = DeviceAttempt(id: id, email: email, screen: id, acceptedAt: acceptedAt,
                                    expiresAt: expiresAt, sequence: before.generation)
        try pending.validate()
        let keepInMemory: Bool
        var signupGeneration = before.localAuthGeneration
        do {
            keepInMemory = try transaction { state in
                guard state.installation == before.state.installation else { return (false, false) }
                let sameUser = before.userID != nil && state.session?.userID == before.userID
                guard state.authGeneration == before.localAuthGeneration
                    || (reservation != nil && sameUser) else { return (false, false) }
                if let reservation, state.signupOverflow?.removeValue(forKey: reservation) == nil {
                    return (false, false)
                }
                signupGeneration = state.authGeneration
                try state.prune(now: Int64(Date().timeIntervalSince1970))
                try state.advance()
                state.attempts.removeAll { $0.id == id }
                if state.attempts.count >= DeviceLimits.attempts {
                    var overflow = state.signupOverflow ?? [:]
                    overflow[id] = try pending.expiry()
                    state.signupOverflow = overflow
                    if state.acceptedOverflowEmails == nil { state.acceptedOverflowEmails = [:] }
                    state.acceptedOverflowEmails?[id] = email
                    return (false, true)
                }
                state.signupOverflow?.removeValue(forKey: id)
                let attempt = DeviceAttempt(
                    id: id, email: email, screen: id, acceptedAt: acceptedAt,
                    expiresAt: expiresAt, sequence: state.generation
                )
                try attempt.validate()
                state.attempts.append(attempt)
                return (false, true)
            }
        } catch let error as ClientError where error.detail == "device_storage_unavailable" || error.detail == "device_storage_full" {
            keepInMemory = true
        }
        if keepInMemory {
            context.rememberSignup(pending, reservation: reservation, installation: before.state.installation,
                                   generation: signupGeneration)
        }
    }

    func clearVerifiedOverflow(_ attempt: String, after before: DeviceSnapshot) throws {
        try transaction { state in
            guard state.installation == before.state.installation,
                  state.signupOverflow?.removeValue(forKey: attempt) != nil else { return ((), false) }
            try state.advance()
            return ((), true)
        }
    }

    func suppressConsumedSignup(_ email: String, after before: DeviceSnapshot) {
        context.suppressSignup(email: email, installation: before.state.installation, generation: before.localAuthGeneration)
    }

    private func signupAttempts(in state: DeviceState) -> [DeviceAttempt] {
        let formatter = ISO8601DateFormatter()
        let overflow = state.acceptedOverflowEmails?.compactMap { id, email -> DeviceAttempt? in
            guard let expiry = state.signupOverflow?[id] else { return nil }
            let acceptedAt = Date(timeIntervalSince1970: Double(expiry - DeviceLimits.attemptLifetime))
            let expiresAt = Date(timeIntervalSince1970: Double(expiry))
            return DeviceAttempt(id: id, email: email, screen: id, acceptedAt: formatter.string(from: acceptedAt),
                                 expiresAt: formatter.string(from: expiresAt), sequence: 0)
        } ?? []
        let persisted = state.attempts + overflow
        return persisted + context.pendingSignups(generation: state.authGeneration)
            .filter { item in !persisted.contains { $0.id == item.id } }
    }

    private func removeSignups(email: String, from state: inout DeviceState) {
        let ids = Set(signupAttempts(in: state).filter { $0.email == email }.map(\.id))
        let reservations = context.reservations(for: ids)
        state.attempts.removeAll { $0.email == email }
        if let overflow = state.signupOverflow {
            let retained = overflow.filter { !ids.contains($0.key) && !reservations.contains($0.key) }
            state.signupOverflow = retained.isEmpty ? nil : retained
        }
    }

    public func discardAttempt(_ attempt: DeviceAttempt, ifGeneration: UInt64) async throws -> Bool {
        try transaction { state in
            guard state.generation == ifGeneration else { return (false, false) }
            guard let index = state.attempts.firstIndex(where: { $0.id == attempt.id && $0.screen == attempt.screen }) else {
                return (true, false)
            }
            state.attempts.remove(at: index)
            try state.advance()
            return (true, true)
        }
    }

    #if CHICKINFRY_CONFORMANCE
    @_spi(Conformance)
    public func signupFixture(age: Bool) throws -> Int {
        try transactionWithFiles(pruneBeforeWrite: false) { state, _ in
            let count = state.attempts.count
            if age {
                guard count == 1, let attempt = state.attempts.first else { throw ClientError.invalidArgument }
                let formatter = ISO8601DateFormatter()
                let started = try deviceDate(attempt.acceptedAt).addingTimeInterval(-86_400)
                state.attempts[0] = DeviceAttempt(id: attempt.id, email: attempt.email, screen: attempt.screen,
                    acceptedAt: formatter.string(from: started), expiresAt: attempt.expiresAt, sequence: attempt.sequence)
                try state.advance()
            }
            return (count, age)
        }
    }
    #endif

    func singleSignupAttempt(now: Date = Date()) throws -> String? {
        try transaction { state in
            let time = Int64(now.timeIntervalSince1970)
            guard time >= state.observedAt else { return (nil, false) }
            let count = state.attempts.count
            let overflow = state.signupOverflow
            try state.prune(now: time)
            let changed = count != state.attempts.count || overflow != state.signupOverflow
            let knownOverflow = state.signupOverflow.map { overflow in
                let unresolved = overflow.filter { state.acceptedOverflowEmails?[$0.key] == nil }
                return context.knowsSignups(unresolved.keys, generation: state.authGeneration)
            } ?? true
            guard state.authenticationSwitches.isEmpty, !state.refreshUncertain, knownOverflow else {
                return (nil, changed)
            }
            let consumed = context.consumedSignups(generation: state.authGeneration)
            let live = try signupAttempts(in: state).filter { try $0.expiry() > time && !consumed.contains($0.email) }
            let id: String?
            if live.count == 1, try deviceTimestamp(live[0].acceptedAt) <= time {
                id = live[0].id
            } else {
                id = nil
            }
            return (id, changed)
        }
    }

    public func attempt(screen: String, now: Date = Date()) async throws -> DeviceAttempt? {
        try transaction { state in
            let time = Int64(now.timeIntervalSince1970)
            guard time >= state.observedAt else { return (nil, false) }
            try state.prune(now: time)
            let value = state.attempts.first { $0.screen == screen }
            if let value, time < (try deviceTimestamp(value.acceptedAt)) { return (nil, false) }
            return (value, true)
        }
    }

    private func matches(_ state: DeviceState, _ expected: SessionRecord) throws -> Bool {
        guard expected.deviceGeneration == nil || expected.deviceGeneration == state.generation else { return false }
        guard expected.deviceRefreshRequestID == nil || expected.deviceRefreshRequestID == state.refreshRequestID else { return false }
        return try state.session?.restore(generation: state.generation).credential == expected.credential
    }

    private func transaction<Value>(_ action: (inout DeviceState) throws -> (Value, Bool)) throws -> Value {
        try transactionWithFiles { state, _ in try action(&state) }
    }

    private func transactionWithFiles<Value>(purgeReadCache: Bool = false, pruneBeforeWrite: Bool = true,
                                              _ action: (inout DeviceState, DeviceFiles?) throws -> (Value, Bool)) throws -> Value {
        try context.check()
        if case .some(.disabled) = persist {
            var state = memory
            if let installation = state.installation { _ = context.bindInstallation(installation) }
            let (value, changed) = try action(&state, nil)
            if changed { _ = try state.encoded(); memory = state }
            return value
        }
        if case .some(.dir(let path)) = persist { _ = try DeviceFiles(path: path, baseDirectory: true) }
        let files = try DeviceFiles(path: location())
        let locking = usesKeychain ? try DeviceFiles(path: appLocation()) : files
        return try locking.locked {
            var installation: String?
            #if canImport(Security)
            if usesKeychain { installation = try establishInstallation(locking).id }
            #endif
            let identity: DeviceIdentity
            if let bytes = try files.read("identity", limit: 1024) {
                guard let decoded = try? JSONDecoder().decode(DeviceIdentity.self, from: bytes),
                      UUID(uuidString: decoded.installation) != nil else { throw deviceError("device_storage_corrupt") }
                if let installation, decoded.installation != installation {
                    guard decoded.backend == "keychain" else { throw deviceError("device_storage_corrupt") }
                    identity = DeviceIdentity(installation: installation, backend: "keychain")
                    try prepareNewIdentity(identity, files: files)
                } else { identity = decoded }
            } else {
                let backend = usesKeychain ? "keychain" : "file"
                guard try files.read("state") == nil else { throw deviceError("device_storage_corrupt") }
                identity = DeviceIdentity(installation: installation ?? UUID().uuidString, backend: backend)
                try prepareNewIdentity(identity, files: files)
            }
            guard boundInstallation == nil || boundInstallation == identity.installation else {
                throw ClientError(code: "session_changed", status: nil)
            }
            boundInstallation = identity.installation
            let bytes = try read(identity: identity, files: files)
            var state = try decode(bytes, identity: identity)
            _ = context.bindInstallation(identity.installation)
            try files.discardPendingWrites()
            let (value, changed) = try action(&state, files)
            if changed {
                if pruneBeforeWrite { try state.prune(now: Int64(Date().timeIntervalSince1970)) }
                try write(state.encoded(), identity: identity, files: files, creating: false)
                if purgeReadCache {
                    // Commit the session fence first so a failed cache deletion cannot restore access.
                    do { try files.remove(DeviceReadCache.file) }
                    catch { throw offlineStorageError(error) }
                }
            }
            return value
        }
    }

    private func prepareNewIdentity(_ identity: DeviceIdentity, files: DeviceFiles) throws {
        let empty = try DeviceState(scope: scope, installation: identity.installation).encoded()
        #if canImport(Security)
        if usesKeychain, let existing = try keychain(identity).loadIfPresent() {
            _ = try decode(existing, identity: identity)
        } else { try write(empty, identity: identity, files: files, creating: true) }
        #else
        try write(empty, identity: identity, files: files, creating: true)
        #endif
        try files.write("identity", data: JSONEncoder().encode(identity))
    }

    private func decode(_ bytes: Data, identity: DeviceIdentity) throws -> DeviceState {
        struct Version: Decodable { let version: Int }
        guard let header = try? JSONDecoder().decode(Version.self, from: bytes) else {
            throw deviceError("device_storage_corrupt")
        }
        guard header.version == 1 else { throw deviceError("device_storage_version_unsupported") }
        do {
            let state = try JSONDecoder().decode(DeviceState.self, from: bytes)
            guard state.scope == scope, state.installation == identity.installation,
                  state.session?.origin == nil || state.session?.origin == origin else {
                throw deviceError("device_storage_corrupt")
            }
            _ = try state.encoded()
            return state
        } catch let error as ClientError where DeviceLimits.errorCodes.contains(error.detail) { throw error }
        catch { throw deviceError("device_storage_corrupt") }
    }

    private func read(identity: DeviceIdentity, files: DeviceFiles) throws -> Data {
        guard identity.backend == (usesKeychain ? "keychain" : "file") else {
            throw deviceError("device_storage_corrupt")
        }
        #if canImport(Security)
        if usesKeychain { return try keychain(identity).load() }
        #endif
        guard identity.backend == "file", let data = try files.read("state") else {
            throw deviceError("device_storage_corrupt")
        }
        return data
    }

    private func write(_ data: Data, identity: DeviceIdentity, files: DeviceFiles, creating: Bool) throws {
        #if canImport(Security)
        if usesKeychain {
            if creating { try keychain(identity).create(data) }
            else { try keychain(identity).replace(data) }
            return
        }
        #endif
        try files.write("state", data: data)
    }

    #if canImport(Security)
    private func keychain(_ identity: DeviceIdentity) -> DeviceKeychain {
        DeviceKeychain(service: "com.chickinfry.device." + scope.app,
                        account: [identity.installation, scope.project, scope.environment, origin].joined(separator: "/"),
                        calls: keychainCalls)
    }
    #endif

    private nonisolated func appLocation() throws -> String {
        let root = try deviceStateRoot(persist)
        let base = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        guard root.hasPrefix("/"), !["/tmp", "/private/tmp", "/var/tmp"].contains(base.path) else { throw deviceError() }
        if case .some(.dir) = persist { return [root, scope.app].joined(separator: "/") }
        var ancestor = base
        while ancestor.path != "/" {
            guard !FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".git").path) else {
                throw deviceError()
            }
            ancestor.deleteLastPathComponent()
        }
        return [root, scope.app].joined(separator: "/")
    }

    private nonisolated func location() throws -> String {
        let encodedOrigin = Data(origin.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
        return ([try appLocation(), scope.project, scope.environment] + stride(from: 0, to: encodedOrigin.count, by: 128).map {
            String(Array(encodedOrigin)[$0..<min($0 + 128, encodedOrigin.count)])
        }).joined(separator: "/")
    }

    public nonisolated var description: String { "DeviceSessionStore" }
    public nonisolated var debugDescription: String { description }
    public nonisolated var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

private func deviceTimestamp(_ value: String) throws -> Int64 {
    try Int64(deviceDate(value).timeIntervalSince1970)
}

private func deviceDate(_ value: String) throws -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var date = formatter.date(from: value)
    if date == nil { formatter.formatOptions = [.withInternetDateTime]; date = formatter.date(from: value) }
    guard let date, date.timeIntervalSince1970 >= 0,
          date.timeIntervalSince1970 < Double(Int64.max - DeviceLimits.attemptLifetime) else {
        throw deviceError("device_storage_corrupt")
    }
    return date
}
