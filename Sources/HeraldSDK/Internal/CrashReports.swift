import Foundation
import os
#if os(iOS)
import MetricKit
#endif

/// One MetricKit crash or hang, already extracted. Metadata fields are nil when the diagnostic lacks them.
struct DiagnosticReport: Sendable, Equatable {
    var kind: String
    var payload: [String: HeraldValue]
    var build: String?
    var osVersion: String?
    var deviceModel: String?

    /// The `POST /api/v1/sdk/diagnostics` item: no user or device id. Missing metadata comes from the current device.
    func item(device: DeviceInfo, appBinaryName: String?) -> HeraldValue {
        // The server takes 1–100 characters per field.
        func text(_ value: String?) -> HeraldValue {
            let clipped = String((value ?? "").prefix(100))
            return .string(clipped.isEmpty ? "unknown" : clipped)
        }
        return [
            "kind": .string(kind),
            "appVersion": text(device.appVersion),
            "build": text(build ?? device.appBuild),
            "osVersion": text(osVersion ?? device.osVersion),
            "deviceModel": text(deviceModel ?? device.model),
            "appBinaryName": text(appBinaryName),
            "payload": .object(payload),
        ]
    }
}

/// Keeps crash and hang reports in a small file and sends them in chunks; a failed send waits for the next
/// report or launch. File access is synchronous under one lock, so the core can check consent and write with no
/// suspension in between, and `wipe()` can never be undone by a send that was in flight.
final class CrashReports: Sendable {
    static let maxItems = 20
    static let maxBytes = 256 * 1024
    static let maxPending = 50
    /// MetricKit nests levels per stack frame, and Codable decoding, encoding and freeing recurse per level on a
    /// 512 KB stack: a deep report overflowed it (debug builds overflow below 150 levels). 64 keeps the top 30 frames.
    static let maxDepth = 64

    private struct Pending: Codable {
        var id: String
        var item: HeraldValue
    }

    private let fileURL: URL
    private let transport: HeraldTransport
    private let request: URLRequest
    /// Guards the file and whether a send loop is running.
    private let lock = OSAllocatedUnfairLock(initialState: false)

    init(configuration: HeraldConfiguration, fileURL: URL, transport: HeraldTransport) {
        self.fileURL = fileURL
        self.transport = transport
        var request = URLRequest(url: configuration.endpoint.appendingPathComponent("api/v1/sdk/diagnostics"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.appKey, forHTTPHeaderField: "x-herald-app-key")
        self.request = request
    }

    /// Keeps at most the newest 50, and none too large to send.
    func add(_ items: [HeraldValue]) {
        lock.withLock { _ in
            let pending = load() + items.map { Pending(id: UUID().uuidString, item: $0) }.filter { encode([$0]).count <= Self.maxBytes }
            save(Array(pending.suffix(Self.maxPending)))
        }
    }

    func wipe() {
        lock.withLock { _ in try? FileManager.default.removeItem(at: fileURL) }
    }

    /// Sends pending items oldest first, up to 20 (and 256 KB) per request, until one fails or `isEnabled`
    /// turns false (checked before every request; the items are kept).
    func send(isEnabled: @Sendable () async -> Bool) async {
        // The running loop re-reads the file, so it picks up new items.
        let claimed = lock.withLock { sending -> Bool in
            if sending { return false }
            sending = true
            return true
        }
        guard claimed else { return }
        defer { lock.withLock { $0 = false } }
        while true {
            var chunk = Array(lock.withLock { _ in load() }.prefix(Self.maxItems))
            guard !chunk.isEmpty else { return }
            var body = encode(chunk)
            while body.count > Self.maxBytes, chunk.count > 1 {
                chunk = Array(chunk.prefix(chunk.count / 2))
                body = encode(chunk)
            }
            let ids = Set(chunk.map(\.id))
            if body.count > Self.maxBytes {
                Log.warning("Dropped a crash report larger than 256 KB")
                remove(ids)
                continue
            }
            guard await isEnabled() else { return }
            var request = request
            request.httpBody = body
            guard let (_, response) = try? await transport.send(request) else { return }
            switch response.statusCode {
            case 200..<300:
                remove(ids)
            case 401, 408, 429, 500...599:
                return
            default:
                Log.warning("Herald refused crash reports (HTTP \(response.statusCode)); dropping them")
                remove(ids)
            }
        }
    }

    /// A diagnostic's JSON as a report payload. Arrays and objects nested deeper than `maxDepth` are emptied in the
    /// raw bytes, before decoding, because decoding a deep tree is itself what overflows the stack.
    static func payload(json: Data) -> [String: HeraldValue]? {
        var cut = Data()
        var depth = 0
        var inString = false
        var escaped = false
        for byte in json {
            var level = depth
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else {
                switch byte {
                case UInt8(ascii: "\""): inString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                // A bracket belongs to the level around it, so an emptied value keeps both of its brackets.
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    level = depth
                default: break
                }
            }
            if level <= maxDepth { cut.append(byte) }
        }
        return (try? JSONDecoder().decode(HeraldValue.self, from: cut))?.objectValue
    }

    private func encode(_ chunk: [Pending]) -> Data {
        let body: HeraldValue = ["items": .array(chunk.map(\.item))]
        return (try? JSONEncoder().encode(body)) ?? Data()
    }

    private func load() -> [Pending] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([Pending].self, from: data)) ?? []
    }

    private func save(_ pending: [Pending]) {
        do {
            try JSONEncoder().encode(pending).write(to: fileURL, options: .atomic)
        } catch {
            Log.error("Could not save crash reports: \(error.localizedDescription)")
        }
    }

    private func remove(_ ids: Set<String>) {
        lock.withLock { _ in save(load().filter { !ids.contains($0.id) }) }
    }

    /// Subscribes to MetricKit diagnostics (iOS only; a no-op elsewhere).
    static func subscribeToMetricKit(_ herald: Herald) {
        #if os(iOS)
        MetricKitSubscriber.install(herald)
        #endif
    }
}

#if os(iOS)
private final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber, Sendable {
    private static let installed = OSAllocatedUnfairLock<MetricKitSubscriber?>(initialState: nil)
    private let herald: Herald

    private init(herald: Herald) { self.herald = herald }

    static func install(_ herald: Herald) {
        let subscriber = MetricKitSubscriber(herald: herald)
        // MXMetricManager does not keep its subscribers alive.
        installed.withLock { $0 = subscriber }
        MXMetricManager.shared.add(subscriber)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let reports = payloads.flatMap { payload in
            (payload.crashDiagnostics ?? []).compactMap { Self.report("crash", $0) }
                + (payload.hangDiagnostics ?? []).compactMap { Self.report("hang", $0) }
        }
        guard !reports.isEmpty else { return }
        herald.send { core in core.recordDiagnostics(reports) }
    }

    private static func report(_ kind: String, _ diagnostic: MXDiagnostic) -> DiagnosticReport? {
        guard let payload = CrashReports.payload(json: diagnostic.jsonRepresentation()) else { return nil }
        let meta = diagnostic.metaData
        return DiagnosticReport(
            kind: kind, payload: payload, build: meta.applicationBuildVersion, osVersion: meta.osVersion,
            deviceModel: meta.deviceType
        )
    }
}
#endif
