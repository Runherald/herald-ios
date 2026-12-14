import CoreLocation
import Foundation
import HeraldSDK
import os

extension Herald {
    /// Starts monitoring the app's geofences (Settings > Geofences in the console). Crossing one sends a `track`
    /// event `$geofence_enter` or `$geofence_exit` with `geofence_id` and `geofence_name`.
    ///
    /// Call it at every launch, after `Herald.configure`, once the app holds "Always" location permission. The SDK
    /// never asks for permission and reads no location before this call. It downloads the app's whole geofence list
    /// (no location is sent to choose regions) and monitors the 20 nearest, re-picked on significant location change
    /// when the app has more. Without "Always" permission it does nothing. The console's "Geofences" SDK setting can
    /// turn monitoring off for every device.
    public func enableGeofences() {
        Task { @MainActor in GeofenceMonitor.shared.enable(self) }
    }

    /// Stops monitoring Herald's geofences until `enableGeofences()` is called again.
    public func disableGeofences() {
        Task { @MainActor in GeofenceMonitor.shared.disable() }
    }
}

/// One geofence from `GET /api/v1/sdk/geofences`.
struct Geofence: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let latitude: Double
    let longitude: Double
    let radiusMeters: Double
}

/// The `data` of a 200: the list, and whether the app's "Geofences" SDK setting is on.
struct GeofenceList: Codable, Equatable, Sendable {
    let enabled: Bool
    let geofences: [Geofence]

    static func decode(_ body: Data) -> GeofenceList? {
        struct Body: Decodable { let data: GeofenceList }
        return (try? JSONDecoder().decode(Body.self, from: body))?.data
    }
}

enum GeofencePicker {
    /// The `limit` geofences whose edge is nearest `location`; in list order when the location is unknown.
    static func nearest(_ geofences: [Geofence], to location: CLLocation?, limit: Int) -> [Geofence] {
        guard let location else { return Array(geofences.prefix(max(limit, 0))) }
        let edge = { (g: Geofence) in
            location.distance(from: CLLocation(latitude: g.latitude, longitude: g.longitude)) - g.radiusMeters
        }
        return Array(geofences.map { ($0, edge($0)) }.sorted { $0.1 < $1.1 }.prefix(max(limit, 0)).map(\.0))
    }

    /// Significant-change updates only help when some geofences don't fit and there is a free slot to re-pick into.
    static func needsLocationUpdates(total: Int, monitored: Int, slots: Int) -> Bool {
        slots > 0 && total > monitored
    }
}

/// One event per geofence per transition per 5 minutes on the device.
enum GeofenceRateLimit {
    static let interval: TimeInterval = 300

    static func allows(_ key: String, at now: Date, last: [String: Date]) -> Bool {
        guard let previous = last[key] else { return true }
        return now.timeIntervalSince(previous) >= interval
    }
}

/// What the module keeps on disk: the last list with its ETag (for offline launches) and the rate limit's times.
struct GeofenceState: Codable {
    var appKey: String
    var etag: String?
    var list: GeofenceList?
    var lastEvents: [String: Date] = [:]

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Herald", isDirectory: true).appendingPathComponent("geofences.json")
    }

    static func load(appKey: String, from url: URL = fileURL) -> GeofenceState {
        guard let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(Self.self, from: data),
            state.appKey == appKey
        else { return GeofenceState(appKey: appKey) }
        return state
    }

    func save(to url: URL = fileURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// The crossing history and list go with the rest of the SDK's data when it is turned off or wiped.
    static func delete(at url: URL = fileURL) {
        try? FileManager.default.removeItem(at: url)
    }
}

@MainActor
final class GeofenceMonitor: NSObject, CLLocationManagerDelegate {
    static let shared = GeofenceMonitor()
    static let prefix = "herald:"
    /// iOS monitors at most 20 regions per app, the app's own included.
    static let regionLimit = 20
    nonisolated private static let log = Logger(subsystem: "com.herald.sdk", category: "HeraldGeofence")

    private var manager: CLLocationManager?
    private var herald: Herald?
    private var state: GeofenceState?

