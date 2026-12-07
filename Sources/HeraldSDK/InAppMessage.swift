import Foundation

/// An in-app message synced from Herald and evaluated on the device.
/// The SDK decides when a message is eligible; a presenter (the `HeraldUI` module, or your own)
/// draws it. Style fields that are nil mean "use the app theme".
public struct InAppMessage: Sendable, Hashable, Identifiable {
    public enum MessageType: String, Sendable, Hashable, CaseIterable {
        /// `survey`: questions in `content.survey`. `screens`: onboarding pages in `content.screens`. `tooltip`: a bubble
        /// pointing at the view the app registered under `content.tooltip.anchor`.
        case slideup, modal, full, html, survey, screens, tooltip
    }

    public enum SlideFrom: String, Sendable, Hashable {
        case top, bottom
    }

    public enum ButtonAction: Sendable, Hashable {
        /// Close the message.
        case close
        /// Open an app deep link, then close the message.
        case deeplink(URL)
        /// Open a web URL, then close the message.
        case url(URL)

        /// The URL to open, if any.
        public var url: URL? {
            switch self {
            case .close: return nil
            case .deeplink(let url), .url(let url): return url
            }
        }
    }

    public struct Button: Sendable, Hashable, Identifiable {
        public let id: String
        public let text: String
        public let action: ButtonAction

        public init(id: String, text: String, action: ButtonAction) {
            self.id = id
            self.text = text
            self.action = action
        }
    }

    public struct Content: Sendable, Hashable {
        public let header: String?
        public let body: String?
        public let imageUrl: URL?
        public let buttons: [Button]
        /// HTML document for `.html` messages.
        public let html: String?
        public let slideFrom: SlideFrom?
        /// Auto-dismiss delay in seconds; nil keeps the message until the user acts.
        public let dismissAfterSeconds: Double?
        /// A video to play in place of the image; `imageUrl` then holds its poster.
        public let videoUrl: URL?
        /// The video's poster (the same as `imageUrl`).
        public let videoPosterUrl: URL?
        /// Who made the stock photo or video, for apps that show a credit.
        public let credit: MediaCredit?
        /// The questions of a `.survey` message.
        public let survey: InAppSurvey?
        /// The pages of a `.screens` message.
        public let screens: InAppScreens?
        /// The anchor ID of a `.tooltip` message (`header`, `body` and `buttons` hold its text and button).
        public let tooltipAnchor: String?

        public init(
            header: String? = nil, body: String? = nil, imageUrl: URL? = nil, buttons: [Button] = [],
            html: String? = nil, slideFrom: SlideFrom? = nil, dismissAfterSeconds: Double? = nil,
            videoUrl: URL? = nil, videoPosterUrl: URL? = nil, credit: MediaCredit? = nil, survey: InAppSurvey? = nil,
            screens: InAppScreens? = nil, tooltipAnchor: String? = nil
        ) {
            self.header = header
            self.body = body
            self.imageUrl = imageUrl
            self.buttons = buttons
            self.html = html
            self.slideFrom = slideFrom
            self.dismissAfterSeconds = dismissAfterSeconds
            self.videoUrl = videoUrl
            self.videoPosterUrl = videoPosterUrl
            self.credit = credit
            self.survey = survey
            self.screens = screens
            self.tooltipAnchor = tooltipAnchor
        }
    }

    /// Per-message colors (hex strings such as `#101828`) and corner radius. Nil means "use the app theme".
    public struct Style: Sendable, Hashable {
        public let backgroundColor: String?
        public let textColor: String?
        public let buttonColor: String?
        public let buttonTextColor: String?
        public let cornerRadius: Double?

        public init(
            backgroundColor: String? = nil, textColor: String? = nil, buttonColor: String? = nil,
            buttonTextColor: String? = nil, cornerRadius: Double? = nil
        ) {
            self.backgroundColor = backgroundColor
            self.textColor = textColor
            self.buttonColor = buttonColor
            self.buttonTextColor = buttonTextColor
            self.cornerRadius = cornerRadius
        }
    }

