import Foundation

/// The app's `setConsent` record, sent in each batch's `context.consent` while set.
struct ConsentRecord: Codable, Equatable {
    var basis: String
    var documentId: String?
    var documentVersion: String?
    var recordedAt: Date
}

struct SessionState: Codable, Equatable {
    var id: String
    var startedAt: Date
    var lastActivityAt: Date
}

/// Everything the SDK keeps between launches, except the event queue and the message cache.
struct PersistedState: Codable, Equatable {
    var deviceId: String
    var userId: String?
    var userToken: String?
    /// Tokens of previous users whose events are still queued; pruned after each flush.
    var pendingTokens: [String: String] = [:]
    /// Events dropped by the queue cap, reported on the next successful batch.
    var dropped: Int = 0
    var enabled: Bool = true
    var session: SessionState?
    /// In-app re-eligibility: user id (or "anonymous") → message id → last shown. Survives reset and
    /// user switches; only `wipeData()` clears it.
    var lastShown: [String: [String: Date]] = [:]
    /// When the last in-app message was displayed: the minimum-interval clock.
    var lastDisplayAt: Date?
    /// Triggered in-app messages that could not show yet, oldest first.
    var pendingMessageIds: [String] = []
    /// Cards dismissed on this device that the server may not have seen yet.
    var dismissedCardIds: Set<String> = []
    var messagesETag: String?
    var pushToken: String?
    /// The Live Activity push-to-start token (iOS 18+), re-sent on the same occasions as `pushToken`.
    var liveActivityToken: String?
    /// A push subscription change recorded before any APNs token existed; sent right after the token.
    var deferredPushSubscription: SubscriptionState?
    /// Decision ids of recently opened pushes (newest last, capped), so a redelivered open counts once.
    var recentPushOpens: [String] = []
    /// Cards whose impression this session already logged; cleared when a session starts.
    var impressedCardIds: Set<String> = []
    /// The server refused an identified request without a user token (identity verification is required):
    /// identified syncs wait for `setUserToken` instead of collecting a 401.
    var userTokenRequired = false
    /// The current user's User ID (XXXX-XXXX) from the last accepted batch; nil while anonymous.
    var heraldId: String?
    /// The app version and build last launched, for `$app_installed` / `$app_updated`.
    var appVersion: String?
    var appBuild: String?
    /// Sessions started on this install (`session_index` of the latest) and the latest session's id.
    var sessionIndex = 0
    var lastSessionId: String?
    /// The app went to the background and hasn't come back: sessions time out after `backgroundSessionTimeout`.
    var inBackground = false
    var consent: ConsentRecord?
    /// The current user's (or guest device's) experiences from the last sync that carried them.
    var experiences: [String: ExperienceVariant] = [:]
    /// Install attribution to Adivo: `sent` or `gave_up` once settled; nil while it may still be sent.
    var attributionStatus: String?
    /// The first attribution request; after 7 days without a 2xx it gives up.
    var attributionFirstAttemptAt: Date?
    /// The user id the accepted attribution carried; nil when it carried none.
    var attributionUserId: String?
    /// The one re-send with a user id is settled (accepted or refused).
    var attributionResent = false
    /// The `trackingConsent` the settled first request carried.
    var attributionConsent: Bool?
    /// The one re-send after consent turned true is settled.
    var attributionConsentResent = false
    /// The app's `setAdTrackingConsent`; nil until it calls it.
    var adTrackingConsent: Bool?

    init(deviceId: String) {
        self.deviceId = deviceId
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, userId, userToken, pendingTokens, dropped, enabled, session, lastShown, lastDisplayAt
        case pendingMessageIds, dismissedCardIds, messagesETag, pushToken, deferredPushSubscription, recentPushOpens
        case impressedCardIds, userTokenRequired, liveActivityToken, heraldId, appVersion, appBuild, sessionIndex, lastSessionId
        case inBackground, consent, experiences
        case attributionStatus, attributionFirstAttemptAt, attributionUserId, attributionResent, adTrackingConsent
        case attributionConsent, attributionConsentResent
    }

