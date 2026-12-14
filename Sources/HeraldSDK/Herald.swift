import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import UserNotifications
#endif

/// The SDK entry point. Call `Herald.configure` once at launch, then use `Herald.shared`.
///
/// Every call is safe from any thread, returns immediately and is applied in call order.
/// Calls made before `configure` are kept (up to 1,000; later ones are dropped with a warning) and
/// applied once it runs. The SDK never throws into
/// the host app: invalid input is logged and skipped.
public final class Herald: Sendable {
    public static let shared = Herald()
    public static let sdkVersion = "0.7.0"
    /// Calls kept before `configure` runs; newer ones are dropped. After it, every call waits for the core (as on Android).
    static let maxBufferedCalls = 1_000

    /// The current user's content cards.
    public let contentCards: ContentCardStore
    /// The current user's banners, one per placement.
    public let banners: BannerStore

    /// Synchronous on purpose: a command can never wait on the network, so every call is on disk
    /// before the next one runs.
    typealias Command = @Sendable (isolated HeraldCore) -> Void

    private let bridge: MainActorBridge
    private let commands: AsyncStream<Command>.Continuation
    private let stream: AsyncStream<Command>
    private let configured = OSAllocatedUnfairLock(initialState: false)
    private let callsBeforeConfigure = OSAllocatedUnfairLock(initialState: 0)
    /// The SDK's on/off state as of the latest accepted `setEnabled` / `wipeData` call (commands apply in
    /// order, so that is where the SDK ends up), else as loaded by the core; nil until either happens.
    private let enabledState = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    private let heraldIdState = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let remoteVersion = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let experiences = OSAllocatedUnfairLock<[String: ExperienceVariant]>(initialState: [:])
    private let startedWith = OSAllocatedUnfairLock<HeraldConfiguration?>(initialState: nil)

    /// What `configure` was given, for Herald's own modules (HeraldGeofence); nil before it runs.
    package var configuration: HeraldConfiguration? { startedWith.withLock { $0 } }

    init() {
        contentCards = ContentCardStore()
        banners = BannerStore()
        bridge = MainActorBridge(store: contentCards, banners: banners)
        (stream, commands) = AsyncStream.makeStream(of: Command.self)
    }

    // MARK: - Setup

    public static func configure(_ configuration: HeraldConfiguration) {
        shared.start(configuration)
    }

    /// `Herald.configure(appKey: "pk_…", endpoint: url) { $0.deviceDataCollection = .minimal }`
    public static func configure(
        appKey: String, endpoint: URL, options: (inout HeraldConfiguration) -> Void = { _ in }
    ) {
        var configuration = HeraldConfiguration(appKey: appKey, endpoint: endpoint)
        options(&configuration)
        configure(configuration)
    }

    func start(
        _ configuration: HeraldConfiguration,
        storage: @escaping @Sendable () -> Storage = { Storage(directory: Storage.defaultDirectory()) },
        transport: HeraldTransport = URLSessionTransport(),
        deviceInfo: DeviceInfoProvider = SystemDeviceInfoProvider(),
        subscribeToDiagnostics: @Sendable (Herald) -> Void = CrashReports.subscribeToMetricKit
    ) {
        let first = configured.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else {
            Log.warning("Herald.configure was called more than once; ignoring the later call")
            return
        }
        Log.level = configuration.logLevel
        startedWith.withLock { $0 = configuration }
        let bridge = bridge
        let stream = stream
        // Read now, on the main thread where configure runs: calls queued right after it must know whether this is a
        // background launch (no sessions) and whether the SDK's files can be read yet (not before the first unlock).
        #if canImport(UIKit) && !os(watchOS)
        let (launchedInBackground, protectedData) = Thread.isMainThread
            ? MainActor.assumeIsolated { (UIApplication.shared.applicationState == .background, UIApplication.shared.isProtectedDataAvailable) }
            : (false, true)
        #else
        let (launchedInBackground, protectedData) = (false, true)
        #endif
        Task.detached(priority: .utility) {
            // Calls wait in the stream until the state can be read, so none is lost or applied to a phantom state.
            let storage = storage()
            if !protectedData, storage.isStateUnreadable { await Self.protectedDataAvailable() }
            let core = HeraldCore(
                configuration: configuration, storage: storage, transport: transport, deviceInfo: deviceInfo,
                output: bridge, launchedInBackground: launchedInBackground, heraldIdMirror: self.heraldIdState,
                remoteVersion: self.remoteVersion, experiencesMirror: self.experiences
            )
            let loaded = await core.state.enabled
            self.enabledState.withLock { if $0 == nil { $0 = loaded } }
            await core.start()
            for await command in stream {
                await command(core)
            }
        }
        if configuration.crashReports { subscribeToDiagnostics(self) }
        LiveActivityTokens.observe { hex in self.send { core in core.setLiveActivityToken(hex: hex) } }
        #if canImport(UIKit) && !os(watchOS)
        Task { @MainActor in LifecycleObserver.install(self) }
        #else
        send { core in core.appDidBecomeActive() }
        #endif
    }