    public let id: String
    public let type: MessageType
    /// Higher wins when several messages match one trigger.
    public let priority: Int
    public let trigger: InAppTrigger
    public let reEligibility: InAppReEligibility
    public let expiresAt: Date?
    public let content: Content
    public let style: Style
    public let decisionId: String?

    public init(
        id: String, type: MessageType, priority: Int = 0, trigger: InAppTrigger = .sessionStart,
        reEligibility: InAppReEligibility = .once, expiresAt: Date? = nil, content: Content = Content(),
        style: Style = Style(), decisionId: String? = nil
    ) {
        self.id = id
        self.type = type
        self.priority = priority
        self.trigger = trigger
        self.reEligibility = reEligibility
        self.expiresAt = expiresAt
        self.content = content
        self.style = style
        self.decisionId = decisionId
    }
}

/// A survey message's questions (1 to 3). Answers go to Herald with `Herald.shared.logSurveyAnswer`.
public struct InAppSurvey: Sendable, Hashable {
    public enum QuestionType: String, Sendable, Hashable, CaseIterable {
        /// 0 to 10. `nps`: a number; `rating`: 1 to 5 stars, a number; `singleChoice`: one choice, a string;
        /// `multipleChoice`: an array of choices; `text`: a string; `appRating`: "yes" or "no".
        case nps, rating, singleChoice = "single_choice", multipleChoice = "multiple_choice", text, appRating = "app_rating"
    }

    public struct Question: Sendable, Hashable {
        public let key: String
        public let type: QuestionType
        /// `{app}` stands for the app's name.
        public let prompt: String
        public let choices: [String]

        public init(key: String, type: QuestionType, prompt: String, choices: [String] = []) {
            self.key = key
            self.type = type
            self.prompt = prompt
            self.choices = choices
        }
    }

    public struct ThankYou: Sendable, Hashable {
        public let title: String
        public let body: String?

        public init(title: String, body: String? = nil) {
            self.title = title
            self.body = body
        }
    }

    /// The campaign the answers belong to.
    public let id: String
    /// Names the answers' person attributes: `survey.<key>.<question key>`.
    public let key: String
    public let questions: [Question]
    public let thankYou: ThankYou?

    public init(id: String, key: String, questions: [Question], thankYou: ThankYou? = nil) {
        self.id = id
        self.key = key
        self.questions = questions
        self.thankYou = thankYou
    }

    /// The question id an app rating's "No" feedback is sent under.
    public static func feedbackId(_ question: Question) -> String { "\(question.key)_feedback" }
}

/// Onboarding screens: 1 to 6 full-screen pages swiped in order. The default view sends `screens_viewed`,
/// `screens_button_tapped` and `screens_completed` with `messageId` = `id`.
public struct InAppScreens: Sendable, Hashable {
    public enum Action: String, Sendable, Hashable {
        /// `next` on the last page finishes the flow.
        case next, close, deeplink, pushPermission = "push_permission"
    }

    public struct Button: Sendable, Hashable, Identifiable {
        public let id: String
        public let text: String
        public let action: Action
        /// The deep link of a `.deeplink` button.
        public let url: URL?

        public init(id: String, text: String, action: Action, url: URL? = nil) {
            self.id = id
            self.text = text
            self.action = action
            self.url = url
        }
    }

    public struct Page: Sendable, Hashable {
        public let imageUrl: URL?
        public let title: String
        public let body: String?
        public let buttons: [Button]

        public init(imageUrl: URL? = nil, title: String, body: String? = nil, buttons: [Button] = []) {
            self.imageUrl = imageUrl
            self.title = title
            self.body = body
            self.buttons = buttons
        }
    }

    /// The campaign the analytics events belong to.
    public let id: String
    public let pages: [Page]
    /// Shows a Skip button.
    public let skippable: Bool

    public init(id: String, pages: [Page], skippable: Bool = false) {
        self.id = id
        self.pages = pages
        self.skippable = skippable
    }
}

public enum InAppTrigger: Sendable, Hashable {
    case sessionStart
    /// A custom event tracked with `track(_:properties:)`; every filter must match.
    case event(name: String, propertyFilters: [PropertyFilter])
    case pushOpen
}

