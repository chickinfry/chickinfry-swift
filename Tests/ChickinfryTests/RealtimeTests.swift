import Foundation
import XCTest
@_spi(Generated) @testable import Chickinfry

private struct TicketTransport: Transport {
    func invoke<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String, input: Input, as outputType: Output.Type
    ) async throws -> Output {
        let ticket = #"{"endpoint":"wss://10000000-0000-4000-8000-000000000001.chickinfry.app/realtime","#
            + #""ticket":"20000000-0000-4000-8000-000000000002","channel":"orders"}"#
        return try JSONDecoder().decode(Output.self, from: Data(ticket.utf8))
    }
}

private actor Connects {
    private(set) var count = 0
    private(set) var grants = 0
    private var sent: [[String: String]] = []
    func connected() { count += 1 }
    func nextChannel() -> String {
        grants += 1
        return grants == 1 ? "orders" : "other"
    }
    func record(_ text: String) {
        sent.append((try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]) ?? [:])
    }
    func confirmation() -> String? { sent.last { $0["type"] == "confirm" }?["confirmation"] }
}

final class RealtimeTests: XCTestCase {
    func testTicketIsRestrictedToCanonicalProjectAddress() throws {
        let base = "wss://10000000-0000-4000-8000-000000000001.chickinfry.app/realtime"
        XCTAssertEqual(try realtimeEndpoint(base), base)
        for invalid in [base + "?ticket=other", base.replacingOccurrences(of: "wss:", with: "ws:"), "ws://127.0.0.1/realtime"] {
            XCTAssertThrowsError(try realtimeEndpoint(invalid))
        }
    }

    /// Backoff resets only after the current connection's matching confirmed ready, not after
    /// the subscribe write or an unconfirmed or mismatched ready.
    func testReconnectBackoffResetsOnlyAfterConfirmedReady() async throws {
        func connections(confirm: Bool) async throws -> Int {
            let log = Connects()
            let transport = TicketTransport()
            let state = SubscriptionState(
                transport: transport, options: .init(), probe: nil,
                open: { try await transport.invoke("orders.follow", input: "input", as: RealtimeGrant.self) }
            ) { _, opened, received in
                await log.connected()
                let socket = RealtimeSocket(send: { await log.record($0) }, close: {})
                guard await opened(socket) else { return }
                func ready(_ nonce: String?) -> String {
                    let frame = ["type": "ready", "channel": "orders", "cursor": "", "confirmation": nonce]
                    return String(decoding: try! JSONSerialization.data(withJSONObject: frame.compactMapValues { $0 }), as: UTF8.self)
                }
                _ = await received(ready(nil))
                let nonce = confirm ? await log.confirmation() : UUID().uuidString.lowercased()
                _ = await received(ready(nonce))
            }
            let start = Task { try await state.start() }
            try await Task.sleep(nanoseconds: 2_300_000_000)
            await state.stop()
            _ = await start.result
            return await log.count
        }
        async let confirmed = connections(confirm: true)
        async let unconfirmed = connections(confirm: false)
        // Confirmed cycles wait 500 ms each (connects at 0, 0.5, 1.0, 1.5, 2.0 s); an unconfirmed loop
        // doubles (0, 0.5, 1.5, 3.5 s). The old reset after the subscribe write reached 4+ by 1.5 s.
        let (good, bad) = try await (confirmed, unconfirmed)
        XCTAssertGreaterThanOrEqual(good, 4)
        XCTAssertLessThanOrEqual(bad, 3)
    }

    func testReconnectStopsBeforeOpeningADifferentChannel() async throws {
        let log = Connects()
        let state = SubscriptionState(
            transport: TicketTransport(), options: .init(), probe: nil,
            open: {
                let channel = await log.nextChannel()
                let data = Data(#"{"endpoint":"wss://10000000-0000-4000-8000-000000000001.chickinfry.app/realtime","ticket":"20000000-0000-4000-8000-000000000002","channel":"\#(channel)"}"#.utf8)
                return try JSONDecoder().decode(RealtimeGrant.self, from: data)
            }
        ) { _, _, _ in
            await log.connected()
        }
        do {
            try await state.start()
            XCTFail("The changed channel must terminate the subscription.")
        } catch let error as ClientError {
            XCTAssertEqual(error.code, "data_loss")
        }
        let connections = await log.count
        let grants = await log.grants
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(grants, 2)
    }
}
