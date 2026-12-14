import os
import XCTest
@testable import HeraldSDK

/// Counts AdServices token fetches and hands out a fixed token (nil: none).
private final class TokenSource: Sendable {
    private let state: OSAllocatedUnfairLock<(calls: Int, token: String?)>
    init(_ token: String? = "eyJ0ZXN0IjoiYWRzZXJ2aWNlcy10b2tlbiJ9") { state = OSAllocatedUnfairLock(initialState: (0, token)) }
    var calls: Int { state.withLock { $0.calls } }
    func set(_ token: String?) { state.withLock { $0.token = token } }
    @Sendable func fetch() async -> String? { state.withLock { s in s.calls += 1; return s.token } }
}

/// Install attribution to Adivo (`adivoKey` + `adivoURL`). Same cases as Android `AttributionTest`.
final class AttributionTests: XCTestCase {
    private let source = TokenSource()
    private var harness = CoreHarness()

    override func setUp() {
        harness.attributionToken = source.fetch
    }

    private func configured(_ c: inout HeraldConfiguration) {
        c.adivoKey = "ak_pub_test"
        c.adivoURL = URL(string: "https://adivo.test/")!
    }

    /// One launch: a new core on the same storage, started and drained.
    @discardableResult
    private func launch(_ configure: (inout HeraldConfiguration) -> Void = { _ in }) async -> HeraldCore {
        let core = harness.makeCore { c in
            configured(&c)
            configure(&c)
        }
        await core.start()
        await core.drain()
        return core
    }

    private func body(_ i: Int) throws -> [String: HeraldValue] {
        try XCTUnwrap(JSONDecoder().decode(HeraldValue.self, from: XCTUnwrap(harness.transport.attributionRequests[i].httpBody)).objectValue)
    }

    func testNotConfiguredSendsNothingAndNeverCallsAdServices() async throws {
        let core = harness.makeCore()
        await core.start()
        await core.identify(userId: "u1", traits: [:])
        await core.drain()
        await launch { $0.adivoURL = nil }  // a key without a URL
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        XCTAssertEqual(source.calls, 0)
    }

    func testBodyMatchesTheSharedFixture() async throws {
        let core = await launch()
        let request = try XCTUnwrap(harness.transport.attributionRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://adivo.test/v1/attribution")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer ak_pub_test")
        var expected = try XCTUnwrap(fixtureJSON("attribution").objectValue?["ios"]?.objectValue)
        expected["deviceId"] = await .string(core.state.deviceId)
        XCTAssertEqual(try body(0), expected)
    }

    func testConsentDefaultsToFalseAndFollowsATTUnlessWithheld() async throws {
        await launch()
        XCTAssertEqual(try body(0)["trackingConsent"], .bool(false))

        harness = CoreHarness()
        harness.attributionToken = source.fetch
        harness.trackingAuthorized = { true }
        await launch()
        XCTAssertEqual(try body(0)["trackingConsent"], .bool(true))

        harness = CoreHarness()
        harness.attributionToken = source.fetch
        harness.trackingAuthorized = { true }
        let withheld = harness.makeCore(configured)
        await withheld.setAdTrackingConsent(false)
        await withheld.start()
        await withheld.drain()
        XCTAssertEqual(try body(0)["trackingConsent"], .bool(false))
    }

    func testSentOncePerInstallWithAFreshTokenEachAttempt() async throws {
        await launch()
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 1)
        XCTAssertNil(try body(0)["userId"])
        XCTAssertEqual(source.calls, 1)
    }