public struct PropertyFilter: Sendable, Hashable {
    public enum Operator: String, Sendable, Hashable, CaseIterable {
        case eq, neq, gt, gte, lt, lte, contains, exists
    }

    public let key: String
    public let op: Operator
    public let value: HeraldValue

    public init(key: String, op: Operator, value: HeraldValue = .null) {
        self.key = key
        self.op = op
        self.value = value
    }
}

public enum InAppReEligibility: Sendable, Hashable {
    /// Shown at most once per user on this device.
    case once
    /// Eligible again this many hours after it was last shown.
    case afterHours(Double)
}

/// What to do with a message whose trigger fired.
public enum InAppMessageDisplayChoice: Sendable {
    /// Show it now.
    case display
    /// Keep it; `Herald.shared.showNext()` shows it later.
    case later
    /// Drop this occurrence. The message stays eligible for its next trigger.
    case discard
}

/// Lets the app hold or drop a message before it appears.
///
/// `shouldDisplay` can be asked more than once for the same message: when it answers `.display` but the
/// presenter cannot show it yet (no foreground scene), the message stays pending and the delegate is
/// asked again on the next attempt. Keep it free of side effects such as analytics.
@MainActor
public protocol InAppMessageDelegate: AnyObject {
    func shouldDisplay(_ message: InAppMessage) -> InAppMessageDisplayChoice
}

/// Draws in-app messages. `HeraldUI` provides the default implementation; set your own on
/// `Herald.shared.inAppMessagePresenter` to replace it.
///
/// Return true from `present` only when the message is on screen; the SDK then logs the impression and
/// records it as shown. Return false when it cannot show now (for example no active window scene): the
/// message stays pending and is offered again on the next activation, trigger or `showNext()`, and
/// `onClose` must not be called. After returning true, log clicks with `logClick(_:buttonId:)` and call
/// `onClose` exactly once when the message leaves the screen (log a dismissal first with
/// `logDismissal(_:)` if the user dismissed it without clicking).
@MainActor
public protocol InAppMessagePresenter: AnyObject {
    func present(_ message: InAppMessage, onClose: @escaping @MainActor @Sendable () -> Void) -> Bool
}

/// A presenter Herald can ask to take its message down without logging (sign-out or user switch). HeraldUI's adopts it.
package protocol InAppMessageDismissing: AnyObject {
    @MainActor func dismissCurrent()
}

// MARK: - Decoding

extension InAppMessage: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, type, priority, trigger, reEligibility, expiresAt, content, style, decisionId
    }

    /// Strict on the fields that drive behavior (id, type, trigger, re-eligibility), lenient on the rest.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawType = try c.decode(String.self, forKey: .type)
        guard let type = MessageType(rawValue: rawType) else {
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown message type \(rawType)")
        }
        let content = c.lenient(Content.self, .content) ?? Content()
        if type == .html, (content.html ?? "").isEmpty {
            throw DecodingError.dataCorruptedError(forKey: .content, in: c, debugDescription: "html message without html")
        }
        if type == .survey, content.survey == nil {
            throw DecodingError.dataCorruptedError(forKey: .content, in: c, debugDescription: "survey message without a usable survey")
        }
        if type == .screens, content.screens == nil {
            throw DecodingError.dataCorruptedError(forKey: .content, in: c, debugDescription: "screens message without usable pages")
        }
        if type == .tooltip, (content.tooltipAnchor ?? "").isEmpty {
            throw DecodingError.dataCorruptedError(forKey: .content, in: c, debugDescription: "tooltip message without an anchor")
        }
        self.init(
            id: try c.decode(String.self, forKey: .id),
            type: type,
            priority: c.lenient(Int.self, .priority) ?? 0,
            trigger: try c.decode(InAppTrigger.self, forKey: .trigger),
            reEligibility: try c.decodeIfPresent(InAppReEligibility.self, forKey: .reEligibility) ?? .once,
            expiresAt: c.lenientDate(.expiresAt),
            content: content,
            style: c.lenient(Style.self, .style) ?? Style(),
            decisionId: c.lenient(String.self, .decisionId)
        )
    }
}

