import XCTest
@testable import HeraldSDK

final class LiveActivityTokenTests: XCTestCase {
    private func liveActivityTokens(_ harness: CoreHarness) throws -> [[String: HeraldValue]] {
        try harness.transport.batchBodies()
            .flatMap { $0.objectValue?["events"]?.arrayValue ?? [] }
            .compactMap(\.objectValue)
            .filter { $0["type"] == "push_token" && $0["platform"] == "apns_live_activity" }
    }

    func testLiveActivityTokenWireFormat() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.setLiveActivityToken(hex: "0a1b2c")
        await core.drain()
        await core.flushNow()
        let event = try XCTUnwrap(liveActivityTokens(harness).first)
        XCTAssertEqual(
            Set(event.keys), ["id", "type", "timestamp", "platform", "token", "environment", "bundleId"],
            "a token starts no session (SDK audit IOS-2), so this first event has no sessionId")
        XCTAssertEqual(event["type"], "push_token")
        XCTAssertEqual(event["platform"], "apns_live_activity")
        XCTAssertEqual(event["token"], "0a1b2c")
        XCTAssertEqual(event["environment"], .string(PushEnvironment.current), "sandbox on a simulator or development build")
        XCTAssertEqual(event["bundleId"], "com.lumen.app")
    }

    func testNotSentWhileDisabledAndResentOnReEnable() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.setEnabled(false)
        await core.setLiveActivityToken(hex: "abcd")
        await core.drain()
        await core.flushNow()
        XCTAssertTrue(try liveActivityTokens(harness).isEmpty, "never sent while disabled")

        await core.setEnabled(true)
        await core.drain()
        await core.flushNow()
        XCTAssertEqual(try liveActivityTokens(harness).map { $0["token"] }, ["abcd"], "stored token re-sent on enable")
    }

    func testResentForANewUser() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.setLiveActivityToken(hex: "abcd")
        await core.identify(userId: "u1", traits: [:])
        await core.drain()
        await core.flushNow()
        XCTAssertEqual(try liveActivityTokens(harness).count, 2)
    }

    /// Audit 2026-12-23: iOS gives the token out once per launch, so wiping it lost Live Activities until the next one.
    func testResentWhenTurnedOnAgainAfterAWipe() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.setLiveActivityToken(hex: "abcd")
        await core.wipeData()
        let stored = await core.state.liveActivityToken
        XCTAssertNil(stored)
        await core.setEnabled(true)
        await core.drain()
        await core.flushNow()
        XCTAssertEqual(try liveActivityTokens(harness).last?["token"], "abcd")
    }
}
