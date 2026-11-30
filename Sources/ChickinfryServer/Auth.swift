#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

public struct AuthSession: Codable, Equatable, Sendable {
    public struct User: Codable, Equatable, Sendable {
        public let id: String
        public let email: String
    }

    public let id: String
    public let user: User
    public let authenticatedAt: String?

    init(id: String, user: User, authenticatedAt: String? = nil) {
        self.id = id
        self.user = user
        self.authenticatedAt = authenticatedAt
    }
}

public struct AuthenticatedContext<SessionValue: Sendable>: Sendable {
    public struct Auth: Sendable {
        public let session: SessionValue
    }

    @_spi(Generated) public let base: Context
    public let auth: Auth
    public var request: Context.Request { base.request }

    init(_ base: Context, session: SessionValue) {
        self.base = base
        self.auth = Auth(session: session)
    }

    public func log(level: String, message: String, fields: [String: LogValue]? = nil) async {
        await base.log(level: level, message: message, fields: fields)
    }
}

struct RequestAuth: Sendable {
    let session: AuthSession?

    init(_ value: JSONValue) throws {
        guard case .object(let members, let indices) = value, members.count == 2,
              let version = indices[Array("version".utf8)], case .number("1") = members[version].value,
              let session = indices[Array("session".utf8)] else { throw HostFailure.invalidFrame }

        switch members[session].value {
        case .null:
            self.session = nil
        case .object(let fields, let keys):
            let authenticationTime = keys[Array("authenticatedAt".utf8)]
            guard fields.count == (authenticationTime == nil ? 2 : 3),
                  let id = keys[Array("id".utf8)], case .string(let sessionID) = fields[id].value, !sessionID.isEmpty,
                  let user = keys[Array("user".utf8)], case .object(let userFields, let userKeys) = fields[user].value,
                  userFields.count == 2,
                  let userIDIndex = userKeys[Array("id".utf8)], case .string(let userID) = userFields[userIDIndex].value, !userID.isEmpty,
                  let email = userKeys[Array("email".utf8)], case .string(let address) = userFields[email].value, !address.isEmpty
            else { throw HostFailure.invalidFrame }
            let authenticatedAt: String?
            switch authenticationTime.map({ fields[$0].value }) {
            case nil, .some(.null): authenticatedAt = nil
            case .some(.string(let value)) where !value.isEmpty: authenticatedAt = value
            default: throw HostFailure.invalidFrame
            }
            self.session = AuthSession(id: sessionID, user: .init(id: userID, email: address), authenticatedAt: authenticatedAt)
        default:
            throw HostFailure.invalidFrame
        }
    }
}

struct RequestMetadata: Sendable {
    static let byteLimit = 4 << 20

    let operation: String
    let context: Context
    let rid: UInt64?
    let deadlineMilliseconds: UInt64?
    let auth: RequestAuth?

    init(_ data: Data) throws {
        guard data.count <= Self.byteLimit else { throw HostFailure.invalidFrame }
        enum Key: String, CodingKey { case operation, context, rid, deadlineMilliseconds }
        let value = try JSONBody.parse(data)
        guard case .object(let members, let indices) = value else { throw HostFailure.invalidFrame }
        let frame = try JSONValueDecoder(value).container(keyedBy: Key.self)
        operation = try frame.decode(String.self, forKey: .operation)
        context = try frame.decode(Context.self, forKey: .context)
        rid = try frame.decodeIfPresent(UInt64.self, forKey: .rid)
        deadlineMilliseconds = try frame.decodeIfPresent(UInt64.self, forKey: .deadlineMilliseconds)
        auth = try indices[Array("auth".utf8)].map { try RequestAuth(members[$0].value) }
        guard auth == nil || rid != nil else { throw HostFailure.invalidFrame }
    }
}
