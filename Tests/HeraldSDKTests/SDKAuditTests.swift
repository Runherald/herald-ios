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

    /// IOS-2: after the session times out in the background, a push token or geofence event starts no session and no sync.
    func testBackgroundActivityStartsNoSession() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.appDidBecomeActive()
        await core.drain()
        await core.appDidEnterBackground().value
        let syncs = harness.transport.messageRequests.count
        harness.clock.advance(3600)
        await core.setPushToken(hex: "abcd")
        await core.track("$geofence_enter", properties: [:], schemaVersion: nil)
        await core.drain()
        await core.flushNow()
        let sent = try events(harness)
        let late = sent.drop { $0["type"] != "session_end" }
        XCTAssertEqual(late.compactMap { $0["type"]?.stringValue }, ["session_end", "push_token", "track"])
        XCTAssertNil(late.last?["sessionId"])
        XCTAssertEqual(harness.transport.messageRequests.count, syncs, "no message sync for background activity")
        let session = await core.state.session
        XCTAssertNil(session)

        // Back in the foreground, the next activity starts a session as usual.
        await core.appDidBecomeActive()
        await core.drain()
        let started = await core.state.session
        XCTAssertNotNil(started)
    }

    /// IOS-2: an unexpired session continues in the background.
    func testBackgroundActivityContinuesAnUnexpiredSession() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore()
        await core.appDidBecomeActive()
        let id = await core.state.session?.id
        await core.appDidEnterBackground().value
        harness.clock.advance(60)
        await core.track("late", properties: [:], schemaVersion: nil)
        let session = await core.state.session?.id
        XCTAssertEqual(session, id)
    }

    /// Review of #379: a launch in the background (after a kill or a crash) records without starting a session; a
    /// foreground cold launch still starts one before didBecomeActive, whatever the last run left in `inBackground`.
    func testBackgroundLaunchStartsNoSession() async throws {
        let harness = CoreHarness()
        let first = harness.makeCore()
        await first.track("a", properties: [:], schemaVersion: nil)  // the last run ended in the foreground (a crash)
        await first.drain()
        harness.clock.advance(3600)
        let relaunched = harness.makeCore(launchedInBackground: true)
        await relaunched.track("$geofence_enter", properties: [:], schemaVersion: nil)
        await relaunched.drain()
        await relaunched.flushNow()
        XCTAssertEqual(try events(harness).compactMap { $0["type"]?.stringValue }, ["session_start", "track", "session_end", "track"])
        XCTAssertEqual(harness.transport.messageRequests.count, 1, "only the first launch's session synced")

        _ = await relaunched.appDidEnterBackground()  // persists inBackground
        harness.clock.advance(3600)
        let opened = harness.makeCore()  // opened from the icon
        await opened.identify(userId: "u1", traits: [:])
        let session = await opened.state.session
        XCTAssertNotNil(session, "a foreground cold launch starts a session before didBecomeActive")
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
        await core.trackPurchase(productId: "p", price: 2_000_000, currency: "USD", quantity: 1, properties: [:])
        await core.trackPurchase(productId: "p", price: 1, currency: "USD", quantity: 20_000, properties: [:])
        await core.trackPurchase(productId: "p", price: 1, currency: "ÉUR", quantity: 1, properties: [:])
        await core.trackPurchase(productId: "p", price: -1_000_000, currency: "usd", quantity: 10_000, properties: [:])
        await core.drain()
        await core.flushNow()
        let sent = try events(harness)
        XCTAssertEqual(sent.compactMap { $0["type"]?.stringValue }, ["session_start", "purchase"])
        XCTAssertEqual(sent.last?["currency"], "USD")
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
