import os
import XCTest
@testable import HeraldSDK

/// Answers message syncs only once `release()` is called; batches at once.
final class GatedTransport: HeraldTransport {
    private let open = OSAllocatedUnfairLock(initialState: false)
    private let waitingSyncs = OSAllocatedUnfairLock(initialState: 0)
    let messagesBody: Data

    init(messagesBody: Data) { self.messagesBody = messagesBody }

    var waiting: Int { waitingSyncs.withLock { $0 } }
    func release() { open.withLock { $0 = true } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var body = Data(#"{"data":{"accepted":1,"duplicates":0}}"#.utf8)
        if request.url?.path.hasSuffix("/sdk/messages") == true {
            waitingSyncs.withLock { $0 += 1 }
            while !open.withLock({ $0 }) { try await Task.sleep(nanoseconds: 1_000_000) }
            body = messagesBody
        }
        let headers = ["ETag": "\"v1\""]
        return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
    }
}

final class AuditK1Tests: XCTestCase {
    // Audit K1-02: wipeData() while an anonymous sync is in flight; the late answer must not write the old device's
    // messages and experiences back into the wiped state.
    func testWipeDuringAnonymousSyncKeepsNothing() async throws {
        let harness = CoreHarness()
        let transport = GatedTransport(messagesBody: try fixtureData("messages-experiences"))
        var configuration = HeraldConfiguration(appKey: "pk", endpoint: URL(string: "https://h.example.com")!)
        configuration.trackLifecycleEvents = false
        let clock = harness.clock
        let ids = harness.ids
        let core = HeraldCore(
            configuration: configuration, storage: Storage(directory: harness.directory), transport: transport,
            deviceInfo: FixtureDeviceInfo(), output: harness.output, now: { clock.now }, random: { 1 }, makeId: { ids.next() },
            bundleId: "com.lumen.app"
        )
        let sync = Task { await core.syncMessages() }
        for _ in 0..<2000 where transport.waiting == 0 { await Task.yield() }
        XCTAssertEqual(transport.waiting, 1)
        await core.wipeData()
        transport.release()
        await sync.value
        await core.drain()
        XCTAssertNil(Storage(directory: harness.directory).loadMessages())
        let experiences = await core.state.experiences
        XCTAssertTrue(experiences.isEmpty)
        let etag = await core.state.messagesETag
        XCTAssertNil(etag)
    }

    // Audit K1-05: a reset (sign-out) takes the previous person's message down, as on Android, and frees the slot.
    func testResetTakesTheMessageOnScreenDown() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.identify(userId: "u1", traits: [:])
        await core.appDidBecomeActive()
        await core.drain()
        harness.transport.enqueueMessages(FakeResponse(status: 200, body: try fixtureData("messages")))
        await core.syncMessages()
        await core.fire(.sessionStart)
        await core.drain()
        let showing = await core.showingId
        XCTAssertNotNil(showing)
        await core.reset()
        await core.drain()
        let after = await core.showingId
        XCTAssertNil(after)
        XCTAssertEqual(harness.output.dismissals, 1)
    }
}
