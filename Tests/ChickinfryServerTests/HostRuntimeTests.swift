#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Testing
@_spi(Generated) @testable import ChickinfryServer

private let ok = ServerResponse(status: 200, body: Data("{}".utf8))
private func bytes(_ value: String) -> Data { Data(value.utf8) }

@Test func databaseErrorsExposeCodeAndNeutralMessage() {
    let duplicate = DatabaseError("23505")
    #expect(duplicate.code == "23505")
    #expect(duplicate.message == "Database operation failed.")
    #expect(DatabaseError("commit_unknown").message == "Transaction commit outcome is unknown.")
}

private actor UncooperativeGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

private struct Harness: Sendable {
    let runtime: HostRuntime
    let calls: AsyncStream<HostCall>
    let responses: AsyncStream<Int32>
    let results: AsyncStream<ServerResponse>

    init() {
        let calls = AsyncStream<HostCall>.makeStream()
        let responses = AsyncStream<Int32>.makeStream()
        let results = AsyncStream<ServerResponse>.makeStream()
        self.calls = calls.stream
        self.responses = responses.stream
        self.results = results.stream
        runtime = HostRuntime(send: { calls.continuation.yield($0) }, settle: { id, response in
            responses.continuation.yield(id)
            results.continuation.yield(response)
        })
    }

    func reply(_ call: HostCall, _ value: String = "{}", success: Bool = true) async {
        await runtime.receive(call.id, succeeded: success, bytes: bytes(value))
    }
}

@Test func emptyRealtimeChannelReturnsInvalidArgument() async throws {
    struct Empty: Decodable {}
    let application = Application(operations: [Operation("realtime.open", input: Empty.self) { context, _ in
        try context._realtime().subscribe("")._grant()
    }])
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 16) {
        var context = Context(request: .init(method: "POST", path: "/realtime.open", headers: [:]))
        context.databaseHost = HostRequest.current
        return await application.handle("realtime.open", body: bytes("{}"), context: context)
    }
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    await h.reply(finish)
    let response = try #require(await results.next())
    #expect(response.status == 400)
    #expect(response.body == bytes(#"{"error":"invalid_argument"}"#))
}

@Test func contextLogFailureDoesNotStopRequest() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 17) {
        var context = Context(request: .init(method: "POST", path: "/probe.run", headers: [:]))
        context.databaseHost = HostRequest.current
        await context.log(level: "invalid", message: "drop this")
        await context.log(level: "info", message: "drop this", fields: ["number": .number(.infinity)])
        await context.log(level: "warn", message: "first", fields: ["key": .array([.integer(9), .null])])
        await context.log(level: "info", message: "second")
        return ok
    }
    let first = try #require(await calls.next())
    #expect(first.channel == .log)
    #expect(try HostFrame.decode(first.bytes) == ["rid": .integer(17), "level": .string("warn"), "message": .string("first"),
                                                 "fields": .object(["key": .array([.integer(9), .null])])])
    await h.reply(first, "", success: false)
    let second = try #require(await calls.next())
    #expect(second.channel == .log)
    #expect(try HostFrame.decode(second.bytes) == ["rid": .integer(17), "level": .string("info"), "message": .string("second")])
    await h.reply(second, #"{"error":"log_failed"}"#)
    let finish = try #require(await calls.next())
    #expect(try HostFrame.decode(finish.bytes)["cancel"] == .bool(false))
    await h.reply(finish)
    #expect(await results.next()?.status == 200)
}

@Test func namedStorageUsesRequestHostAndPreservesBytesAndErrors() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 30) {
        var context = Context(request: .init(method: "POST", path: "/probe.run", headers: [:]))
        context.databaseHost = HostRequest.current
        let storage = context._storage("files")
        try await storage.put("item", Data([0, 255, 1]), "application/octet-stream")
        #expect(try await storage.get("item") == Data([0, 255, 1]))
        #expect(try await storage.get("missing") == nil)
        for (key, code, status) in [("denied", "operation_failed", 500), ("unbound", "service_unavailable", 503)] {
            do {
                _ = try await storage.get(key)
                Issue.record("Storage read must fail")
            } catch let error as OperationError {
                #expect(error.code == code)
                #expect(error.status == status)
            }
        }
        return ok
    }
    let put = try #require(await calls.next())
    #expect(put.channel == .storage)
    #expect(try HostFrame.decode(put.bytes) == [
        "rid": .integer(30), "op": .string("put"), "name": .string("files"), "key": .string("item"),
        "bytes": .string("AP8B"), "contentType": .string("application/octet-stream"),
    ])
    await h.reply(put)
    for (key, response) in [
        ("item", #"{"value":"AP8B"}"#), ("missing", #"{"value":null}"#),
        ("denied", #"{"error":"operation_failed"}"#), ("unbound", #"{"error":"service_unavailable"}"#),
    ] {
        let get = try #require(await calls.next())
        #expect(get.channel == .storage)
        #expect(try HostFrame.decode(get.bytes) == [
            "rid": .integer(30), "op": .string("get"), "name": .string("files"), "key": .string(key),
        ])
        await h.reply(get, response)
    }
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    await h.reply(finish)
    #expect(await results.next()?.status == 200)
}