extension InAppTrigger: Decodable {
    private enum CodingKeys: String, CodingKey { case type, event, propertyFilters }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "session_start": self = .sessionStart
        case "push_open": self = .pushOpen
        case "event":
            self = .event(
                name: try c.decode(String.self, forKey: .event),
                // An unknown operator fails the whole message: it cannot be evaluated safely.
                propertyFilters: try c.decodeIfPresent([PropertyFilter].self, forKey: .propertyFilters) ?? []
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown trigger \(type)")
        }
    }
}

extension PropertyFilter: Decodable {
    private enum CodingKeys: String, CodingKey { case key, op, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawOp = try c.decode(String.self, forKey: .op)
        guard let op = Operator(rawValue: rawOp) else {
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "Unknown operator \(rawOp)")
        }
        self.init(
            key: try c.decode(String.self, forKey: .key),
            op: op,
            value: c.lenient(HeraldValue.self, .value) ?? .null
        )
    }
}

extension InAppReEligibility: Decodable {
    private enum CodingKeys: String, CodingKey { case mode, hours }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try c.decode(String.self, forKey: .mode)
        switch mode {
        case "once": self = .once
        case "after_hours": self = .afterHours(try c.decode(Double.self, forKey: .hours))
        default:
            throw DecodingError.dataCorruptedError(forKey: .mode, in: c, debugDescription: "Unknown mode \(mode)")
        }
    }
}

extension InAppMessage.Content: Decodable {
    private enum CodingKeys: String, CodingKey {
        case header, body, imageUrl, buttons, html, slideFrom, dismissAfterSeconds, videoUrl, videoPosterUrl, credit, survey,
            screens, tooltip
    }
    private enum TooltipKeys: String, CodingKey { case anchor }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let buttons = (c.lenient([Lossy<InAppMessage.Button>].self, .buttons) ?? []).compactMap(\.value)
        self.init(
            header: c.lenient(String.self, .header),
            body: c.lenient(String.self, .body),
            imageUrl: c.lenientURL(.imageUrl),
            buttons: buttons,
            html: c.lenient(String.self, .html),
            slideFrom: c.lenient(String.self, .slideFrom).flatMap(InAppMessage.SlideFrom.init(rawValue:)),
            dismissAfterSeconds: c.lenient(Double.self, .dismissAfterSeconds),
            videoUrl: c.lenientURL(.videoUrl),
            videoPosterUrl: c.lenientURL(.videoPosterUrl),
            credit: c.lenient(MediaCredit.self, .credit),
            survey: c.lenient(InAppSurvey.self, .survey),
            screens: c.lenient(InAppScreens.self, .screens),
            tooltipAnchor: (try? c.nestedContainer(keyedBy: TooltipKeys.self, forKey: .tooltip))?.lenient(String.self, .anchor)
        )
    }
}

/// Strict: an unknown question type, or a choice question without choices, voids the survey (it can't be shown).
extension InAppSurvey: Decodable {
    private enum CodingKeys: String, CodingKey { case id, key, questions, thankYou }
    private enum QuestionKeys: String, CodingKey { case key, type, prompt, choices }
    private enum ThankYouKeys: String, CodingKey { case title, body }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var list = try c.nestedUnkeyedContainer(forKey: .questions)
        var questions: [Question] = []
        while !list.isAtEnd {
            let q = try list.nestedContainer(keyedBy: QuestionKeys.self)
            let rawType = try q.decode(String.self, forKey: .type)
            guard let type = QuestionType(rawValue: rawType) else {
                throw DecodingError.dataCorruptedError(forKey: .type, in: q, debugDescription: "Unknown question type \(rawType)")
            }
            let choices = try q.decodeIfPresent([String].self, forKey: .choices) ?? []
            if (type == .singleChoice || type == .multipleChoice) && choices.count < 2 {
                throw DecodingError.dataCorruptedError(forKey: .choices, in: q, debugDescription: "Choice question without choices")
            }
            questions.append(Question(
                key: try q.decode(String.self, forKey: .key), type: type, prompt: try q.decode(String.self, forKey: .prompt),
                choices: choices
            ))
        }
        if questions.isEmpty {
            throw DecodingError.dataCorruptedError(forKey: .questions, in: c, debugDescription: "Survey without questions")
        }
        let thanks = try? c.nestedContainer(keyedBy: ThankYouKeys.self, forKey: .thankYou)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            key: try c.decode(String.self, forKey: .key),
            questions: questions,
            thankYou: (thanks?.lenient(String.self, .title)).map { ThankYou(title: $0, body: thanks?.lenient(String.self, .body)) }
        )
    }
}