    func enable(_ herald: Herald) {
        guard let configuration = herald.configuration else {
            return Self.log.error("enableGeofences: call Herald.configure first")
        }
        guard herald.isEnabled else { return forget() }
        let manager = self.manager ?? CLLocationManager()
        guard manager.authorizationStatus == .authorizedAlways else {
            return Self.log.warning("enableGeofences: needs Always location permission, which the app must request")
        }
        self.manager = manager
        self.herald = herald
        manager.delegate = self
        var state = GeofenceState.load(appKey: configuration.appKey)
        self.state = state
        if let list = state.list { apply(list) }
        var request = URLRequest(url: configuration.endpoint.appendingPathComponent("api/v1/sdk/geofences"))
        request.setValue(configuration.appKey, forHTTPHeaderField: "x-herald-app-key")
        if let etag = state.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        Task {
            // A network error or any status but 200 keeps the cached list.
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                (response as? HTTPURLResponse)?.statusCode == 200, let list = GeofenceList.decode(data),
                self.manager != nil
            else { return }
            state.etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
            state.list = list
            state.lastEvents = self.state?.lastEvents ?? [:]
            self.state = state
            state.save()
            self.apply(list)
        }
    }

    /// Works on a fresh launch too: iOS keeps the regions from earlier launches, so a new manager can stop them.
    func disable() {
        stopMonitoring(manager ?? CLLocationManager())
        manager?.delegate = nil
        manager = nil
    }

    /// The SDK is off (`setEnabled(false)` / `wipeData()`): stop watching and delete what the module stored.
    private func forget() {
        disable()
        state = nil
        GeofenceState.delete()
    }

    private func stopMonitoring(_ manager: CLLocationManager?) {
        guard let manager else { return }
        for region in manager.monitoredRegions where region.identifier.hasPrefix(Self.prefix) {
            manager.stopMonitoring(for: region)
        }
        manager.stopMonitoringSignificantLocationChanges()
    }

    private func apply(_ list: GeofenceList) {
        guard list.enabled else {
            Self.log.info("Geofences are turned off remotely")
            return stopMonitoring(manager)
        }
        pick(near: manager?.location)
    }

    /// Monitors the nearest geofences in the slots the app's own regions leave free.
    private func pick(near location: CLLocation?) {
        // A significant change after setEnabled(false) or wipeData() stops monitoring instead of re-registering.
        guard herald?.isEnabled != false else { return forget() }
        guard let manager, let geofences = state?.list?.geofences else { return }
        let ours = manager.monitoredRegions.filter { $0.identifier.hasPrefix(Self.prefix) }
        let slots = Self.regionLimit - (manager.monitoredRegions.count - ours.count)
        let wanted = GeofencePicker.nearest(geofences, to: location, limit: slots).map { g in
            let region = CLCircularRegion(
                center: CLLocationCoordinate2D(latitude: g.latitude, longitude: g.longitude),
                radius: min(g.radiusMeters, manager.maximumRegionMonitoringDistance), identifier: Self.prefix + g.id)
            region.notifyOnEntry = true
            region.notifyOnExit = true
            return region
        }
        let same = { (a: CLRegion, b: CLCircularRegion) in
            guard let a = a as? CLCircularRegion else { return false }
            return a.identifier == b.identifier && a.radius == b.radius && a.center.latitude == b.center.latitude
                && a.center.longitude == b.center.longitude
        }
        for region in ours where !wanted.contains(where: { same(region, $0) }) { manager.stopMonitoring(for: region) }
        for region in wanted where !ours.contains(where: { same($0, region) }) { manager.startMonitoring(for: region) }
        if GeofencePicker.needsLocationUpdates(total: geofences.count, monitored: wanted.count, slots: slots) {
            manager.startMonitoringSignificantLocationChanges()
        } else {
            manager.stopMonitoringSignificantLocationChanges()
        }
    }

    private func crossed(_ identifier: String, event: String) {
        guard identifier.hasPrefix(Self.prefix), let herald, var state else { return }
        guard herald.isEnabled else { return forget() }
        let id = String(identifier.dropFirst(Self.prefix.count))
        let key = "\(id):\(event)"
        let now = Date()
        guard GeofenceRateLimit.allows(key, at: now, last: state.lastEvents) else { return }
        state.lastEvents = state.lastEvents.filter { now.timeIntervalSince($0.value) < GeofenceRateLimit.interval }
        state.lastEvents[key] = now
        self.state = state
        state.save()
        let name = state.list?.geofences.first { $0.id == id }?.name ?? ""
        herald.track(event, properties: ["geofence_id": .string(id), "geofence_name": .string(name)])
        herald.flush()
    }

    // The manager is created on the main thread, so its callbacks arrive there.

    nonisolated func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        let identifier = region.identifier
        MainActor.assumeIsolated { crossed(identifier, event: "$geofence_enter") }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        let identifier = region.identifier
        MainActor.assumeIsolated { crossed(identifier, event: "$geofence_exit") }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated { pick(near: locations.last) }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error
    ) {
        Self.log.error("Geofence monitoring failed for \(region?.identifier ?? "?"): \(error.localizedDescription)")
    }
}