@Test func hostContinuationsAreOneShotAndRequestsStayIsolated() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    func response() async -> Int32? {
        await withTaskGroup(of: Int32?.self) { group in
            group.addTask {
                var responses = h.responses.makeAsyncIterator()
                return await responses.next()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
    try await h.runtime.start(1, rid: 4_294_967_300) {
        let host = try #require(HostRequest.current)
        let result = try await host.database(bytes(#"{"op":"query","sql":"slow","params":[]}"#))
        #expect(result == bytes(#"{"rows":[{"value":"first"}]}"#))
        return ok
    }
    let slow = try #require(await calls.next())
    #expect(try HostFrame.decode(slow.bytes)["rid"] == .integer(4_294_967_300))
    try await h.runtime.start(2, rid: 8) { ok }
    let fastFinish = try #require(await calls.next())
    #expect(fastFinish.channel == .finish)
    #expect(try HostFrame.decode(fastFinish.bytes)["rid"] == .integer(8))
    #expect(await h.runtime.snapshot(2)?.cleanupComplete == false)
    await h.reply(fastFinish)
    let active = try #require(await h.runtime.snapshot(1))
    #expect(active.phase == .running)
    #expect(await response() == 2)
    await h.reply(slow, #"{"rows":[{"value":"first"}]}"#)
    await h.reply(slow, #"{"rows":[{"value":"wrong"}]}"#)
    let finish = try #require(await calls.next())
    await h.reply(finish)
    #expect(await response() == 1)
    #expect(await h.runtime.snapshot(1) == nil)
}

@Test func transactionSealsBeforeCommitAndPreservesUnknown() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    try await h.runtime.start(1, rid: 99) {
        let host = try #require(HostRequest.current)
        _ = try await host.database(bytes(#"{"op":"begin"}"#))
        _ = try await host.database(bytes(#"{"op":"exec","lease":41,"sql":"write","params":[]}"#))
        do { _ = try await host.database(bytes(#"{"op":"commit","lease":41}"#)); Issue.record("Commit must fail") }
        catch { #expect((error as? HostFailure)?.code == "commit_unknown") }
        for frame in [#"{"op":"exec","lease":41,"sql":"late","params":[]}"#, #"{"op":"rollback","lease":41}"#, #"{"op":"commit","lease":41}"#] {
            await #expect(throws: HostFailure.self) { _ = try await host.database(bytes(frame)) }
        }
        return ok
    }
    let begin = try #require(await calls.next())
    await h.reply(begin, #"{"lease":41}"#)
    let exec = try #require(await calls.next())
    #expect(try HostFrame.decode(exec.bytes)["lease"] == .integer(41))
    await h.reply(exec, #"{"rows":[]}"#)
    let commit = try #require(await calls.next())
    #expect(await h.runtime.snapshot(1)?.transaction == .committing(41))
    await h.reply(commit, #"{"error":"commit_unknown"}"#)
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    #expect(await h.runtime.snapshot(1)?.transaction == .commitUnknown)
    await h.reply(finish)
    #expect(await responses.next() == 1)
}

@Test func cancellationBlocksNewIOAndWaitsForTaskAndHostCleanup() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    let gate = UncooperativeGate()
    try await h.runtime.start(1, rid: 10) {
        let host = try #require(HostRequest.current)
        do { _ = try await host.database(bytes(#"{"op":"begin"}"#)) }
        catch is CancellationError {}
        await #expect(throws: CancellationError.self) {
            _ = try await host.database(bytes(#"{"op":"query","sql":"forbidden","params":[]}"#))
        }
        await #expect(throws: CancellationError.self) {
            _ = try await Storage(name: "files", host: host).get("forbidden")
        }
        await gate.wait()
        return ok
    }
    let begin = try #require(await calls.next())
    await h.runtime.cancel(1)
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    #expect(try HostFrame.decode(finish.bytes)["cancel"] == .bool(true))
    await h.reply(finish)
    #expect(await h.runtime.snapshot(1)?.cleanupComplete == true)
    #expect(await h.runtime.snapshot(1)?.phase == .stopping)
    await h.reply(begin, #"{"lease":76}"#)
    #expect(await h.runtime.snapshot(1)?.transaction == .discarded)
    await gate.open()
    #expect(await responses.next() == 1)
    #expect(await h.runtime.snapshot(1) == nil)
}

private struct CommitCase: Sendable {
    let transmission: CommitTransmission
    let responseComplete: Bool
    let outcomeUnknown: Bool?
}

@Test(arguments: [
    CommitCase(transmission: .notStarted, responseComplete: false, outcomeUnknown: false),
    CommitCase(transmission: .mayHaveStarted, responseComplete: false, outcomeUnknown: true),
    CommitCase(transmission: .unobserved, responseComplete: false, outcomeUnknown: nil),
    CommitCase(transmission: .mayHaveStarted, responseComplete: true, outcomeUnknown: false),
    CommitCase(transmission: .unobserved, responseComplete: true, outcomeUnknown: false),
])
private func cancellationUsesCommitEvidenceRatherThanMethodEntry(_ facts: CommitCase) async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    try await h.runtime.start(1, rid: 5) {
        let host = try #require(HostRequest.current)
        _ = try await host.database(bytes(#"{"op":"begin"}"#))
        do { _ = try await host.database(bytes(#"{"op":"commit","lease":7}"#)) }
        catch is CancellationError {}
        return ok
    }
    let begin = try #require(await calls.next())
    await h.reply(begin, #"{"lease":7}"#)
    let commit = try #require(await calls.next())
    await h.runtime.observeCommit(commit.id, transmission: facts.transmission, responseComplete: facts.responseComplete)
    if facts.transmission == .mayHaveStarted {
        await h.runtime.observeCommit(commit.id, transmission: .notStarted, responseComplete: false)
    }
    await h.runtime.cancel(1)
    let finish = try #require(await calls.next())
    let snapshot = try #require(await h.runtime.snapshot(1))
    #expect(snapshot.outcomeUnknown == facts.outcomeUnknown)
    #expect(snapshot.transaction == (facts.outcomeUnknown == true ? .commitUnknown : .discarded))
    await h.reply(commit)
    #expect(await h.runtime.snapshot(1)?.transaction == snapshot.transaction)
    await h.reply(finish)
    #expect(await responses.next() == 1)
}

@Test(arguments: ["binding_unavailable", "log_failed"])
func crossChannelCommitErrorPreservesUncertainty(_ code: String) async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    try await h.runtime.start(1, rid: 5) {
        let host = try #require(HostRequest.current)
        _ = try await host.database(bytes(#"{"op":"begin"}"#))
        _ = try await host.database(bytes(#"{"op":"commit","lease":7}"#))
        return ok
    }
    let begin = try #require(await calls.next())
    await h.reply(begin, #"{"lease":7}"#)
    let commit = try #require(await calls.next())
    #expect(try HostFrame.decode(commit.bytes)["op"] == .string("commit"))
    await h.runtime.observeCommit(commit.id, transmission: .mayHaveStarted, responseComplete: false)
    await h.reply(commit, "{\"error\":\"\(code)\"}")
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    let snapshot = try #require(await h.runtime.snapshot(1))
    #expect(snapshot.transaction == .commitUnknown)
    #expect(snapshot.outcomeUnknown == true)
    await h.reply(commit)
    #expect(await h.runtime.snapshot(1)?.transaction == snapshot.transaction)
    await h.reply(finish)
    #expect(await responses.next() == 1)
}

@Test func handlerReturningWithPendingCommitSettlesAsFailure() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    let gate = UncooperativeGate()
    let children = AsyncStream<Task<Void, Never>>.makeStream()
    try await h.runtime.start(1, rid: 5) {
        children.continuation.yield(Task {
            do {
                let host = try #require(HostRequest.current)
                _ = try await host.database(bytes(#"{"op":"begin"}"#))
                _ = try await host.database(bytes(#"{"op":"commit","lease":7}"#))
            } catch {}
        })
        await gate.wait()
        return ok
    }
    let begin = try #require(await calls.next())
    await h.reply(begin, #"{"lease":7}"#)
    let commit = try #require(await calls.next())
    #expect(try HostFrame.decode(commit.bytes)["op"] == .string("commit"))
    await h.runtime.observeCommit(commit.id, transmission: .mayHaveStarted, responseComplete: false)
    await gate.open()
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    #expect(try HostFrame.decode(finish.bytes)["cancel"] == .bool(true))
    #expect(await h.runtime.snapshot(1)?.transaction == .commitUnknown)
    #expect(await h.runtime.snapshot(1)?.outcomeUnknown == true)
    await h.reply(finish)
    let response = try #require(await results.next())
    #expect(response.status == 500)
    #expect(response.body == bytes(#"{"error":"operation_failed"}"#))
    var tasks = children.stream.makeAsyncIterator()
    let child = try #require(await tasks.next())
    await child.value
}

@Test func hostFramesRejectDuplicateKeysAndMalformedEnvelopes() throws {
    for value in [#"{"lease":1,"lease":2}"#, #"{"lease":1,"le\u0061se":2}"#, #"{"rows":[{"id":1,"id":2}]}"#, "{}{}", "{\"x\":NaN}"] {
        #expect(throws: (any Error).self) { _ = try HostFrame.decode(bytes(value)) }
    }
    #expect(throws: (any Error).self) { _ = try HostFrame.decode(Data([123, 34, 120, 34, 58, 34, 255, 34, 125])) }
    for (operation, response) in [
        ("begin", #"{"lease":0}"#), ("begin", #"{"lease":9007199254740992}"#),
        ("begin", #"{"lease":1.0000000000000001}"#),
        ("query", #"{"rows":[],"error":"database_failed"}"#), ("query", #"{"rows":[1]}"#),
        ("query", #"{"rows":[],"extra":true}"#), ("commit", #"{"ok":true}"#),
        ("env", #"{"value":3}"#), ("log", #"{"error":"private diagnostics"}"#),
        ("query", #"{"error":"binding_unavailable"}"#), ("begin", #"{"error":"log_failed"}"#),
        ("exec", #"{"error":"binding_unavailable"}"#), ("rollback", #"{"error":"log_failed"}"#),
        ("env", #"{"error":"database_failed"}"#), ("env", #"{"error":"23505"}"#),
        ("env", #"{"error":"commit_unknown"}"#), ("env", #"{"error":"log_failed"}"#),
        ("log", #"{"error":"binding_unavailable"}"#), ("log", #"{"error":"23505"}"#),
        ("log", #"{"error":"commit_unknown"}"#), ("finish", #"{"error":"invalid_host_call"}"#)
    ] {
        #expect(throws: (any Error).self) { _ = try HostFrame.response(operation, bytes: bytes(response)) }
    }
    for number in [
        "9007199254740991.1", "-9007199254740991.1", "90071992547409911e-1",
        "9007199254740990.1", "1.0000000000000001", "-1.0000000000000001",
        "9007199254740991.0000000000000000000000000000000000000001",
        "1e-999", "-1e-999", "1e999999999999999999999", "1e-999999999999999999999"
    ] {
        #expect(throws: (any Error).self) {
            _ = try HostFrame.response("query", bytes: bytes("{\"rows\":[{\"value\":\(number)}]}"))
        }
        #expect(throws: (any Error).self) {
            _ = try HostFrame.request(.database, bytes: bytes("{\"op\":\"query\",\"sql\":\"SELECT $1\",\"params\":[\(number)]}"), rid: 1)
        }
    }
    for (number, expected) in [
        ("9007199254740991", HostValue.integer(9_007_199_254_740_991)),
        ("-9007199254740991", .integer(-9_007_199_254_740_991)),
        ("90071992547409910e-1", .integer(9_007_199_254_740_991)),
        ("0", .integer(0)), ("-0.0e-999", .integer(0)),
        ("1.5", .number(1.5)), ("0.1", .number(0.1)), ("0.000001", .number(0.000001)),
        ("8.5e15", .integer(8_500_000_000_000_000)),
        ("1e-300", .number(1e-300)), ("5e-324", .number(Double.leastNonzeroMagnitude))
    ] {
        #expect(try HostFrame.response("query", bytes: bytes("{\"rows\":[{\"value\":\(number)}]}"))["rows"] == .array([.object(["value": expected])]))
        let (request, _, _) = try HostFrame.request(.database, bytes: bytes("{\"op\":\"query\",\"sql\":\"SELECT $1\",\"params\":[\(number)]}"), rid: 1)
        #expect(try HostFrame.decode(request)["params"] == .array([expected]))
    }
    for (operation, code) in [
        ("query", "database_failed"), ("begin", "23505"), ("exec", "invalid_host_call"),
        ("commit", "commit_unknown"), ("rollback", "database_failed"),
        ("env", "binding_unavailable"), ("env", "invalid_host_call"),
        ("log", "log_failed"), ("log", "invalid_host_call")
    ] {
        #expect(try HostFrame.response(operation, bytes: bytes("{\"error\":\"\(code)\"}"))["error"] == .string(code))
    }
}

@Test func deadlineUsesTheSameRequestCancellationAndRetainedAuthorityCloses() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    let retained = AsyncStream<HostRequest>.makeStream()
    var aliases = retained.stream.makeAsyncIterator()
    try await h.runtime.start(1, rid: 70, deadlineNanoseconds: 20_000_000) {
        let host = try #require(HostRequest.current)
        retained.continuation.yield(host)
        do { _ = try await host.database(bytes(#"{"op":"query","sql":"slow","params":[]}"#)) }
        catch is CancellationError {}
        return ok
    }
    let query = try #require(await calls.next())
    let alias = try #require(await aliases.next())
    let finish = try #require(await calls.next())
    #expect(try HostFrame.decode(finish.bytes)["cancel"] == .bool(true))
    await h.reply(finish)
    #expect(await responses.next() == 1)
    await h.reply(query, #"{"rows":[]}"#)
    await #expect(throws: CancellationError.self) {
        _ = try await alias.database(bytes(#"{"op":"query","sql":"late","params":[]}"#))
    }
}

@Test func beginGuardRollbackAndSuccessfulCommitKeepFinality() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 11) {
        let host = try #require(HostRequest.current)
        async let first = host.database(bytes(#"{"op":"begin"}"#))
        while await h.runtime.snapshot(1)?.transaction == .idle { await Task.yield() }
        await #expect(throws: HostFailure.self) { _ = try await host.database(bytes(#"{"op":"begin"}"#)) }
        _ = try await first
        _ = try await host.database(bytes(#"{"op":"rollback","lease":3}"#))
        _ = try await host.database(bytes(#"{"op":"begin"}"#))
        _ = try await host.database(bytes(#"{"op":"commit","lease":4}"#))
        return ok
    }
    let begin = try #require(await calls.next())
    #expect(await h.runtime.snapshot(1)?.transaction == .beginning)
    await h.reply(begin, #"{"lease":3}"#)
    let rollback = try #require(await calls.next())
    #expect(await h.runtime.snapshot(1)?.transaction == .rollingBack(3))
    await h.reply(rollback)
    let second = try #require(await calls.next())
    await h.reply(second, #"{"lease":4}"#)
    let commit = try #require(await calls.next())
    await h.reply(commit)
    let finish = try #require(await calls.next())
    #expect(await h.runtime.snapshot(1)?.transaction == .committed)
    await h.runtime.cancel(1)
    #expect(await h.runtime.snapshot(1)?.transaction == .committed)
    #expect(await h.runtime.snapshot(1)?.outcomeUnknown == false)
    let cancelledFinish = try #require(await calls.next())
    await h.reply(finish)
    #expect(await h.runtime.snapshot(1)?.cleanupComplete == false)
    await h.reply(cancelledFinish)
    #expect(await responses.next() == 1)
    #expect(await results.next()?.status == 200)
}

@Test func invalidHostReplyStopsOnlyItsOwnerAndCleanupFailureStaysIncomplete() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    try await h.runtime.start(1, rid: 51) {
        let host = try #require(HostRequest.current)
        await #expect(throws: (any Error).self) { _ = try await host.database(bytes(#"{"op":"begin"}"#)) }
        return ok
    }
    let begin = try #require(await calls.next())
    await h.reply(begin, #"{"lease":0}"#)
    let finish = try #require(await calls.next())
    await h.reply(finish, "{}", success: false)
    #expect(await h.runtime.snapshot(1)?.phase == .stopping)
    #expect(await h.runtime.snapshot(1)?.cleanupComplete == false)
    try await h.runtime.start(2, rid: 52) { ok }
    let other = try #require(await calls.next())
    #expect(try HostFrame.decode(other.bytes)["rid"] == .integer(52))
    await h.reply(other)
    #expect(await responses.next() == 2)
    await h.reply(begin, #"{"lease":20}"#)
    #expect(await h.runtime.snapshot(1)?.transaction == .discarded)
}

@Test func retainedAliasCannotStartIOFromAnUncancelledTask() async throws {
    let calls = AsyncStream<HostCall>.makeStream()
    let aliases = AsyncStream<Context>.makeStream()
    let gate = UncooperativeGate()
    let acknowledgements = AsyncStream<Void>.makeStream()
    let responses = AsyncStream<Void>.makeStream()
    let runtime = HostRuntime(send: { calls.continuation.yield($0) }, settle: { _, _ in responses.continuation.yield(()) })
    let host = Task {
        for await call in calls.stream {
            let reply = call.channel == .database ? #"{"rows":[]}"# : "{}"
            await runtime.receive(call.id, succeeded: true, bytes: bytes(reply))
            if call.channel == .finish { acknowledgements.continuation.yield(()) }
        }
    }
    struct Empty: Codable, Sendable {}
    let application = Application(operations: [Operation("capture", input: Empty.self) { context, _ in
        aliases.continuation.yield(context)
        await gate.wait()
        return Empty()
    }])
    try await runtime.start(1, rid: 71) {
        await application.handle("capture", body: bytes("{}"), context: Context(request: .init(method: "POST", path: "/capture", headers: [:])))
    }
    var iterator = aliases.stream.makeAsyncIterator()
    let alias = try #require(await iterator.next())
    await runtime.cancel(1)
    var cleanup = acknowledgements.stream.makeAsyncIterator()
    _ = await cleanup.next()
    await #expect(throws: CancellationError.self) {
        _ = try await _DatabaseConnection(alias).query("forbidden", [])
    }
    await gate.open()
    var settled = responses.stream.makeAsyncIterator()
    _ = await settled.next()
    calls.continuation.finish()
    await host.value
}

@Test func cancellationBeforeTaskRegistrationSkipsTheHandler() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var responses = h.responses.makeAsyncIterator()
    try await h.runtime.start(1, rid: 82, cancelled: true) {
        Issue.record("A cancelled request must not enter the handler")
        return ok
    }
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    await h.reply(finish)
    #expect(await responses.next() == 1)
}

@Test func generatedDatabaseRejectsUnsafeColumnsAndValuesBeforeHostIO() async throws {
    struct Row: Decodable, Sendable { let id: String; let count: Int }
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 17) {
        var context = Context(request: .init(method: "POST", path: "/records", headers: [:]))
        context.databaseHost = HostRequest.current
        let repository = _Repository<Row>(_DatabaseConnection(context), table: "records", primaryKey: ["id"], columns: [
            _DatabaseColumn("id", kind: "id", nullable: false, optional: false),
            _DatabaseColumn("count", kind: "integer", nullable: false, optional: false)
        ])
        await #expect(throws: DatabaseError.self) {
            _ = try await repository.findMany(FindMany(where: Field<String>("records", "id; DROP TABLE records").eq("value")))
        }
        await #expect(throws: DatabaseError.self) {
            _ = try await repository.insert(["id": .string("value"), "count": .integer(2_147_483_648)])
        }
        await #expect(throws: DatabaseError.self) {
            _ = try await repository.update(["id": .string("value")], ["count": .null])
        }
        return ok
    }
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    await h.reply(finish)
    #expect(await results.next()?.status == 200)
}

private struct CountedRow: Decodable, Sendable { let id: String; let count: Int? }
private let countedColumns = [
    _DatabaseColumn("id", kind: "id", nullable: false, optional: false),
    _DatabaseColumn("count", kind: "integer", nullable: true, optional: true)
]
private let firstID = "00000000-0000-0000-0000-000000000001"
private let secondID = "00000000-0000-0000-0000-000000000002"

@Test func generatedRepositoryCountsExactlyAndInsertsRowsInOneStatement() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 23) {
        var context = Context(request: .init(method: "POST", path: "/records", headers: [:]))
        context.databaseHost = HostRequest.current
        let repository = _Repository<CountedRow>(_DatabaseConnection(context), table: "records", primaryKey: ["id"], columns: countedColumns)
        try await repository.insertMany([])
        await #expect(throws: DatabaseError.self) {
            try await repository.insertMany(Array(repeating: ["id": .string(firstID), "count": .integer(1)], count: 32_768))
        }
        await #expect(throws: DatabaseError.self) { try await repository.insertMany([["count": .integer(1)]]) }
        try await repository.insertMany([["id": .string(firstID)], ["id": .string(secondID), "count": .null]])
        #expect(try await repository.count(where: Field<Int>("records", "count").gt(1)) == 9_007_199_254_740_991)
        await #expect(throws: DatabaseError.self) { _ = try await repository.count() }
        await #expect(throws: DatabaseError.self) { _ = try await repository.findById(["id": .string(firstID)], lock: .share) }
        await #expect(throws: DatabaseError.self) { _ = try await repository.findMany(FindMany(lock: .share)) }
        return ok
    }
    let insert = try #require(await calls.next())
    #expect(try HostFrame.decode(insert.bytes) == ["rid": .integer(23), "op": .string("query"),
        "sql": .string(#"INSERT INTO "records" ("id", "count") VALUES ($1, DEFAULT), ($2, $3)"#),
        "params": .array([.string(firstID), .string(secondID), .null])])
    await h.reply(insert, #"{"rows":[]}"#)
    let count = try #require(await calls.next())
    #expect(try HostFrame.decode(count.bytes)["sql"] == .string(#"SELECT count(*)::text AS count FROM "records" WHERE "count" > $1"#))
    await h.reply(count, #"{"rows":[{"count":"9007199254740991"}]}"#)
    let inexact = try #require(await calls.next())
    await h.reply(inexact, #"{"rows":[{"count":"9007199254740992"}]}"#)
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    await h.reply(finish)
    #expect(await results.next()?.status == 200)
}

@Test func shareLockedReadsRequireAHostThatAdvertisesThemOnBegin() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 24) {
        var context = Context(request: .init(method: "POST", path: "/records", headers: [:]))
        context.databaseHost = HostRequest.current
        let connection = _DatabaseConnection(context)
        try await connection.transaction { transaction in
            let repository = _Repository<CountedRow>(transaction, table: "records", primaryKey: ["id"], columns: countedColumns)
            let row = try await repository.findById(["id": .string(firstID)], lock: .share)
            #expect(row == nil)
        }
        try await connection.transaction { transaction in
            let repository = _Repository<CountedRow>(transaction, table: "records", primaryKey: ["id"], columns: countedColumns)
            await #expect(throws: DatabaseError.self) { _ = try await repository.findMany(FindMany(lock: .share)) }
        }
        return ok
    }
    let begin = try #require(await calls.next())
    #expect(try HostFrame.decode(begin.bytes) == ["rid": .integer(24), "op": .string("begin"), "includeCapabilities": .bool(true)])
    await h.reply(begin, #"{"lease":5,"supportsShareLock":true}"#)
    let read = try #require(await calls.next())
    #expect(try HostFrame.decode(read.bytes)["sql"] == .string(#"SELECT "id", "count" FROM "records" WHERE "id" = $1 LIMIT 1 FOR SHARE"#))
    await h.reply(read, #"{"rows":[]}"#)
    await h.reply(try #require(await calls.next()))
    // A strict legacy host rejects the capability field; the original begin is sent once and grants no lock support.
    await h.reply(try #require(await calls.next()), #"{"error":"invalid_host_call"}"#)
    let legacy = try #require(await calls.next())
    #expect(try HostFrame.decode(legacy.bytes) == ["rid": .integer(24), "op": .string("begin")])
    await h.reply(legacy, #"{"lease":6}"#)
    let commit = try #require(await calls.next())
    #expect(try HostFrame.decode(commit.bytes) == ["rid": .integer(24), "op": .string("commit"), "lease": .integer(6)])
    await h.reply(commit)
    let finish = try #require(await calls.next())
    #expect(finish.channel == .finish)
    await h.reply(finish)
    #expect(await results.next()?.status == 200)
}

@Test func legacyBeginRejectsUnrequestedCapabilities() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 24) {
        var context = Context(request: .init(method: "POST", path: "/records", headers: [:]))
        context.databaseHost = HostRequest.current
        _ = try await _DatabaseConnection(context).transaction { _ in
            Issue.record("An invalid begin reply must not start transaction work")
        }
        return ok
    }
    await h.reply(try #require(await calls.next()), #"{"error":"invalid_host_call"}"#)
    let legacy = try #require(await calls.next())
    #expect(try HostFrame.decode(legacy.bytes) == ["rid": .integer(24), "op": .string("begin")])
    await h.reply(legacy, #"{"lease":6,"supportsShareLock":false}"#)
    let finish = try #require(await calls.next())
    try #require(finish.channel == .finish)
    #expect(try HostFrame.decode(finish.bytes)["cancel"] == .bool(true))
    await h.reply(finish)
    #expect(await results.next()?.status == 500)
}

@Test(arguments: [
    ("2026-10-14 00:00:00.123456+00", "2026-10-14T00:00:00.123456Z"),
    ("2026-10-14T09:00:00.12+09:00", "2026-10-14T00:00:00.120Z"),
    ("2024-03-01T00:30:00+01:00", "2024-02-29T23:30:00.000Z"),
    ("2024-12-31T23:30:00-01:00", "2025-01-01T00:30:00.000Z")
])
func generatedTimestampPreservesTextPrecision(_ value: String, _ expected: String) throws {
    let column = _DatabaseColumn("stamp", kind: "timestamp", nullable: false, optional: false)
    #expect(try column.normalized(.string(value)) == .string(expected))
}

@Test(arguments: ["infinity", "2023-02-29T00:00:00Z", "2024-01-01T24:00:00Z", "2024-01-01T00:00:00.1234567Z", "0001-01-01T00:00:00+01:00"])
func generatedTimestampRejectsInvalidCalendarValues(_ value: String) throws {
    let column = _DatabaseColumn("stamp", kind: "timestamp", nullable: false, optional: false)
    #expect(throws: DatabaseError.self) { try column.normalized(.string(value)) }
}

@Test func signupHookUsesOnlyItsBorrowedTransaction() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    let query = bytes(#"{"op":"exec","lease":7,"sql":"insert into records","params":[]}"#)
    try await h.runtime.start(1, rid: 20, access: .authHook(lease: 7)) {
        let host = try #require(HostRequest.current)
        for frame in [
            #"{"op":"begin"}"#,
            #"{"op":"commit","lease":7}"#,
            #"{"op":"rollback","lease":7}"#,
            #"{"op":"query","sql":"select id","params":[]}"#,
            #"{"op":"exec","lease":8,"sql":"select id","params":[]}"#,
        ] {
            await #expect(throws: HostFailure.self) {
                _ = try await host.database(bytes(frame))
            }
        }
        _ = try await host.database(query)
        return ok
    }
    let write = try #require(await calls.next())
    #expect(write.channel == .database)
    #expect(try HostFrame.decode(write.bytes)["lease"] == .integer(7))
    #expect(try HostFrame.decode(write.bytes)["rid"] == .integer(20))
    await h.reply(write, #"{"rows":[]}"#)
    #expect(await results.next()?.status == 200)

    try await h.runtime.start(2, rid: 21, access: .authHook(lease: nil)) {
        let host = try #require(HostRequest.current)
        await #expect(throws: HostFailure.self) {
            _ = try await host.database(query)
        }
        return ok
    }
    #expect(await results.next()?.status == 200)
}

@Test func signupHookDispatchKeepsTheDatabaseOnTheBorrowedLease() async throws {
    let h = Harness()
    var calls = h.calls.makeAsyncIterator()
    var results = h.results.makeAsyncIterator()
    let connection = AsyncStream<_DatabaseConnection>.makeStream()
    let options = ApplicationOptions(authHooks: AuthHooks(userCreating: { context, user in
        connection.continuation.yield(context._database)
        #expect(user.id == "member")
        #expect(user.email == "member@example.test")
        #expect(user.createdAt == "2026-11-20T00:00:00.000000Z")
        _ = try await context._database.query("insert into records", [])
        throw HostFailure.invalidFrame
    }))
    let metadata = bytes(#"{"version":1,"hook":"userCreating","user":{"id":"member","email":"member@example.test","createdAt":"2026-11-20T00:00:00.000000Z"}}"#)
    let frame = try AuthHookFrame(metadata)
    try await h.runtime.start(1, rid: 40, access: .authHook(lease: 9)) {
        await options.invokeHook(frame, lease: 9)
    }
    let write = try #require(await calls.next())
    #expect(try HostFrame.decode(write.bytes) == [
        "rid": .integer(40), "op": .string("exec"), "lease": .integer(9),
        "sql": .string("insert into records"), "params": .array([]),
    ])
    await h.reply(write, #"{"rows":[]}"#)
    #expect(await results.next()?.status == 500)
    var retained = connection.stream.makeAsyncIterator()
    let escaped = try #require(await retained.next())
    await #expect(throws: DatabaseError.self) {
        _ = try await escaped.query("select id", [])
    }
}

@Test(arguments: [
    #"{"version":1,"hook":"userCreating","user":{"id":"a","email":"a@example.test","createdAt":"invalid"}}"#,
    #"{"version":1,"hook":"userCreating","user":{"id":"a","email":"a@example.test","createdAt":"2026-11-20T00:00:00.000Z"},}"#,
])
func signupHookRejectsMalformedMetadata(_ payload: String) {
    #expect(throws: HostFailure.self) { _ = try AuthHookFrame(bytes(payload)) }
}

@Test func signupHookRejectsAnotherActiveRequestAndCancelsWithoutHostFinish() async throws {
    let h = Harness()
    let owner = AsyncStream<HostRequest>.makeStream()
    let paused = UncooperativeGate()
    var results = h.results.makeAsyncIterator()
    try await h.runtime.start(1, rid: 30, access: .authHook(lease: 7)) {
        owner.continuation.yield(try #require(HostRequest.current))
        await paused.wait()
        return ok
    }
    var requests = owner.stream.makeAsyncIterator()
    let captured = try #require(await requests.next())
    try await h.runtime.start(2, rid: 31, access: .authHook(lease: 8)) {
        await #expect(throws: HostFailure.self) {
            _ = try await captured.database(bytes(#"{"op":"exec","lease":7,"sql":"select id","params":[]}"#))
        }
        return ok
    }
    #expect(await results.next()?.status == 200)
    await h.runtime.cancel(1)
    #expect(await results.next()?.status == 500)
    await paused.open()
}

@Test func signupHookCannotUseAnActiveOperationHost() async throws {
    let h = Harness()
    let owner = AsyncStream<HostRequest>.makeStream()
    let paused = UncooperativeGate()
    var results = h.results.makeAsyncIterator()
    let transport = Task {
        for await call in h.calls {
            let response = switch call.channel {
            case .database: #"{"rows":[]}"#
            case .environment, .storage: #"{"value":null}"#
            default: "{}"
            }
            await h.reply(call, response)
        }
    }
    defer { transport.cancel() }
    try await h.runtime.start(1, rid: 30) {
        owner.continuation.yield(try #require(HostRequest.current))
        await paused.wait()
        return ok
    }
    var requests = owner.stream.makeAsyncIterator()
    let captured = try #require(await requests.next())
    try await h.runtime.start(2, rid: 31, access: .authHook(lease: 8)) {
        let error = await #expect(throws: HostFailure.self) {
            _ = try await captured.database(bytes(#"{"op":"query","sql":"insert into records","params":[]}"#))
        }
        #expect(error?.code == "invalid_host_call")
        await #expect(throws: HostFailure.self) {
            _ = try await captured.environment("REGION")
        }
        await #expect(throws: HostFailure.self) {
            _ = try await captured.storage(["op": .string("get"), "name": .string("files"), "key": .string("item")])
        }
        return ok
    }
    #expect(await results.next()?.status == 200)
    await paused.open()
    #expect(await results.next()?.status == 200)
}
