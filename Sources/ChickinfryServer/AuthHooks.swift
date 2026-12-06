#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

public struct AuthUser: Sendable {
    public let id: String
    public let email: String
    public let createdAt: String
}

public struct AuthHookContext: Sendable {
    @_spi(Generated) public let _database: _DatabaseConnection
}

public struct AuthHooks: Sendable {
    let userCreating: (@Sendable (AuthHookContext, AuthUser) async throws -> Void)?
    let userCreated: (@Sendable (AuthUser) async throws -> Void)?

    public init(
        userCreating: (@Sendable (AuthHookContext, AuthUser) async throws -> Void)? = nil,
        userCreated: (@Sendable (AuthUser) async throws -> Void)? = nil
    ) {
        self.userCreating = userCreating
        self.userCreated = userCreated
    }

    var hasHandlers: Bool { userCreating != nil || userCreated != nil }
}

struct AuthHookFrame: Sendable {
    enum Hook: String, Sendable { case userCreating, userCreated }

    let hook: Hook
    let user: AuthUser

    init(_ bytes: Data) throws {
        guard case .object(let fields, let keys) = try? JSONBody.parse(bytes), fields.count == 3,
              let version = keys[Array("version".utf8)], case .number("1") = fields[version].value,
              let hookKey = keys[Array("hook".utf8)], case .string(let name) = fields[hookKey].value,
              let hook = Hook(rawValue: name),
              let userKey = keys[Array("user".utf8)], case .object(let user, let userKeys) = fields[userKey].value,
              user.count == 3,
              let idKey = userKeys[Array("id".utf8)], case .string(let id) = user[idKey].value, !id.isEmpty,
              let emailKey = userKeys[Array("email".utf8)], case .string(let email) = user[emailKey].value, !email.isEmpty,
              let createdKey = userKeys[Array("createdAt".utf8)], case .string(let createdAt) = user[createdKey].value,
              createdAt.utf8.dropFirst(10).first == 84, createdAt.hasSuffix("Z"),
              (try? databaseTimestamp(createdAt)) != nil else {
            throw HostFailure.invalidFrame
        }
        self.hook = hook
        self.user = AuthUser(id: id, email: email, createdAt: createdAt)
    }
}

extension ApplicationOptions {
    func invokeHook(_ frame: AuthHookFrame, lease: UInt64?) async -> ServerResponse {
        let success = ServerResponse(status: 200, body: Data())
        let failure = ServerResponse.failure("operation_failed", status: 500)
        switch frame.hook {
        case .userCreating:
            guard let lease, let host = HostRequest.current else { return failure }
            let database = _DatabaseConnection(host: host, lease: lease, supportsShareLock: false)
            let result: ServerResponse
            do {
                try await authHooks.userCreating?(AuthHookContext(_database: database), frame.user)
                result = success
            } catch {
                result = failure
            }
            await database.close()
            return result
        case .userCreated:
            guard lease == nil else { return failure }
            do {
                try await authHooks.userCreated?(frame.user)
                return success
            } catch {
                return failure
            }
        }
    }
}
