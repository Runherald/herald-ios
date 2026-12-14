import Foundation

/// The signed-in person's message preferences (`Herald.shared.getPreferences()`): the categories the app shows on
/// its preference page, the channels the app sends on, and what the person turned off. Build your own preference
/// screen from it and change a switch with `setPreference(category:channel:enabled:)`.
public struct HeraldPreferences: Sendable, Equatable, Decodable {
    public struct Category: Sendable, Equatable, Decodable {
        /// The key to pass to `setPreference` (for example "promotions").
        public let key: String
        /// What the person sees, as set in Settings → Messaging limits.
        public let name: String
        public let description: String?
    }

    public struct OptOut: Sendable, Equatable, Decodable {
        /// A category key, or "*" for every category.
        public let category: String
        /// "push", "email", "sms", or "*" for every channel.
        public let channel: String
    }

    public let categories: [Category]
    /// The app's channels: "push", "email" and "sms".
    public let channels: [String]
    public let optOuts: [OptOut]

    /// False when the person turned off this category on this channel, the category everywhere, or the channel.
    /// Pass "*" as the category or channel for a whole-channel or whole-category switch.
    public func isEnabled(category: String, channel: String) -> Bool {
        !optOuts.contains { ($0.category == category || $0.category == "*") && ($0.channel == channel || $0.channel == "*") }
    }

    static func decode(_ data: Data) throws -> HeraldPreferences {
        struct Envelope: Decodable { let data: HeraldPreferences }
        return try JSONDecoder().decode(Envelope.self, from: data).data
    }
}

public enum HeraldPreferencesError: Error, Equatable {
    /// `configure` hasn't run, or too many calls are waiting.
    case notConfigured
    /// No user. Call identify and setUserToken first; the app must use identity verification.
    case notIdentified
    /// Herald answered with this HTTP status (400: unknown category or channel; 401: missing or wrong user token, or identity verification is off).
    case http(Int)
    /// The request didn't reach Herald or got no answer (offline, timeout).
    case network
    /// Herald's answer couldn't be read.
    case invalid
}