    /// Returns once protected data (the SDK's files) is readable: after the first unlock since a reboot.
    private static func protectedDataAvailable() async {
        #if canImport(UIKit) && !os(watchOS)
        let available = NotificationCenter.default.notifications(named: UIApplication.protectedDataDidBecomeAvailableNotification)
        if await MainActor.run(body: { UIApplication.shared.isProtectedDataAvailable }) { return }
        for await _ in available { return }
        #endif
    }

    /// Returns false when the call was dropped.
    @discardableResult
    func send(_ command: @escaping Command) -> Bool {
        if !configured.withLock({ $0 }), callsBeforeConfigure.withLock({ count -> Bool in
            count += 1
            return count > Self.maxBufferedCalls
        }) {
            Log.warning("Herald call dropped: more than \(Self.maxBufferedCalls) calls are waiting (is Herald.configure called?)")
            return false
        }
        commands.yield(command)
        return true
    }

    // MARK: - Identity

    /// Identifies the user. A different user id than the current one ends the session and clears the
    /// previous user's token, cards and messages. Call `setUserToken` after `identify`.
    public func identify(userId: String, traits: [String: HeraldValue] = [:]) {
        send { core in core.identify(userId: userId, traits: traits) }
    }

    /// Identity verification token for the current user: hex HMAC-SHA256 of the user id, minted by
    /// your server. Pass nil to clear it.
    public func setUserToken(_ token: String?) {
        send { core in core.setUserToken(token) }
    }

    /// Logs the user out: anonymous again on this device, with a new session. Clears the user id,
    /// token, cards, in-app messages and that user's in-app history.
    public func reset() {
        send { core in core.reset() }
    }

    /// The identified person's User ID (`XXXX-XXXX`), which support can search on People. Show it on a settings or
    /// help screen labeled "Support ID". Nil until the first batch after `identify` is accepted, and again after
    /// `reset()` or identifying another user. Cached across launches once `configure` has loaded it.
    public var heraldId: String? {
        heraldIdState.withLock { $0 }
    }

    // MARK: - Experiences

    /// The person's value for an experience set up in the Herald console (for example "onboarding_flow"),
    /// from the last sync, so it works offline. Nil before the first sync, for an unknown key, and for people who aren't
    /// signed in (unless a winner was made the default): keep your app's own default then. Reading a value reports
    /// `experience_viewed` once per session, so only people who saw a variant count toward its results.
    public func experience(_ key: String) -> [String: HeraldValue]? {
        guard let entry = experiences.withLock({ $0[key] }) else { return nil }
        send { core in core.experienceViewed(key: key, variant: entry.variant) }
        return entry.value
    }

    // MARK: - Events and attributes

    /// `schemaVersion` names the event schema version to check the event against (e.g. "1-0-0"); nil means the latest.
    public func track(_ event: String, properties: [String: HeraldValue] = [:], schemaVersion: String? = nil) {
        send { core in core.track(event, properties: properties, schemaVersion: schemaVersion) }
    }

    /// Reports a push your app sent itself (from its own backend, Firebase or another service) so Herald's push
    /// limit counts it. Pass the same `messageId` your backend reports to `POST /api/v1/events`, so the push
    /// counts once. Never include the push's title or body.
    public func trackExternalPush(messageId: String? = nil, category: ExternalPushCategory = .other, source: String? = nil) {
        send { core in core.trackExternalPush(messageId: messageId, category: category, source: source, automatic: false) }
    }

    public func screen(_ name: String, properties: [String: HeraldValue] = [:]) {
        send { core in core.screen(name, properties: properties) }
    }

