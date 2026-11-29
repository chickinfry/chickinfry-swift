import Foundation
#if canImport(CryptoKit)
import CryptoKit
#elseif ClientTransport
import Crypto
#endif

/// The origin and durability of a generated read result.
@_spi(Generated)
public struct OfflineReadMetadata: Sendable {
    public let fromCache: Bool
    public let pending = false
    public let storedAt: String?

    init(fromCache: Bool = false, storedAt: String? = nil) {
        self.fromCache = fromCache
        self.storedAt = storedAt
    }

    static let online = Self()
}

@_spi(Generated)
public enum OfflineReadField: Sendable {
    case value
    case record([String: OfflineReadField])

    func project(_ wire: Any) throws -> Any {
        switch self {
        case .value: return wire
        case .record(let fields):
            if wire is NSNull { return wire }
            if let list = wire as? [Any] { return try list.map { try project($0) } }
            guard let record = wire as? [String: Any] else { throw deviceError("device_storage_corrupt") }
            var selected: [String: Any] = [:]
            for (name, shape) in fields {
                if let value = record[name] { selected[name] = try shape.project(value) }
            }
            return selected
        }
    }
}

extension Transport {
    @_spi(Generated)
    public func invokeOfflineRead<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type, isPublic: Bool,
        revision: String, fields: [String: OfflineReadField],
        attach: @escaping @Sendable (Output, OfflineReadMetadata) -> Output
    ) async throws -> Output {
        if let http = self as? HTTPTransport {
            return try await http.cachedRead(operation, input: input, as: outputType, isPublic: isPublic,
                                             read: .init(revision: revision, fields: fields, attach: attach))
        }
        let output = try await isPublic ? invokePublic(operation, input: input, as: outputType)
            : invoke(operation, input: input, as: outputType)
        return attach(output, .online)
    }

    @_spi(Generated)
    public func invokeOfflineDisabled<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type, isPublic: Bool
    ) async throws -> Output {
        do {
            return try await isPublic ? invokePublic(operation, input: input, as: outputType)
                : invoke(operation, input: input, as: outputType)
        } catch let error as ClientError where error.connectionLoss {
            throw ClientError(code: "offline_unavailable", status: nil)
        }
    }
}

struct OfflineRead<Output>: Sendable {
    let revision: String
    let fields: [String: OfflineReadField]
    let attach: @Sendable (Output, OfflineReadMetadata) -> Output
}

struct DeviceReadCache: Codable {
    static let file = "read-cache"
    static let limit = 2 * 1024 * 1024

    struct Entry: Codable, Sendable {
        let storedAt: Date
        let data: Data

        func metadata(fromCache: Bool) -> OfflineReadMetadata {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return OfflineReadMetadata(fromCache: fromCache, storedAt: formatter.string(from: storedAt))
        }
    }

    let version: Int
    let installation: String?
    let generation: UInt64
    let user: String
    let session: String
    var observedAt: Date
    var entries: [String: Entry]

    static func key(operation: String, revision: String, body: Data) -> String {
        var digest = SHA256()
        digest.update(data: Data((operation + "\0" + revision + "\0").utf8))
        digest.update(data: body)
        return Data(digest.finalize()).base64EncodedString()
    }

    static func load(from files: DeviceFiles, state: DeviceState, session: StoredSession) throws -> Self {
        if let data = try files.read(file, limit: limit) {
            guard let cache = try? JSONDecoder().decode(Self.self, from: data), cache.version == 1,
                  cache.observedAt.timeIntervalSince1970.isFinite,
                  cache.entries.values.allSatisfy({ $0.storedAt <= cache.observedAt }) else {
                throw deviceError("device_storage_corrupt")
            }
            if cache.installation == state.installation, cache.generation == state.authGeneration,
               cache.user == session.userID, cache.session == session.sessionID { return cache }
        }
        return Self(version: 1, installation: state.installation, generation: state.authGeneration,
                    user: session.userID, session: session.sessionID, observedAt: .distantPast, entries: [:])
    }

    mutating func save(to files: DeviceFiles, keeping newest: String? = nil) throws {
        let encoder = JSONEncoder()
        var bytes = try encoder.encode(self)
        if bytes.count > Self.limit, let newest {
            let oldest = entries.keys.filter { $0 != newest }.sorted { entries[$0]!.storedAt < entries[$1]!.storedAt }
            // Empty results can be numerous. Drop the oldest in batches to bound encoding work.
            var remaining = oldest[...]
            while bytes.count > Self.limit, !remaining.isEmpty {
                let count = max(1, remaining.count / 4)
                for key in remaining.prefix(count) { entries.removeValue(forKey: key) }
                remaining = remaining.dropFirst(count)
                bytes = try encoder.encode(self)
            }
        }
        try files.write(Self.file, data: bytes, limit: Self.limit)
    }
}

func offlineStorageError(_ error: any Error) -> ClientError {
    let failure = error as? ClientError
    let reason: String
    switch failure?.detail {
    case "device_storage_full": reason = "capacity"
    case "device_storage_corrupt", "device_storage_version_unsupported": reason = "corrupt"
    default: reason = failure?.storagePermission == true ? "permission" : "unavailable"
    }
    return ClientError(code: "offline_storage_error", status: nil, reason: reason)
}
