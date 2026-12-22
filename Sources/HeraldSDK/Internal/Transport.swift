import Foundation

/// HTTP seam: production uses URLSession, tests inject a fake.
protocol HeraldTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: HeraldTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// How a batch response is handled.
enum BatchOutcome: Equatable {
    case accepted
    /// Herald refused the batch itself (400, 401, 413, 422): drop it. Except a 401: a refused app key
    /// stops sending until the next launch, and an identified batch waits for `setUserToken`.
    case rejected(status: Int)
    /// Anything else (408, 429, 5xx, a network error, a Wi-Fi sign-in page, a proxy's 403 or 404): keep the batch and retry after `delay` seconds.
    case retry(delay: TimeInterval)
}

enum Backoff {
    static let base: TimeInterval = 1
    static let cap: TimeInterval = 300

    /// Exponential backoff with jitter: attempt 1 → 0.5–1 s, 2 → 1–2 s, … capped at 300 s.
    /// `random` is in 0...1; the delay is `exp * (0.5 + 0.5 * random)`.
    static func delay(attempt: Int, random: Double) -> TimeInterval {
        let exponent = min(max(attempt - 1, 0), 20)
        let full = min(cap, base * pow(2, Double(exponent)))
        return full * (0.5 + 0.5 * min(max(random, 0), 1))
    }

    /// Seconds from a `Retry-After` header (delta-seconds or HTTP date), else the body's `retryAfterSeconds`.
    static func retryAfter(_ response: HTTPURLResponse, body: Data, now: Date) -> TimeInterval? {
        if let header = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) {
            if let seconds = TimeInterval(header), seconds >= 0 { return min(seconds, 3600) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: header) { return min(max(date.timeIntervalSince(now), 0), 3600) }
        }
        if let object = try? JSONDecoder().decode(HeraldValue.self, from: body).objectValue,
            let seconds = object["retryAfterSeconds"]?.numberValue, seconds >= 0
        {
            return min(seconds, 3600)
        }
        return nil
    }

    /// A 401 whose body is the server's `{"error":"Invalid app key"}` (src/lib/sdk/auth.ts).
    static func isAppKeyRejection(_ body: Data) -> Bool {
        (try? JSONDecoder().decode(HeraldValue.self, from: body))?.objectValue?["error"]?.stringValue == "Invalid app key"
    }

    /// Whether a 2xx body is Herald's (`{"data":{…}}`).
    static func isHeraldAnswer(_ body: Data) -> Bool {
        (try? JSONDecoder().decode(HeraldValue.self, from: body))?.objectValue?["data"]?.objectValue != nil
    }

    /// The `rejected` entries of an accepted batch's response: each event's position in the batch and a log line.
    /// The server kept the rest of the batch, and a rejected event is never retried.
    static func rejectedEvents(_ body: Data) -> [(index: Int, line: String)] {
        let data = (try? JSONDecoder().decode(HeraldValue.self, from: body))?.objectValue?["data"]?.objectValue
        return (data?["rejected"]?.arrayValue ?? []).compactMap(\.objectValue).map { r in
            // Int(exactly:) never traps on a huge, fractional or non-finite index from a bad reply.
            let index = r["index"]?.numberValue.flatMap { Int(exactly: $0) } ?? -1
            let id = r["id"]?.stringValue ?? "#\(index)"
            return (index, "\(id): \(r["reason"]?.stringValue ?? "?") (\(r["detail"]?.stringValue ?? ""))")
        }
    }

    static func outcome(status: Int, response: HTTPURLResponse, body: Data, attempt: Int, random: Double, now: Date)
        -> BatchOutcome
    {
        switch status {
        // Herald's answer, not a sign-in page's 200: only that takes the events off the queue.
        case 200..<300 where isHeraldAnswer(body):
            return .accepted
        case 400, 401, 413, 422:
            return .rejected(status: status)
        default:
            let backoff = delay(attempt: attempt, random: random)
            return .retry(delay: retryAfter(response, body: body, now: now) ?? backoff)
        }
    }
}

/// `GET /api/v1/sdk/messages` response body (`{ "data": { … } }`). Malformed items are skipped.
struct MessagesPayload {
    var syncedAt: Date?
    var contentCards: [ContentCard]
    var inAppMessages: [InAppMessage]
    var banners: [Banner] = []
    /// Experience key → the person's variant; a malformed entry is skipped. Nil when the body has no `experiences`
    /// (an older server or the TypeScript route): the cached values stay.
    var experiences: [String: ExperienceVariant]?

    static let empty = MessagesPayload(syncedAt: nil, contentCards: [], inAppMessages: [])

    static func decode(_ data: Data) throws -> MessagesPayload {
        try JSONDecoder().decode(Envelope.self, from: data).data.payload
    }

    private struct Envelope: Decodable { let data: Body }

    private struct Body: Decodable {
        let payload: MessagesPayload

        private enum CodingKeys: String, CodingKey { case syncedAt, contentCards, inAppMessages, banners, experiences }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            payload = MessagesPayload(
                syncedAt: c.lenientDate(.syncedAt),
                contentCards: (c.lenient([Lossy<ContentCard>].self, .contentCards) ?? []).compactMap(\.value),
                inAppMessages: (c.lenient([Lossy<InAppMessage>].self, .inAppMessages) ?? []).compactMap(\.value),
                banners: (c.lenient([Lossy<Banner>].self, .banners) ?? []).compactMap(\.value),
                experiences: c.lenient([String: Lossy<ExperienceVariant>].self, .experiences)?.compactMapValues(\.value)
            )
        }
    }
}

/// One experience as the server assigned it: `{ "variant": "B", "value": { … } }`.
struct ExperienceVariant: Codable, Equatable, Sendable {
    let variant: String
    let value: [String: HeraldValue]
}
