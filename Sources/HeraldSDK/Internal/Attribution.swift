import Foundation
#if canImport(AdServices)
import AdServices
#endif
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif

/// Apple's install attribution inputs, read only when the app set `adivoKey` (the SDK's minimum OS has both APIs).
enum Attribution {
    /// A fresh AdServices token (valid about 24 hours), fetched off the core actor; nil when it fails.
    @Sendable static func token() async -> String? {
        #if canImport(AdServices)
        return await Task.detached(priority: .utility) { try? AAAttribution.attributionToken() }.value
        #else
        return nil
        #endif
    }

    /// App Tracking Transparency is authorized. Read only: the SDK never requests it.
    @Sendable static func trackingAuthorized() -> Bool {
        #if canImport(AppTrackingTransparency)
        return ATTrackingManager.trackingAuthorizationStatus == .authorized
        #else
        return false
        #endif
    }
}
