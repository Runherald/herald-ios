import XCTest
@testable import HeraldSDK

final class PreferencesTests: XCTestCase {
    private func started(_ transport: FakeTransport) -> Herald {
        let herald = Herald()
        var configuration = HeraldConfiguration(appKey: "pk_live", endpoint: URL(string: "https://h.example.com")!)
        configuration.flushInterval = 3600
        let directory = tempDirectory()
        herald.start(configuration, storage: { Storage(directory: directory) }, transport: transport, deviceInfo: FixtureDeviceInfo())
        return herald
    }

    func testNeedsAUser() async {
        let herald = started(FakeTransport())
        do {
            _ = try await herald.getPreferences()
            XCTFail("expected notIdentified")
        } catch {
            XCTAssertEqual(error as? HeraldPreferencesError, .notIdentified)
        }
    }

    /// SDK audit 2026-12-14 IOS-8: before configure the call waited forever in the call buffer.
    func testBeforeConfigureThrowsNotConfigured() async {
        do {
            _ = try await Herald().getPreferences()
            XCTFail("expected notConfigured")
        } catch {
            XCTAssertEqual(error as? HeraldPreferencesError, .notConfigured)
        }
    }

    /// SDK audit 2026-12-14 IOS-8: a malformed answer surfaced a raw DecodingError.
    func testUnreadableAnswerThrowsInvalid() async {
        let transport = FakeTransport()
        transport.enqueuePreferences(FakeResponse(status: 200, body: Data(#"{"data":{}}"#.utf8)))
        let herald = started(transport)
        herald.identify(userId: "u_1")
        do {
            _ = try await herald.getPreferences()
            XCTFail("expected invalid")
        } catch {
            XCTAssertEqual(error as? HeraldPreferencesError, .invalid)
        }
    }

    func testGetsAndSetsTheSignedInPersonsPreferences() async throws {
        let transport = FakeTransport()
        let body = #"{"data":{"categories":[{"key":"promotions","name":"Deals","description":null}],"channels":["push","email"],"optOuts":[{"category":"promotions","channel":"*"}]}}"#
        transport.enqueuePreferences(FakeResponse(status: 200, body: Data(body.utf8)))
        let herald = started(transport)
        herald.identify(userId: "u_1")

        let prefs = try await herald.getPreferences()
        XCTAssertEqual(prefs.categories.map(\.name), ["Deals"])
        XCTAssertEqual(prefs.channels, ["push", "email"])
        XCTAssertFalse(prefs.isEnabled(category: "promotions", channel: "push"))
        XCTAssertTrue(prefs.isEnabled(category: "engagement", channel: "push"))
        let get = try XCTUnwrap(transport.preferenceRequests.first)
        XCTAssertEqual(get.httpMethod, "GET")
        XCTAssertEqual(get.url?.query, "userId=u_1")
        XCTAssertEqual(get.value(forHTTPHeaderField: "x-herald-app-key"), "pk_live")

        try await herald.setPreference(category: "promotions", channel: "push", enabled: true)
        let put = try XCTUnwrap(transport.preferenceRequests.last)
        XCTAssertEqual(put.httpMethod, "PUT")
        let sent = try JSONDecoder().decode(HeraldValue.self, from: XCTUnwrap(put.httpBody))
        XCTAssertEqual(sent, ["userId": "u_1", "preferences": [["category": "promotions", "channel": "push", "enabled": true]]])

        transport.enqueuePreferences(FakeResponse(status: 400, body: Data(#"{"error":"Unknown channel: fax"}"#.utf8)))
        do {
            try await herald.setPreference(category: "promotions", channel: "fax", enabled: false)
            XCTFail("expected http(400)")
        } catch {
            XCTAssertEqual(error as? HeraldPreferencesError, .http(400))
        }
    }
}