    /// `currency` is an ISO 4217 code such as "USD".
    public func trackPurchase(
        productId: String, price: Double, currency: String, quantity: Int = 1,
        properties: [String: HeraldValue] = [:]
    ) {
        send { core in
            core.trackPurchase(productId: productId, price: price, currency: currency, quantity: quantity, properties: properties)
        }
    }

    /// Values may be string, number, bool, nil or an array of strings. Keys starting with `$` are reserved.
    public func setAttribute(_ key: String, _ value: HeraldValue) {
        setAttributes([key: value])
    }

    public func setAttributes(_ attributes: [String: HeraldValue]) {
        send { core in core.setAttributes(attributes) }
    }

    /// A string must be a valid email; nil is sent as null.
    public func setEmail(_ email: String?) {
        setAttributes(["$email": email.map(HeraldValue.string) ?? .null])
    }

    /// E.164 format, for example "+15551234567"; nil is sent as null.
    public func setPhone(_ phone: String?) {
        setAttributes(["$phone": phone.map(HeraldValue.string) ?? .null])
    }

    public func setSubscription(_ channel: SubscriptionChannel, _ state: SubscriptionState) {
        send { core in core.setSubscription(channel, state) }
    }

    /// Stores a location the app obtained itself. The SDK never reads location on its own.
    public func setLocation(latitude: Double, longitude: Double) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            Log.error("setLocation: latitude must be -90...90 and longitude -180...180")
            return
        }
        setAttributes(["$latitude": .number(latitude), "$longitude": .number(longitude)])
    }

    // MARK: - Preferences

    /// The signed-in person's message preferences, for an in-app preference screen. Throws
    /// `HeraldPreferencesError.notIdentified` before `identify(userId:)`.
    public func getPreferences() async throws -> HeraldPreferences {
        let data = try await preferences(nil)
        guard let preferences = try? HeraldPreferences.decode(data) else { throw HeraldPreferencesError.invalid }
        return preferences
    }

    /// Turns a category on or off on a channel for the signed-in person. `category` is a key from
    /// `getPreferences()` or "*" (every category); `channel` is "push", "email", "sms" or "*" (every channel).
    /// Herald never sends a category on a channel the person turned off (transactional messages always go).
    public func setPreference(category: String, channel: String, enabled: Bool) async throws {
        _ = try await preferences(HeraldCore.PreferenceChange(category: category, channel: channel, enabled: enabled))
    }

    private func preferences(_ change: HeraldCore.PreferenceChange?) async throws -> Data {
        // Buffered until configure, the call could wait forever.
        guard configured.withLock({ $0 }) else { throw HeraldPreferencesError.notConfigured }
        return try await withCheckedThrowingContinuation { continuation in
            let sent = send { core in
                Task {
                    do { continuation.resume(returning: try await core.preferences(change)) } catch { continuation.resume(throwing: error) }
                }
            }
            if !sent { continuation.resume(throwing: HeraldPreferencesError.notConfigured) }
        }
    }

    // MARK: - Data control

    /// Sends queued events now (subject to any server-requested retry delay).
    public func flush() {
        send { core in core.scheduleFlush() }
    }

    /// Sends queued events now and waits: true once every event recorded before this call has been accepted
    /// by Herald; false on timeout, when offline, inside a server-requested retry delay, while the SDK is
    /// disabled, or when the server refused an event. Events recorded after the call don't hold it up.
    ///
    /// Use it to make sure a last change (for example `setAttributes(["email": .null])` at sign-out) is
    /// delivered before `setEnabled(false)`: what this call confirmed is already on the server. Events still
    /// queued when the SDK is disabled stay on the device unsent, and go out after `setEnabled(true)`
    /// (`wipeData()` deletes them).
    ///
    /// `timeout` has no default on purpose: with one, a plain `flush()` inside async code would pick this overload.
    public func flush(timeout: Duration) async -> Bool {
        let pending = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        let finish: @Sendable (Bool) -> Void = { delivered in
            pending.withLock { continuation in
                continuation?.resume(returning: delivered)
                continuation = nil
            }
        }
        let timer = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        defer { timer.withLock { $0?.cancel() } }
        return await withCheckedContinuation { continuation in
            pending.withLock { $0 = continuation }
            guard send({ core in core.confirmFlush(finish) }) else { return finish(false) }
            // Started after the continuation is stored, so a timeout can't fire into nothing; cancelled on return.
            let task = Task {
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled { finish(false) }
            }
            timer.withLock { $0 = task }
        }
    }

    /// Turns all collection, sending and message display on or off. Persisted across launches. Turning it
    /// off first sends one best-effort push unsubscribe for this device (so Herald stops sending it pushes)
    /// and hides cached content cards until it is turned back on. Turning it back on re-sends the stored
    /// push token and a push `subscribed` when notification permission is still granted.
    public func setEnabled(_ enabled: Bool) {
        if send({ core in core.setEnabled(enabled) }) { enabledState.withLock { $0 = enabled } }
    }

    /// Whether the SDK is on: false after `setEnabled(false)` or `wipeData()` until `setEnabled(true)`.
    /// Reflects those calls at once (before they are applied) and, before `configure` has loaded the
    /// state, reads the opt-out from disk. Cheap and safe from any thread.
    public var isEnabled: Bool {
        if let known = enabledState.withLock({ $0 }) { return known }
        return !Storage.isDisabledMarked(in: Storage.defaultDirectory())
    }

    /// Deletes all SDK data on this device, cached cards included, and disables the SDK. First sends one
    /// best-effort push unsubscribe for this device, as `setEnabled(false)` does. Call `setEnabled(true)`
    /// to start again with a new device id.
    public func wipeData() {
        if send({ core in core.wipeData() }) { enabledState.withLock { $0 = false } }
    }

    /// The version of the remote SDK settings in use (cached or fetched), for debugging; nil before any was fetched.
    public var remoteConfigVersion: String? { remoteVersion.withLock { $0 } }

    // MARK: - Consent

    /// Records the lawful basis your app collects data under, for your compliance records. Persisted and sent in each
    /// batch until `clearConsent()`. It doesn't change what the SDK collects. `documentId` and `documentVersion`
    /// (your policy or terms) are at most 100 characters.
    public func setConsent(basis: ConsentBasis, documentId: String? = nil, documentVersion: String? = nil) {
        send { core in core.setConsent(basis: basis, documentId: documentId, documentVersion: documentVersion) }
    }

    /// Stops sending the consent record.
    public func clearConsent() {
        send { core in core.clearConsent() }
    }

    /// Lets your app withhold ad tracking consent from install attribution (`adivoKey`). On iOS `trackingConsent`
    /// is true only when App Tracking Transparency is authorized (the SDK reads it, never asks) and you haven't
    /// passed false. Persisted. The SDK never reads the IDFA.
    public func setAdTrackingConsent(_ consent: Bool) {
        send { core in core.setAdTrackingConsent(consent) }
    }

    // MARK: - Push

    /// Asks for notification permission and, when granted, registers with APNs. Records the push
    /// subscription state (sent after the APNs token arrives). Returns false on platforms without push.
    public func requestPushAuthorization() async -> Bool {
        #if os(iOS)
        let granted: Bool
        do {
            granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            Log.error("Push authorization failed: \(error.localizedDescription)")
            granted = false
        }
        if granted {
            await PushRegistrar.register()
        }
        setSubscription(.push, granted ? .optedIn : .unsubscribed)
        return granted
        #else
        return false
        #endif
    }

    /// Forward the token from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    public func setPushToken(_ token: Data) {
        let hex = PushToken.hex(token)
        guard !hex.isEmpty else { return }
        send { core in core.setPushToken(hex: hex) }
    }

    #if os(iOS)
    /// Forward from `userNotificationCenter(_:didReceive:withCompletionHandler:)`. Logs the open, button
    /// (a button tap logs the open too) or dismissal, evaluates `push_open` in-app triggers and opens the
    /// push's deep link (a button's own `deeplink` when it has one). Callable from any isolation.
    /// Returns false when the notification did not come from Herald; a tapped push your app sent itself is then
    /// recorded as `$external_push` (with `trackExternalPushes` on).
    @discardableResult
    public nonisolated func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        handleNotificationResponse(
            userInfo: response.notification.request.content.userInfo, actionIdentifier: response.actionIdentifier,
            requestIdentifier: response.notification.request.identifier
        )
    }

    /// The same as `handleNotificationResponse(_:)`, from the notification's `userInfo` and the
    /// response's `actionIdentifier`.
    @discardableResult
    public nonisolated func handleNotificationResponse(userInfo: [AnyHashable: Any], actionIdentifier: String) -> Bool {
        handleNotificationResponse(userInfo: userInfo, actionIdentifier: actionIdentifier, requestIdentifier: nil)
    }

    nonisolated func handleNotificationResponse(
        userInfo: [AnyHashable: Any], actionIdentifier: String, requestIdentifier: String?
    ) -> Bool {
        guard let payload = HeraldPushPayload(userInfo: userInfo) else {
            if actionIdentifier != UNNotificationDismissActionIdentifier,
                let push = ExternalPush.capture(userInfo: userInfo, requestIdentifier: requestIdentifier) {
                send { core in core.trackExternalPush(messageId: push.messageId, category: push.category, source: nil, automatic: true) }
            }
            return false
        }
        let action: String
        let buttonId: String?
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            action = "open"
            buttonId = nil
        case UNNotificationDismissActionIdentifier:
            action = "dismiss"
            buttonId = nil
        default:
            action = "button"
            buttonId = actionIdentifier
        }
        let decisionId = payload.decisionId
        let messageId = payload.interactionId
        send { core in core.pushResponse(messageId: messageId, decisionId: decisionId, action: action, buttonId: buttonId) }
        if action != "dismiss", let url = payload.deeplink(forAction: buttonId) {
            Task { @MainActor in self.openDeepLink(url, source: "push") }
        }
        return true
    }
    #endif

    /// The data key of a Herald sync push (value "1").
    static let syncKey = "herald_sync"

    /// Handles a Herald sync push: a silent push (`content-available: 1`, no alert) Herald sends after it
    /// writes new cards or in-app messages for the user. Refreshes cards and in-app messages (with the
    /// usual ETag check; nothing happens while the SDK is disabled) and returns true when the push was a
    /// Herald sync (`herald_sync` is "1"), false otherwise. A sync push never shows anything and is never
    /// logged as a push open. One that arrives within 30 s of the last refreshed one is skipped.
    /// It returns once the refresh has finished, or after 25 s at most, so the completion handler is called
    /// within iOS's background budget; before `configure` it starts the refresh and returns at once.
    /// Main actor, like the app delegate it is called from.
    ///
    /// Wiring: turn on the Remote notifications background mode (`UIBackgroundModes` contains
    /// `remote-notification`), then forward from your app delegate:
    /// ```swift
    /// func application(
    ///     _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    ///     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    /// ) {
    ///     Task {
    ///         let synced = await Herald.shared.handleRemoteNotification(userInfo)
    ///         completionHandler(synced ? .newData : .noData)
    ///     }
    /// }
    /// ```
    /// Without the background mode, iOS does not wake the app and new messages arrive at the next session.
    @MainActor public func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> Bool {
        await handleRemoteNotification(userInfo, deadline: Self.syncPushDeadline)
    }

    /// iOS gives `fetchCompletionHandler` about 30 s; `handleRemoteNotification` returns within this.
    static let syncPushDeadline: TimeInterval = 25

    @MainActor func handleRemoteNotification(_ userInfo: [AnyHashable: Any], deadline: TimeInterval) async -> Bool {
        guard userInfo[Self.syncKey] as? String == "1" else { return false }
        // Before configure the refresh waits in the call buffer, maybe forever: start it, do not wait for it.
        guard configured.withLock({ $0 }) else {
            send { core in core.syncFromPush {} }
            return true
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            // The refresh and the deadline race; whichever comes first resumes, exactly once.
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                let first = resumed.withLock { wasResumed in
                    defer { wasResumed = true }
                    return !wasResumed
                }
                if first { done.resume() }
            }
            guard send({ core in core.syncFromPush(done: finish) }) else { return finish() }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                finish()
            }
        }
        return true
    }

    // MARK: - Content cards

    /// Fetches the latest cards and in-app messages now.
    public func refreshContentCards() {
        send { core in core.scheduleSync(thenFire: nil) }
    }

    public func logImpression(_ card: ContentCard) {
        send { core in core.logCardImpression(card) }
    }

    public func logClick(_ card: ContentCard) {
        send { core in core.logCardClick(card) }
    }

    /// Hides the card on this device and tells Herald.
    public func logDismissal(_ card: ContentCard) {
        send { core in core.logCardDismissal(card) }
    }

    /// Only for custom displays (`HeraldUI` logs these): the card's video started playing.
    public func logVideoPlay(_ card: ContentCard) {
        send { core in core.logVideo(messageId: card.id, kind: "content_card", decisionId: card.decisionId, completed: false) }
    }

    /// Only for custom displays (`HeraldUI` logs these): the card's video played to the end.
    public func logVideoComplete(_ card: ContentCard) {
        send { core in core.logVideo(messageId: card.id, kind: "content_card", decisionId: card.decisionId, completed: true) }
    }

    // MARK: - Banners

    /// The banner for `placement` (such as `"home_top"`), or nil when there is none for this person. Banners sync at
    /// launch, when a session starts and every 30 minutes while the app is open.
    @MainActor public func banner(for placement: String) -> Banner? {
        banners.banners.first { $0.placement == placement && !$0.isExpired(at: Date()) }
    }

    /// Only for custom displays (`BannerView` logs these): the banner was shown. Logged once per banner per session.
    public func logImpression(_ banner: Banner) {
        send { core in core.logBannerImpression(banner) }
    }

    /// Only for custom displays (`BannerView` logs these): the banner was tapped.
    public func logClick(_ banner: Banner) {
        send { core in core.logBannerClick(banner) }
    }

    // MARK: - In-app messages

    /// Decides whether each triggered message shows now, later or never. Held weakly.
    @MainActor public var inAppMessageDelegate: InAppMessageDelegate? {
        get { bridge.delegate }
        set { bridge.delegate = newValue }
    }

    /// Draws in-app messages. `HeraldUI` sets its default presenter; messages are not shown while nil.
    @MainActor public var inAppMessagePresenter: InAppMessagePresenter? {
        get { bridge.presenter }
        set {
            bridge.presenter = newValue
            if newValue != nil { send { core in core.showPendingIfPossible() } }
        }
    }

    /// Opens Herald deep links (push, card and message clicks). Return true when handled; when nil
    /// or returning false, the SDK opens the URL with the system.
    @MainActor public var deepLinkHandler: ((URL) -> Bool)? {
        get { bridge.deepLinkHandler }
        set { bridge.deepLinkHandler = newValue }
    }

    /// Shows the next pending message now (for example one the delegate deferred with `.later`),
    /// skipping the minimum interval. Does nothing while another message is on screen.
    public func showNext() {
        send { core in core.showNext() }
    }

    /// Only for custom displays: the SDK already logs the impression when it hands a message to the presenter.
    public func logImpression(_ message: InAppMessage) {
        send { core in core.logMessageImpression(message) }
    }

    /// A tap on the message body (`buttonId` nil) or on one of its buttons (non-empty id).
    public func logClick(_ message: InAppMessage, buttonId: String? = nil) {
        send { core in core.logMessageClick(message, buttonId: buttonId) }
    }

    public func logDismissal(_ message: InAppMessage) {
        send { core in core.logMessageDismissal(message) }
    }

    /// Only for custom displays (`HeraldUI` logs these): the message's video started playing.
    public func logVideoPlay(_ message: InAppMessage) {
        send { core in core.logVideo(messageId: message.id, kind: "in_app", decisionId: message.decisionId, completed: false) }
    }

    /// Only for custom displays (`HeraldUI` logs these): the message's video played to the end.
    public func logVideoComplete(_ message: InAppMessage) {
        send { core in core.logVideo(messageId: message.id, kind: "in_app", decisionId: message.decisionId, completed: true) }
    }

    /// Only for custom displays (`HeraldUI` logs these): one answer to a survey message's question. Sends
    /// `survey_answered` (`surveyId`, `questionId`, `answer`) and sets the person attribute
    /// `survey.<survey key>.<questionId>` to the answer, plus `nps_score` for an NPS question. An app rating's
    /// feedback goes under `InAppSurvey.feedbackId(question)`.
    public func logSurveyAnswer(_ message: InAppMessage, questionId: String, answer: HeraldValue) {
        guard let survey = message.content.survey else { return }
        track("survey_answered", properties: ["surveyId": .string(survey.id), "questionId": .string(questionId), "answer": answer])
        var attributes: [String: HeraldValue] = ["survey.\(survey.key).\(questionId)": answer]
        if survey.questions.first(where: { $0.key == questionId })?.type == .nps { attributes["nps_score"] = answer }
        setAttributes(attributes)
    }

    /// Debug and preview only: loads the cards and in-app messages of a `GET /api/v1/sdk/messages`
    /// response body (for example the shared `messages.json` fixture) without a server. Nothing is saved
    /// and the next sync replaces them. An unreadable body is logged and ignored.
    public func debugLoadMessages(_ json: Data) {
        do {
            let payload = try MessagesPayload.decode(json)
            send { core in core.debugApply(payload) }
        } catch {
            Log.warning("debugLoadMessages: unreadable body")
        }
    }

    /// Debug and preview only: shows a loaded (or synced) in-app message now, skipping its trigger,
    /// eligibility and the minimum interval. Does nothing while another message is on screen.
    public func debugShowInAppMessage(_ messageId: String) {
        send { core in core.debugShowInAppMessage(messageId) }
    }

    /// Routes a URL through `deepLinkHandler`, falling back to the system. Sends `$deep_link_opened` (source `link`)
    /// unless `trackDeepLinks` is off.
    @MainActor public func openDeepLink(_ url: URL) {
        openDeepLink(url, source: "link")
    }

    @MainActor func openDeepLink(_ url: URL, source: String) {
        guard !Self.isRefused(url) else { return }
        send { core in core.deepLinkOpened(url, source: source) }
        if bridge.deepLinkHandler?(url) == true { return }
        guard Self.opensOutside(url) else { return }
        #if canImport(UIKit) && !os(watchOS)
        UIApplication.shared.open(url)
        #endif
    }
}