    /// Every field but the device id is optional, so state written by an older SDK version still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        userId = c.lenient(String.self, .userId)
        userToken = c.lenient(String.self, .userToken)
        pendingTokens = c.lenient([String: String].self, .pendingTokens) ?? [:]
        dropped = c.lenient(Int.self, .dropped) ?? 0
        enabled = c.lenient(Bool.self, .enabled) ?? true
        session = c.lenient(SessionState.self, .session)
        lastShown = c.lenient([String: [String: Date]].self, .lastShown) ?? [:]
        lastDisplayAt = c.lenient(Date.self, .lastDisplayAt)
        pendingMessageIds = c.lenient([String].self, .pendingMessageIds) ?? []
        dismissedCardIds = c.lenient(Set<String>.self, .dismissedCardIds) ?? []
        messagesETag = c.lenient(String.self, .messagesETag)
        pushToken = c.lenient(String.self, .pushToken)
        liveActivityToken = c.lenient(String.self, .liveActivityToken)
        deferredPushSubscription = c.lenient(SubscriptionState.self, .deferredPushSubscription)
        recentPushOpens = c.lenient([String].self, .recentPushOpens) ?? []
        impressedCardIds = c.lenient(Set<String>.self, .impressedCardIds) ?? []
        userTokenRequired = c.lenient(Bool.self, .userTokenRequired) ?? false
        heraldId = c.lenient(String.self, .heraldId)
        appVersion = c.lenient(String.self, .appVersion)
        appBuild = c.lenient(String.self, .appBuild)
        sessionIndex = c.lenient(Int.self, .sessionIndex) ?? 0
        lastSessionId = c.lenient(String.self, .lastSessionId)
        inBackground = c.lenient(Bool.self, .inBackground) ?? false
        consent = c.lenient(ConsentRecord.self, .consent)
        experiences = c.lenient([String: ExperienceVariant].self, .experiences) ?? [:]
        attributionStatus = c.lenient(String.self, .attributionStatus)
        attributionFirstAttemptAt = c.lenient(Date.self, .attributionFirstAttemptAt)
        attributionUserId = c.lenient(String.self, .attributionUserId)
        attributionResent = c.lenient(Bool.self, .attributionResent) ?? false
        adTrackingConsent = c.lenient(Bool.self, .adTrackingConsent)
        attributionConsent = c.lenient(Bool.self, .attributionConsent)
        attributionConsentResent = c.lenient(Bool.self, .attributionConsentResent) ?? false
    }
}

/// Files under Application Support/Herald (or a test directory). All writes are atomic.
struct Storage {
    let directory: URL

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Herald", isDirectory: true)
    }

    init(directory: URL) {
        self.directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            Log.error("Could not create storage directory: \(error.localizedDescription)")
        }
    }

    var queueURL: URL { directory.appendingPathComponent("events.jsonl") }
    private var stateURL: URL { directory.appendingPathComponent("state.json") }
    private var messagesURL: URL { directory.appendingPathComponent("messages.json") }
    var diagnosticsURL: URL { directory.appendingPathComponent("diagnostics.json") }
    /// The last good `GET /api/v1/sdk/config` body: app configuration, not personal data, so a wipe keeps it.
    var remoteConfigURL: URL { directory.appendingPathComponent("remote-config.json") }
    /// The opt-out lives in its own marker file (as on Android), so an unreadable state.json can never
    /// re-enable a disabled SDK.
    private var disabledMarkerURL: URL { Self.disabledMarkerURL(in: directory) }
    private static func disabledMarkerURL(in directory: URL) -> URL { directory.appendingPathComponent("state.json.disabled") }

    var isDisabledMarked: Bool { Self.isDisabledMarked(in: directory) }

    /// One `stat`, no directory creation: safe and cheap from any thread.
    static func isDisabledMarked(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: disabledMarkerURL(in: directory).path)
    }

    func loadState() -> PersistedState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(PersistedState.self, from: data)
    }

    /// state.json is there but can't be read, as before the first unlock after a reboot (data protection).
    var isStateUnreadable: Bool {
        FileManager.default.fileExists(atPath: stateURL.path) && (try? Data(contentsOf: stateURL)) == nil
    }

    func markDisabled() {
        if !isDisabledMarked, !FileManager.default.createFile(atPath: disabledMarkerURL.path, contents: Data()) {
            Log.error("Could not save the opt-out marker")
        }
    }

    func saveState(_ state: PersistedState) {
        if state.enabled {
            try? FileManager.default.removeItem(at: disabledMarkerURL)
        } else {
            markDisabled()
        }
        do {
            try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        } catch {
            Log.error("Could not save state: \(error.localizedDescription)")
        }
    }

    /// The cached config, only when it was fetched with this app key: a key change never applies another app's config.
    func loadRemoteConfig(appKey: String) -> RemoteConfig? {
        guard let data = try? Data(contentsOf: remoteConfigURL),
            (try? JSONDecoder().decode(HeraldValue.self, from: data))?.objectValue?["appKey"]?.stringValue == appKey
        else { return nil }
        return RemoteConfig.decode(data)
    }

    /// Saves a 200 body with the app key it was fetched with.
    func saveRemoteConfig(_ data: Data, appKey: String) {
        guard var body = (try? JSONDecoder().decode(HeraldValue.self, from: data))?.objectValue else { return }
        body["appKey"] = .string(appKey)
        do {
            try JSONEncoder().encode(HeraldValue.object(body)).write(to: remoteConfigURL, options: .atomic)
        } catch {
            Log.error("Could not cache the remote config: \(error.localizedDescription)")
        }
    }

    func loadMessages() -> Data? { try? Data(contentsOf: messagesURL) }

    func saveMessages(_ data: Data?) {
        guard let data else {
            try? FileManager.default.removeItem(at: messagesURL)
            return
        }
        do {
            try data.write(to: messagesURL, options: .atomic)
        } catch {
            Log.error("Could not cache messages: \(error.localizedDescription)")
        }
    }

    /// Keeps the opt-out marker: a wipe leaves the SDK disabled.
    func wipe() {
        // geofences.json is HeraldGeofence's (GeofenceState.fileURL), in the same directory.
        for url in [queueURL, stateURL, messagesURL, diagnosticsURL, directory.appendingPathComponent("geofences.json")] {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
