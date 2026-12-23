import XCTest
@testable import HeraldSDK

/// SDK audit 2026-12-14 (iOS findings).
final class SDKAuditTests: XCTestCase {
    private func events(_ harness: CoreHarness) throws -> [[String: HeraldValue]] {
        try harness.transport.batchBodies().flatMap { $0.objectValue?["events"]?.arrayValue ?? [] }.compactMap(\.objectValue)
    }

    /// IOS-1: wipeData() while the batch waits for device info (a real suspension) must not upload it.
    func testWipeWhileTheBatchIsBuiltSendsNothing() async throws {
        let harness = CoreHarness()
        let deviceInfo = GatedDeviceInfo()
        let core = harness.makeCore(deviceInfo: deviceInfo)
        await core.track("private", properties: [:], schemaVersion: nil)
        let flush = await core.startFlush()
        for _ in 0..<2000 where !deviceInfo.entered { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(deviceInfo.entered)
        await core.wipeData()
        deviceInfo.release()
        await flush.value
        await core.drain()
        XCTAssertTrue(harness.transport.batchRequests.isEmpty)
    }

    /// IOS-1: the same window after setEnabled(false).
    func testDisableWhileTheBatchIsBuiltSendsNothing() async throws {
        let harness = CoreHarness()
        let deviceInfo = GatedDeviceInfo()
        let core = harness.makeCore(deviceInfo: deviceInfo)
        await core.track("private", properties: [:], schemaVersion: nil)
        let flush = await core.startFlush()
        for _ in 0..<2000 where !deviceInfo.entered { try await Task.sleep(nanoseconds: 1_000_000) }
        await core.setEnabled(false)
        deviceInfo.release()
        await flush.value
        await core.drain()
        XCTAssertTrue(harness.transport.batchRequests.isEmpty)
    }

    /// IOS-2: a background wake (push token, Live Activity token, push dismissal, geofence crossing) after the session
    /// timed out starts no session and no message sync.
    func testBackgroundNatureEventsStartNoSession() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.track("a", properties: [:], schemaVersion: nil)
        await core.drain()
        let syncs = harness.transport.messageRequests.count
        harness.clock.advance(3600)
        await core.endSessionForTesting()
        await core.setPushToken(hex: "abcd")
        await core.setLiveActivityToken(hex: "0a1b")
        await core.pushResponse(messageId: "m1", decisionId: "d1", action: "dismiss", buttonId: nil)
        await core.track("$geofence_enter", properties: ["geofence_id": "g1"], schemaVersion: nil)
        await core.drain()
        await core.flushNow()
        let late = try events(harness).drop { $0["type"] != "session_end" }.dropFirst()
        XCTAssertEqual(late.compactMap { $0["type"]?.stringValue }, ["push_token", "push_token", "interaction", "track"])
        XCTAssertTrue(late.allSatisfy { $0["sessionId"] == nil })
        XCTAssertEqual(harness.transport.messageRequests.count, syncs, "no message sync")
        let session = await core.state.session
        XCTAssertNil(session)
    }