extension Herald {
    /// The one rule for every link a message opens (push taps, buttons, cards, banners, screens, HTML): a file, content,
    /// javascript, data, about or blob URL is never opened, not even by `deepLinkHandler`. Logs why.
    static let refusedSchemes: Set<String> = ["file", "content", "javascript", "data", "about", "blob"]

    package static func isRefused(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), refusedSchemes.contains(scheme) else { return false }
        Log.warning("Refused to open a \(scheme): link")
        return true
    }

    /// What the system may open: a link with a scheme that isn't refused. A scheme-less link (`/plans/1`) goes only to
    /// `deepLinkHandler`, never to the system.
    package static func opensOutside(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else {
            Log.warning("A link without a scheme needs deepLinkHandler; not opened")
            return false
        }
        return !refusedSchemes.contains(scheme)
    }
}

/// Main-actor side of the core: publishes cards and asks the delegate and presenter.
@MainActor
final class MainActorBridge: CoreOutput {
    weak var delegate: InAppMessageDelegate?
    var presenter: InAppMessagePresenter?
    var deepLinkHandler: ((URL) -> Bool)?
    private let store: ContentCardStore
    private let bannerStore: BannerStore

    nonisolated init(store: ContentCardStore, banners: BannerStore) {
        self.store = store
        bannerStore = banners
    }

