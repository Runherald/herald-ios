import XCTest
@testable import HeraldSDK

final class HeraldFacadeTests: XCTestCase {
    /// Public calls made before and after configure reach the core in order and are sent.
    @MainActor
    func testCallsFlowThroughToTheNetworkInOrder() async throws {
        let transport = FakeTransport()
        // One sync at session start, one when the anonymous user is identified.
        transport.enqueueMessages(FakeResponse(status: 200, body: try fixtureData("messages")))
        transport.enqueueMessages(FakeResponse(status: 200, body: try fixtureData("messages")))
        let directory = tempDirectory()
        let herald = Herald()
        herald.track("before_configure")

        var configuration = HeraldConfiguration(appKey: "pk_live", endpoint: URL(string: "https://h.example.com")!)
        configuration.flushInterval = 3600
        herald.start(configuration, storage: { Storage(directory: directory) }, transport: transport, deviceInfo: FixtureDeviceInfo())
        #if canImport(UIKit)
        // UIKit's didBecomeActive, which a test bundle without an active app never posts (macOS sends it from start).
        herald.send { core in core.appDidBecomeActive() }
        #endif
        herald.identify(userId: "u_1", traits: ["plan": "free"])
        herald.track("workout_completed", properties: ["minutes": 5])
        herald.setEmail("maya@example.com")
        herald.flush()

        for _ in 0..<200 where transport.batchRequests.count < 2 || herald.contentCards.cards.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let bodies = try transport.batchBodies().compactMap(\.objectValue)
        XCTAssertEqual(bodies.map { $0["userId"] ?? .null }, [.null, "u_1"], "pre-login events go out as an anonymous batch")
        let types = bodies.map { $0["events"]?.arrayValue?.compactMap { $0.objectValue?["type"]?.stringValue } ?? [] }
        XCTAssertEqual(types, [["track", "session_start", "track", "track", "track"], ["identify", "track", "attributes"]])
        let names = bodies[0]["events"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertEqual(names, ["$app_installed", "before_configure", "$app_opened", "$app_foreground"], "lifecycle events are on by default")
        XCTAssertEqual(herald.contentCards.cards.map(\.id), ["msg_1", "msg_3", "msg_4"])

        var updates = herald.contentCards.updates.makeAsyncIterator()
        let first = await updates.next()
        XCTAssertEqual(first?.count, 3, "a new stream yields the current cards immediately")
    }

    /// `experience(_:)` is nil until the first sync, then returns the value and reports the view once per session.
    @MainActor
    func testExperienceReturnsTheSyncedValueAndReportsTheView() async throws {
        let transport = FakeTransport()
        transport.enqueueMessages(FakeResponse(status: 200, body: try fixtureData("messages-experiences")))
        let directory = tempDirectory()
        let herald = Herald()
        var configuration = HeraldConfiguration(appKey: "pk_live", endpoint: URL(string: "https://h.example.com")!)
        configuration.flushInterval = 3600
        configuration.trackLifecycleEvents = false
        XCTAssertNil(herald.experience("onboarding_flow"))
        herald.start(configuration, storage: { Storage(directory: directory) }, transport: transport, deviceInfo: FixtureDeviceInfo())
        for _ in 0..<200 where herald.experience("paywall_layout") == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(herald.experience("onboarding_flow")?["steps"], 1)
        XCTAssertNil(herald.experience("unknown"))
        herald.flush()
        for _ in 0..<200 where transport.batchRequests.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let events = try transport.batchBodies().compactMap(\.objectValue).flatMap { $0["events"]?.arrayValue ?? [] }
        let viewed = events.compactMap(\.objectValue).filter { $0["name"] == "experience_viewed" }.map { $0["properties"] }
        XCTAssertEqual(viewed, [["key": "paywall_layout", "variant": "A"], ["key": "onboarding_flow", "variant": "B"]])
    }
}