    /// IOS-2: an ordinary call before didBecomeActive (identify in didFinishLaunching) still starts a session.
    func testOrdinaryActivityBeforeActivationStartsASession() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.identify(userId: "u1", traits: [:])
        let session = await core.state.session
        XCTAssertNotNil(session)
    }

    /// IOS-3: state.json exists but can't be read (before the first unlock): no new device, nothing persisted or sent.
    func testUnreadableStateKeepsTheLaunchQuiet() async throws {
        let harness = CoreHarness()
        let first = harness.makeCore()
        await first.drain()
        let deviceId = await first.state.deviceId
        let stateFile = harness.directory.appendingPathComponent("state.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: stateFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stateFile.path) }
        XCTAssertNil(try? Data(contentsOf: stateFile), "the test needs an unreadable file")

        var withLifecycle = harness
        withLifecycle.attributionToken = { "tok" }
        let core = withLifecycle.makeCore(lifecycle: true) { c in
            c.adivoKey = "ak"
            c.adivoURL = URL(string: "https://adivo.test")!
        }
        await core.start()
        await core.appDidBecomeActive()
        await core.track("event", properties: [:], schemaVersion: nil)
        await core.drain()
        await core.flushNow()
        XCTAssertTrue(harness.transport.batchRequests.isEmpty)
        XCTAssertTrue(harness.transport.messageRequests.isEmpty)
        XCTAssertTrue(harness.transport.attributionRequests.isEmpty)
        let confirmed = await withCheckedContinuation { done in Task { await core.confirmFlush { done.resume(returning: $0) } } }
        XCTAssertFalse(confirmed, "nothing was sent")
        await core.setEnabled(false)
        XCTAssertTrue(Storage(directory: harness.directory).isDisabledMarked, "the opt-out is kept")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stateFile.path)
        XCTAssertEqual(Storage(directory: harness.directory).loadState()?.deviceId, deviceId, "the stored state is untouched")
    }

    /// IOS-7: wipeData() deletes HeraldGeofence's file too.
    func testWipeDeletesGeofences() throws {
        let storage = Storage(directory: tempDirectory())
        let geofences = storage.directory.appendingPathComponent("geofences.json")
        try Data("{}".utf8).write(to: geofences)
        storage.wipe()
        XCTAssertFalse(FileManager.default.fileExists(atPath: geofences.path))
    }

    /// IOS-9: calls the server would reject are refused before they are queued.
    func testServerLimitsAreCheckedBeforeQueueing() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.identify(userId: "u1", traits: ["computed_ltv": 1])
        await core.setAttributes(["computed_x": 1])
        await core.trackPurchase(productId: "p", price: 2_000_000_000, currency: "USD", quantity: 1, properties: [:])
        await core.trackPurchase(productId: "p", price: 1, currency: "USD", quantity: 20_000, properties: [:])
        await core.trackPurchase(productId: "p", price: 1, currency: "ÉUR", quantity: 1, properties: [:])
        await core.trackPurchase(productId: "p", price: -25_000_000, currency: "vnd", quantity: 10_000, properties: [:])
        await core.drain()
        await core.flushNow()
        let sent = try events(harness)
        XCTAssertEqual(sent.compactMap { $0["type"]?.stringValue }, ["session_start", "purchase"])
        XCTAssertEqual(sent.last?["currency"], "VND")
    }

    /// Audit 2026-12-23: identify() while off was dropped, so turning the SDK on recorded the next events for the previous person.
    func testIdentifyWhileOffSwitchesThePerson() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.identify(userId: "a", traits: [:])
        await core.setEnabled(false)
        await core.identify(userId: "b", traits: [:])
        await core.setEnabled(true)
        await core.track("after", properties: [:], schemaVersion: nil)
        await core.drain()
        await core.flushNow()
        let last = try XCTUnwrap(harness.transport.batchBodies().last?.objectValue)
        XCTAssertEqual(last["userId"], "b")
    }

    /// IOS-15: a bad `rejected` index never traps.
    func testHugeRejectedIndexDoesNotTrap() {
        let body = Data(#"{"data":{"rejected":[{"index":1e19,"reason":"x"},{"index":1.5},{"index":2}]}}"#.utf8)
        XCTAssertEqual(Backoff.rejectedEvents(body).map(\.index), [-1, -1, 2])
    }

    /// SEC-7: every message link goes through one rule; a scheme-less link reaches only deepLinkHandler.
    func testMessageLinksRefuseLocalAndScriptSchemes() throws {
        for bad in ["file:///etc/hosts", "content://x/y", "javascript:alert(1)", "data:text/html,x", "about:blank", "blob:x"] {
            let url = try XCTUnwrap(URL(string: bad))
            XCTAssertTrue(Herald.isRefused(url), bad)
            XCTAssertFalse(Herald.opensOutside(url), bad)
        }
        let path = try XCTUnwrap(URL(string: "/plans/1"))
        XCTAssertFalse(Herald.isRefused(path), "the app's deepLinkHandler may route it")
        XCTAssertFalse(Herald.opensOutside(path), "the system never opens it")
        for good in ["https://example.com", "lumen://workout/1", "mailto:a@b.co"] {
            let url = try XCTUnwrap(URL(string: good))
            XCTAssertFalse(Herald.isRefused(url), good)
            XCTAssertTrue(Herald.opensOutside(url), good)
        }
    }
}