    func testNoTokenMeansNoRequest() async throws {
        source.set(nil)
        await launch()
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        source.set("tok")
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 1)
    }

    func testClientErrorGivesUp() async throws {
        harness.transport.enqueueAttribution(.success(FakeResponse(status: 400)))
        await launch()
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 1)
    }

    func testRateLimitServerErrorAndNetworkRetryNextLaunchForSevenDays() async throws {
        harness.transport.enqueueAttribution(.success(FakeResponse(status: 429)))
        harness.transport.enqueueAttribution(.success(FakeResponse(status: 502)))
        harness.transport.enqueueAttribution(.failure(URLError(.notConnectedToInternet)))
        await launch()
        harness.clock.advance(86_400)
        await launch()
        harness.clock.advance(86_400)
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 3)
        XCTAssertEqual(source.calls, 3, "a fresh token each attempt")
        harness.clock.advance(5 * 86_400 + 1)  // over 7 days since the first request
        await launch()
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 3)
    }

    func testIdentifyResendsOnceWithTheUserId() async throws {
        let core = await launch()
        await core.identify(userId: "u1", traits: [:])
        await core.drain()
        await core.identify(userId: "u1", traits: [:])
        await core.identify(userId: "u2", traits: [:])
        await core.drain()
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 2)
        XCTAssertEqual(try body(1)["userId"], "u1")
        XCTAssertEqual(try body(1)["deviceId"], try body(0)["deviceId"])
        XCTAssertEqual(source.calls, 2, "the re-send fetches a fresh token")
    }

    func testNoResendWhenTheSentRequestHadTheUser() async throws {
        let core = harness.makeCore(configured)
        await core.identify(userId: "u1", traits: [:])
        await core.start()
        await core.drain()
        await core.identify(userId: "u1", traits: [:])
        await core.drain()
        XCTAssertEqual(harness.transport.attributionRequests.count, 1)
        XCTAssertEqual(try body(0)["userId"], "u1")
    }

    func testFailedResendRetriesAtTheNextLaunch() async throws {
        let core = await launch()
        harness.transport.enqueueAttribution(.success(FakeResponse(status: 500)))
        await core.identify(userId: "u1", traits: [:])
        await core.drain()
        await launch()
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 3)
        XCTAssertEqual(try body(2)["userId"], "u1")
    }

    /// SDK audit 2026-12-14 IOS-4: an install whose state predates attribution (an upgrade) is not a new install.
    func testExistingInstallFromBeforeAttributionNeverSends() async throws {
        // State an earlier SDK wrote: no attribution fields at all.
        Storage(directory: harness.directory).saveState(PersistedState(deviceId: "old-device"))
        await launch()
        await launch()
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        XCTAssertEqual(source.calls, 0)
    }

    /// Review of #379: a fresh install that is off at its first launch (consent not given yet) is still attributed.
    func testFreshInstallDisabledAtFirstLaunchIsAttributedLater() async throws {
        let first = harness.makeCore(configured)
        await first.setEnabled(false)  // the consent pattern: off until the person agrees
        await first.start()
        await first.drain()
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        let second = harness.makeCore(configured)
        await second.setEnabled(true)
        await second.drain()
        XCTAssertEqual(harness.transport.attributionRequests.count, 1)
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 1)
    }

    /// Review of #379: wipeData() while the AdServices token is fetched sends nothing and keeps the install given up.
    func testWipeDuringTheTokenFetchSendsNothing() async throws {
        let gate = OSAllocatedUnfairLock(initialState: (entered: false, open: false))
        harness.attributionToken = {
            gate.withLock { $0.entered = true }
            while !gate.withLock({ $0.open }) { try? await Task.sleep(nanoseconds: 1_000_000) }
            return "tok"
        }
        let core = harness.makeCore(configured)
        await core.start()
        for _ in 0..<2000 where !gate.withLock({ $0.entered }) { try await Task.sleep(nanoseconds: 1_000_000) }
        await core.wipeData()
        await core.setEnabled(true)
        gate.withLock { $0.open = true }
        await core.drain()
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        let status = await core.state.attributionStatus
        XCTAssertEqual(status, HeraldCore.attributionGaveUp)
    }

    /// SDK audit 2026-12-14 IOS-4: wipeData() then setEnabled(true) is the same install: no second attribution.
    func testWipeDataNeverAttributesAgain() async throws {
        let core = await launch()
        await core.wipeData()
        await core.setEnabled(true)
        await core.identify(userId: "u1", traits: [:])
        await core.drain()
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 1)
    }

    /// SDK audit 2026-12-14 IOS-4: consent that turns true after a request without it re-sends once.
    func testConsentTurningTrueResendsOnce() async throws {
        let authorized = OSAllocatedUnfairLock(initialState: false)
        harness.trackingAuthorized = { authorized.withLock { $0 } }
        let core = await launch()
        XCTAssertEqual(try body(0)["trackingConsent"], .bool(false))
        authorized.withLock { $0 = true }  // the person allowed tracking in the ATT prompt
        await core.setAdTrackingConsent(true)
        await core.drain()
        await core.setAdTrackingConsent(true)
        await core.drain()
        await launch()
        XCTAssertEqual(harness.transport.attributionRequests.count, 2)
        XCTAssertEqual(try body(1)["trackingConsent"], .bool(true))
        XCTAssertEqual(try body(1)["deviceId"], try body(0)["deviceId"])
    }

    /// SDK audit 2026-12-14 SEC-10: the bearer key and device id never go over cleartext http.
    func testHttpAdivoURLSendsNothing() async throws {
        await launch { $0.adivoURL = URL(string: "http://adivo.test/")! }
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        XCTAssertEqual(source.calls, 0)
    }

    func testDisabledSdkSendsNothing() async throws {
        let core = harness.makeCore(configured)
        await core.setEnabled(false)
        await core.start()
        await core.drain()
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        XCTAssertEqual(source.calls, 0)
    }
}