/// Strict: an unknown button action, a deep link button without a URL or no pages voids the screens.
extension InAppScreens: Decodable {
    private enum CodingKeys: String, CodingKey { case id, pages, skippable }
    private enum PageKeys: String, CodingKey { case imageUrl, title, body, buttons }
    private enum ButtonKeys: String, CodingKey { case id, text, action }
    private enum ActionKeys: String, CodingKey { case type, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var list = try c.nestedUnkeyedContainer(forKey: .pages)
        var pages: [Page] = []
        while !list.isAtEnd {
            let p = try list.nestedContainer(keyedBy: PageKeys.self)
            var buttons: [Button] = []
            if var b = try? p.nestedUnkeyedContainer(forKey: .buttons) {
                while !b.isAtEnd {
                    let button = try b.nestedContainer(keyedBy: ButtonKeys.self)
                    let a = try button.nestedContainer(keyedBy: ActionKeys.self, forKey: .action)
                    let rawAction = try a.decode(String.self, forKey: .type)
                    guard let action = Action(rawValue: rawAction) else {
                        throw DecodingError.dataCorruptedError(forKey: .type, in: a, debugDescription: "Unknown action \(rawAction)")
                    }
                    let url = a.lenientURL(.value)
                    if action == .deeplink, url == nil {
                        throw DecodingError.dataCorruptedError(forKey: .value, in: a, debugDescription: "Deep link button without a URL")
                    }
                    buttons.append(Button(
                        id: try button.decode(String.self, forKey: .id), text: try button.decode(String.self, forKey: .text),
                        action: action, url: url
                    ))
                }
            }
            pages.append(Page(
                imageUrl: p.lenientURL(.imageUrl), title: try p.decode(String.self, forKey: .title),
                body: p.lenient(String.self, .body), buttons: buttons
            ))
        }
        if pages.isEmpty {
            throw DecodingError.dataCorruptedError(forKey: .pages, in: c, debugDescription: "Screens without pages")
        }
        self.init(id: try c.decode(String.self, forKey: .id), pages: pages, skippable: c.lenient(Bool.self, .skippable) ?? false)
    }
}

extension InAppMessage.Button: Decodable {
    private enum CodingKeys: String, CodingKey { case id, text, action }
    private enum ActionKeys: String, CodingKey { case type, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        var action = InAppMessage.ButtonAction.close
        if let a = try? c.nestedContainer(keyedBy: ActionKeys.self, forKey: .action) {
            let type = a.lenient(String.self, .type)
            switch (type, a.lenientURL(.value)) {
            case ("deeplink", let url?): action = .deeplink(url)
            case ("url", let url?): action = .url(url)
            case ("close", _): break
            default: Log.debug("In-app button \(id): action \(type ?? "missing") without a usable URL; treated as close")
            }
        }
        self.init(id: id, text: try c.decode(String.self, forKey: .text), action: action)
    }
}

extension InAppMessage.Style: Decodable {
    private enum CodingKeys: String, CodingKey {
        case backgroundColor, textColor, buttonColor, buttonTextColor, cornerRadius
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            backgroundColor: c.lenient(String.self, .backgroundColor),
            textColor: c.lenient(String.self, .textColor),
            buttonColor: c.lenient(String.self, .buttonColor),
            buttonTextColor: c.lenient(String.self, .buttonTextColor),
            cornerRadius: c.lenient(Double.self, .cornerRadius)
        )
    }
}

/// Decodes an array element without failing the array: malformed items become nil.
struct Lossy<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        do {
            value = try T(from: decoder)
        } catch {
            Log.warning("Skipping malformed \(T.self): \(error)")
            value = nil
        }
    }
}