    func cardsChanged(_ cards: [ContentCard]) {
        store.update(cards)
    }

    func bannersChanged(_ banners: [Banner]) {
        bannerStore.update(banners)
    }

    func offer(_ message: InAppMessage, onClose: @escaping @MainActor @Sendable () -> Void) -> InAppMessageDisplayChoice? {
        guard let presenter else { return nil }
        let choice = delegate?.shouldDisplay(message) ?? .display
        // A presenter that cannot show now (no active scene) leaves the message pending, like no presenter.
        if choice == .display, !presenter.present(message, onClose: onClose) {
            return nil
        }
        return choice
    }

    func dismissCurrent() {
        (presenter as? InAppMessageDismissing)?.dismissCurrent()
    }
}

#if canImport(UIKit) && !os(watchOS)
/// Forwards app foreground/background to the core and keeps the app alive for the background flush.
@MainActor
enum LifecycleObserver {
    private static var tokens: [NSObjectProtocol] = []

    static func install(_ herald: Herald) {
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            herald.send { core in core.appDidBecomeActive() }
        })
        tokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let task = BackgroundTask()
                herald.send { core in
                    let flush = core.appDidEnterBackground()
                    // Hold the background assertion until the upload ends, outside the command stream.
                    Task {
                        await flush.value
                        await task.end()
                    }
                }
            }
        })
        if UIApplication.shared.applicationState == .active {
            herald.send { core in core.appDidBecomeActive() }
        }
    }
}

@MainActor
final class BackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Herald flush") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif
