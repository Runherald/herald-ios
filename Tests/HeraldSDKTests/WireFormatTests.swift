import XCTest
@testable import HeraldSDK

final class WireFormatTests: XCTestCase {
    /// Drives the public-equivalent calls that produce batch-full.json and compares the encoded batch.
    func testFullBatchMatchesFixture() async throws {
        let harness = CoreHarness()
        Storage(directory: harness.directory).saveState(PersistedState(deviceId: "6c1f2a9e-3b4d-4e5f-8a7b-9c0d1e2f3a4b"))
        let core = harness.makeCore()
        let card = try XCTUnwrap(MessagesPayload.decode(fixtureData("messages")).contentCards.first)

        await core.identify(userId: "u_123", traits: ["plan": "free"])
        await core.track("workout_completed", properties: ["minutes": 32])
        await core.screen("Home", properties: [:])
        await core.trackPurchase(productId: "plus_annual", price: 59.99, currency: "USD", quantity: 1, properties: [:])
        await core.setAttributes([
            "favorite_workout": "strength", "workouts_30d": 14, "beta_tester": true,
            "goals": ["strength", "mobility"], "$email": "maya@example.com",
        ])
        await core.setSubscription(.push, .optedIn)
        let token = Data([0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6, 0x07, 0x18, 0x29, 0x3a, 0x4b, 0x5c, 0x6d, 0x7e, 0x8f, 0x90])
        await core.setPushToken(hex: PushToken.hex(token + token))
        await core.logCardClick(card)
        harness.clock.advance(412)
        await core.ensureSession()
        await core.endSessionForTesting()
        harness.clock.set(t0)
        await core.drain()
        await core.flushNow()

        let bodies = try harness.transport.batchBodies()
        XCTAssertEqual(bodies.count, 1)
        var actual = try XCTUnwrap(bodies.first?.objectValue)
        var expected = try XCTUnwrap(fixtureJSON("batch-full").objectValue)

        // The SDK defers the push opt-in until the token exists, so it numbers the token before the
        // subscription; the fixture numbers them the other way. Event ids are checked on their own and
        // the documents are compared without them.
        let withoutIds = { (events: [HeraldValue]) -> HeraldValue in
            .array(events.map { event in
                var object = event.objectValue ?? [:]
                object["id"] = nil
                return .object(object)
            })
        }
        // The fixture is an App Store build's batch; the environment comes from how the tests were built (sandbox on a simulator).
        expected["events"] = withoutIds(try XCTUnwrap(expected["events"]?.arrayValue).map { event in
            guard var object = event.objectValue, object["type"] == "push_token" else { return event }
            object["environment"] = .string(PushEnvironment.current)
            return .object(object)
        })

        var events = try XCTUnwrap(actual["events"]?.arrayValue)
        XCTAssertEqual(events.compactMap { $0.objectValue?["id"]?.stringValue }, (1...10).map { String(format: "0b8f3c2e-0000-4000-8000-%012d", $0) })
        // session_end is recorded when the session's last activity happened (412 s in), unlike the fixture's flat timestamps.
        var last = try XCTUnwrap(events.last?.objectValue)
        XCTAssertEqual(last["timestamp"], "2026-11-09T14:06:52.000Z")
        last["timestamp"] = "2026-11-09T14:00:00.000Z"
        events[events.count - 1] = .object(last)
        // The fixture's sessionId (1762696800000) is 2025-11-09 in epoch ms while its timestamps say 2026;
        // the SDK derives sessionId from the real start time, so align it before the exact comparison.
        XCTAssertEqual(events.first?.objectValue?["sessionId"], .string(String(Int64(t0.timeIntervalSince1970 * 1000))))
        events = events.map { event in
            guard var object = event.objectValue else { return event }
            object["sessionId"] = "1762696800000"
            return .object(object)
        }
        actual["events"] = withoutIds(events)
        XCTAssertEqual(shape(.object(actual)), shape(.object(expected)), "same keys and value types at every level")
        for key in expected.keys.sorted() {
            XCTAssertEqual(actual[key], expected[key], "batch.\(key)")
        }
        let request = try XCTUnwrap(harness.transport.batchRequests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-herald-app-key"), "pk_test")
        XCTAssertEqual(request.httpMethod, "POST")
    }

    func testMinimalModeOmitsTierTwoKeys() async throws {
        let harness = CoreHarness()
        let core = harness.makeCore { $0.deviceDataCollection = .minimal }
        await core.track("app_opened", properties: [:])
        await core.drain()
        await core.flushNow()

        let body = try XCTUnwrap(harness.transport.batchBodies().first?.objectValue)
        let context = try XCTUnwrap(body["context"]?.objectValue)
        let expectedKeys = try XCTUnwrap(fixtureJSON("batch-minimal").objectValue?["context"]?.objectValue?.keys)
        XCTAssertEqual(Set(context.keys), Set(expectedKeys))
        for key in ["locale", "language", "timezone", "device", "screen", "network", "push"] {
            XCTAssertNil(context[key], "\(key) must be absent in minimal mode")
        }
        XCTAssertEqual(body["userId"], .null)
    }

    func testStandardContextHasTierTwo() {
        let context = DeviceContext.build(
            DeviceInfo(
                appName: "A", appVersion: "1", appBuild: "1", appNamespace: "a", osName: "iOS", osVersion: "18.1",
                region: nil, manufacturer: "Apple", model: "m", deviceType: "phone", locale: "en-US",
                language: "en", timezone: "UTC", networkType: nil, pushAuthorization: nil
            ),
            collection: .standard
        ).objectValue ?? [:]
        XCTAssertEqual(Set(context.keys), ["app", "os", "device", "locale", "language", "timezone"])
    }

    func testDecodesMessagesSkippingMalformed() throws {
        let payload = try MessagesPayload.decode(fixtureData("messages"))
        XCTAssertEqual(payload.contentCards.map(\.id), ["msg_1", "msg_3", "msg_4"])
        XCTAssertEqual(payload.inAppMessages.map(\.id), ["msg_2", "msg_5", "msg_6"], "msg_bad (type hologram) is skipped")

        let card = payload.contentCards[0]
        XCTAssertEqual(card.type, .captionedImage)
        XCTAssertEqual(card.url, URL(string: "lumen://plus/strength"))
        XCTAssertEqual(card.extras, ["campaign": "upgrade"])
        XCTAssertTrue(card.pinned)
        XCTAssertEqual(card.decisionId, "dec_1")
        XCTAssertEqual(payload.contentCards[1].expiresAt, WireDate.parse("2099-12-01T00:00:00.000Z"))
        XCTAssertNil(payload.contentCards[2].title)

        let modal = payload.inAppMessages[0]
        XCTAssertEqual(modal.type, .modal)
        XCTAssertEqual(modal.priority, 10)
        XCTAssertEqual(modal.trigger, .event(name: "workout_completed", propertyFilters: [PropertyFilter(key: "minutes", op: .gt, value: 20)]))
        XCTAssertEqual(modal.content.buttons.map(\.action), [.deeplink(URL(string: "lumen://plus")!), .close])
        XCTAssertEqual(payload.inAppMessages[1].reEligibility, .afterHours(24))
        XCTAssertEqual(payload.inAppMessages[1].style.backgroundColor, "#101828")
        XCTAssertEqual(payload.inAppMessages[1].content.dismissAfterSeconds, 6)
        XCTAssertEqual(payload.inAppMessages[2].trigger, .pushOpen)
        XCTAssertNotNil(payload.inAppMessages[2].content.html)
    }

    func testMalformedItemsAndUnknownOperatorsAreSkipped() throws {
        let json = #"""
        {"data":{"contentCards":[{"id":"a","type":"classic"},{"type":"classic"},{"id":"c","type":"poster"},42],
        "inAppMessages":[{"id":"m1","type":"modal","trigger":{"type":"event","event":"x","propertyFilters":[{"key":"k","op":"regex","value":1}]}},
        {"id":"m2","type":"slideup","trigger":{"type":"geofence"}},
        {"id":"m3","type":"html","trigger":{"type":"session_start"},"content":{}},
        {"id":"m4","type":"full","trigger":{"type":"session_start"}}]}}
        """#
        let payload = try MessagesPayload.decode(Data(json.utf8))
        XCTAssertEqual(payload.contentCards.map(\.id), ["a"])
        XCTAssertEqual(payload.inAppMessages.map(\.id), ["m4"])
        XCTAssertEqual(payload.inAppMessages[0].reEligibility, .once)
    }

    func testEmptyMessagesFixture() throws {
        let payload = try MessagesPayload.decode(fixtureData("messages-empty"))
        XCTAssertTrue(payload.contentCards.isEmpty)
        XCTAssertTrue(payload.inAppMessages.isEmpty)
    }

    func testPushTokenHexAndProfileParsing() {
        XCTAssertEqual(PushToken.hex(Data([0x00, 0xAB, 0x0F, 0xFF])), "00ab0fff")
        let profile = "junk<plist><dict><key>aps-environment</key>\n\t<string>development</string></dict>"
        XCTAssertEqual(PushEnvironment.apsEnvironment(inProfile: profile), "development")
        XCTAssertNil(PushEnvironment.apsEnvironment(inProfile: "<plist></plist>"))
    }

    func testHeraldPushPayload() {
        XCTAssertNil(HeraldPushPayload(userInfo: ["aps": ["alert": "hi"]]))
        let payload = HeraldPushPayload(userInfo: ["nexus_decision_id": "dec_9", "deeplink": "lumen://x"])
        XCTAssertEqual(payload?.decisionId, "dec_9")
        XCTAssertEqual(payload?.deeplink, URL(string: "lumen://x"))
        XCTAssertEqual(payload?.interactionId, "dec_9")
    }

    func testHeraldPushPayloadOptionalKeys() throws {
        let actions = #"[{"id":"a1","title":"Open","deeplink":"lumen://a"},{"id":"a2","title":"Later"},{"title":"no id"},{"id":"a3","title":"C"},{"id":"a4","title":"D"}]"#
        let payload = try XCTUnwrap(HeraldPushPayload(userInfo: ["herald_message_id": "msg_7", "herald_actions": actions, "deeplink": "lumen://push"]))
        XCTAssertNil(payload.decisionId)
        XCTAssertEqual(payload.interactionId, "msg_7")
        XCTAssertEqual(payload.actions.map(\.id), ["a1", "a2", "a3"], "malformed skipped, max 3")
        XCTAssertEqual(payload.deeplink(forAction: "a1"), URL(string: "lumen://a"))
        XCTAssertEqual(payload.deeplink(forAction: "a2"), URL(string: "lumen://push"), "falls back to the push deep link")
        XCTAssertEqual(payload.deeplink(forAction: nil), URL(string: "lumen://push"))
        // A native array (not a JSON string) is accepted too.
        let native = HeraldPushPayload(userInfo: ["nexus_decision_id": "d", "herald_actions": [["id": "x", "title": "X"]]])
        XCTAssertEqual(native?.actions.map(\.id), ["x"])
        XCTAssertEqual(HeraldPushPayload(userInfo: ["nexus_decision_id": "d", "herald_actions": "not json"])?.actions, [])
    }

    func testStoryPageActionsOpenThePagesLink() throws {
        let story = #"[{"image_url":"https://x.co/1.jpg","title":"A","subtitle":"a","deeplink":"lumen://one"},{"image_url":"https://x.co/2.jpg","title":"B","subtitle":"b"}]"#
        let payload = try XCTUnwrap(HeraldPushPayload(userInfo: ["herald_message_id": "m", "herald_story": story, "deeplink": "lumen://push"]))
        XCTAssertEqual(payload.deeplink(forAction: "herald_story_page_0"), URL(string: "lumen://one"))
        XCTAssertNil(payload.deeplink(forAction: "herald_story_page_1"), "a page without a link opens just the app")
        XCTAssertEqual(payload.deeplink(forAction: "herald_story_page_9"), URL(string: "lumen://push"))
        XCTAssertEqual(payload.deeplink(forAction: nil), URL(string: "lumen://push"))
        // Invalid pages are dropped before indexing, as the content extension does: displayed page 1 is raw page 2.
        let gappy = #"[{"image_url":"https://x.co/1.jpg","title":"A","subtitle":"a","deeplink":"lumen://one"},{"image_url":"http://x.co/2.jpg","title":"B","subtitle":"b","deeplink":"lumen://two"},{"image_url":"https://x.co/3.jpg","title":"C","subtitle":"c","deeplink":"lumen://three"}]"#
        let drift = try XCTUnwrap(HeraldPushPayload(userInfo: ["herald_message_id": "m", "herald_story": gappy]))
        XCTAssertEqual(drift.deeplink(forAction: "herald_story_page_1"), URL(string: "lumen://three"))
    }

    func testAttributeValidation() {
        XCTAssertNil(Validation.attributes("a", [
            "ok": "x", "n": 1, "list": ["a", "b"], "none": nil, "$custom": "x",
            "$email": "maya@example.com", "$phone": "+15551234567",
        ]))
        XCTAssertNil(Validation.attributes("a", ["$email": nil, "$phone": nil]), "null is allowed; the server skips it")
        XCTAssertNotNil(Validation.attributes("a", ["nested": ["a": 1]]))
        XCTAssertNotNil(Validation.attributes("a", ["mixed": ["a", 1]]))
        XCTAssertNotNil(Validation.attributes("a", ["": "empty"]))
        XCTAssertNotNil(Validation.attributes("a", ["n": .number(.nan)]))
        XCTAssertNotNil(Validation.attributes("a", ["$email": "not-an-email"]))
        XCTAssertNotNil(Validation.attributes("a", ["$email": "a..b@example.com"]), "Zod rejects consecutive dots")
        XCTAssertNotNil(Validation.attributes("a", ["$phone": "5551234567"]))
        XCTAssertNotNil(Validation.attributes("a", [String(repeating: "k", count: 256): 1]))
    }

    func testLengthsCountUTF16LikeTheServer() {
        let emoji = String(repeating: "\u{1F600}", count: 128)  // 128 characters, 256 UTF-16 units
        XCTAssertEqual(emoji.count, 128)
        XCTAssertNotNil(Validation.length("name", emoji, max: 255))
        XCTAssertNil(Validation.length("name", String(repeating: "\u{1F600}", count: 127), max: 255))
        XCTAssertEqual(Validation.truncated(emoji, 5).utf16.count, 4, "never splits a surrogate pair")
    }

    func testContextIsTruncatedToServerLimits() {
        var info = DeviceInfo(
            appName: String(repeating: "n", count: 300), appVersion: String(repeating: "v", count: 70), appBuild: "1",
            appNamespace: "a", osName: "iOS", osVersion: "18", region: "TOOLONGREGION", manufacturer: "Apple",
            model: String(repeating: "m", count: 200), deviceType: "phone"
        )
        info.timezone = String(repeating: "t", count: 80)
        let context = DeviceContext.build(info, collection: .standard).objectValue ?? [:]
        XCTAssertEqual(context["app"]?.objectValue?["name"]?.stringValue?.count, 255)
        XCTAssertEqual(context["app"]?.objectValue?["version"]?.stringValue?.count, 64)
        XCTAssertEqual(context["region"]?.stringValue?.count, 8)
        XCTAssertEqual(context["device"]?.objectValue?["model"]?.stringValue?.count, 128)
        XCTAssertEqual(context["timezone"]?.stringValue?.count, 64)
    }

    func testDistributionMapping() {
        XCTAssertEqual(AppDistribution.map(pushEnvironment: "sandbox", storeEnvironment: nil), "development")
        XCTAssertEqual(AppDistribution.map(pushEnvironment: "sandbox", storeEnvironment: "production"), "development")
        XCTAssertEqual(AppDistribution.map(pushEnvironment: "production", storeEnvironment: "xcode"), "development")
        XCTAssertEqual(AppDistribution.map(pushEnvironment: "production", storeEnvironment: "sandbox"), "testflight")
        XCTAssertEqual(AppDistribution.map(pushEnvironment: "production", storeEnvironment: "production"), "appstore")
        XCTAssertNil(AppDistribution.map(pushEnvironment: "production", storeEnvironment: nil))
    }

    func testDistributionIsSentInEveryModeOnlyWhenKnown() {
        var info = DeviceInfo(
            appName: "A", appVersion: "1", appBuild: "1", appNamespace: "a", osName: "iOS", osVersion: "18",
            manufacturer: "Apple", model: "iPhone15,2", deviceType: "phone"
        )
        XCTAssertNil(DeviceContext.build(info, collection: .minimal).objectValue?["app"]?.objectValue?["distribution"])
        info.distribution = "testflight"
        for mode in [DeviceDataCollection.minimal, .standard] {
            let app = DeviceContext.build(info, collection: mode).objectValue?["app"]?.objectValue
            XCTAssertEqual(app?["distribution"]?.stringValue, "testflight")
            XCTAssertEqual(app?["name"]?.stringValue, "A")
        }
    }

    func testPushTokensMoveAheadOfPushSubscriptions() {
        func e(_ id: String, _ fields: [String: HeraldValue]) -> QueuedEvent {
            var event = fields
            event["id"] = .string(id)
            return QueuedEvent(userId: nil, event: event)
        }
        let batch = [
            e("1", ["type": "track"]),
            e("2", ["type": "subscription", "channel": "email"]),
            e("3", ["type": "subscription", "channel": "push"]),
            e("4", ["type": "track"]),
            e("5", ["type": "push_token"]),
        ]
        XCTAssertEqual(HeraldCore.pushTokensFirst(batch).map(\.id), ["1", "2", "5", "3", "4"])
        let ordered = [e("1", ["type": "push_token"]), e("2", ["type": "subscription", "channel": "push"])]
        XCTAssertEqual(HeraldCore.pushTokensFirst(ordered).map(\.id), ["1", "2"])
    }

    func testValueEncodingKeepsIntegers() throws {
        let data = try JSONEncoder().encode(["a": HeraldValue.number(32), "b": .number(59.99), "c": .bool(true)])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"a\":32"))
        XCTAssertTrue(text.contains("59.99"))
        XCTAssertEqual(try JSONDecoder().decode(HeraldValue.self, from: Data("[1,true]".utf8)), [1, true])
    }
}
