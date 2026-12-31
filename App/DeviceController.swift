import Foundation

/// The device layer: screenshot + HID input + app launch, reached through
/// the phone's own developer services over the 10.7.0.1 loopback route
/// (external loopback VPN; this app ships no tunnel extension and needs
/// no Network Extension entitlement).
///
/// Concrete implementation: BridgeDeviceController (adapted from the
/// audited upstream skeleton). UnavailableDeviceController below is a
/// loud-failing fallback, never used in the shipped wiring.
@MainActor
protocol DeviceController: AnyObject {
    /// Foreground bundle id, only if known within maxAgeSeconds.
    /// Throws (fail closed) when unknown, unconfigured or stale.
    func foregroundBundleId(maxAgeSeconds: Double) async throws -> String
    /// Like above, but polls briefly for the next heartbeat when stale
    /// （查岗刷新）. Still fails closed on timeout.
    func foregroundBundleIdFresh(maxAgeSeconds: Double) async throws -> String
    /// Single uncached fetch (after-capture switch check for frames).
    func foregroundBundleIdUncached(maxAgeSeconds: Double) async throws -> String
    /// Screenshot bytes. full=false: 0.5x JPEG q0.85 (clear, small, fast).
    /// full=true: original-size PNG (read small text).
    func screenshot(full: Bool) async throws -> (data: Data, isJPEG: Bool)
    /// Newest sharing frame as scaled JPEG, or nil when the picture has
    /// not changed since the last pushed frame (static dedupe). The
    /// caller still gate/foreground-checks before pushing.
    func changedFrameJPEG() async throws -> Data?
    func tap(x: Double, y: Double) async throws
    func swipe(x: Double, y: Double, x2: Double, y2: Double, durationMs: Int) async throws
    func typeText(_ text: String) async throws
    func openApp(bundleId: String) async throws
    /// Fingerprint the given home-screen icon rects (Douyin/X/Xiaohongshu/Muse
    /// only) from the current frame and store the calibration.
    func calibrateHomeIcons(_ icons: [IconRect]) async throws
    /// Home-screen tap gate: returns the bundle id only when (x,y) is
    /// inside a calibrated icon rect AND that rect still looks like the
    /// calibrated icon in a fresh frame. Throws otherwise.
    func verifyHomeIconTap(x: Double, y: Double) async throws -> String
    /// Wait briefly for HID readiness to recover (background drop).
    /// Throws noSession / inputNotReady, fail closed. Callers run this
    /// BEFORE the foreground check so the wait cannot stale it.
    func waitForInputReady() async throws
    var diagnostics: DeviceDiagnostics { get }
}

final class UnavailableDeviceController: DeviceController {
    func foregroundBundleId(maxAgeSeconds: Double) async throws -> String { throw CommandError.deviceUnavailable }
    func foregroundBundleIdFresh(maxAgeSeconds: Double) async throws -> String { throw CommandError.deviceUnavailable }
    func foregroundBundleIdUncached(maxAgeSeconds: Double) async throws -> String { throw CommandError.deviceUnavailable }
    func screenshot(full: Bool) async throws -> (data: Data, isJPEG: Bool) { throw CommandError.deviceUnavailable }
    func changedFrameJPEG() async throws -> Data? { throw CommandError.deviceUnavailable }
    func tap(x: Double, y: Double) async throws { throw CommandError.deviceUnavailable }
    func swipe(x: Double, y: Double, x2: Double, y2: Double, durationMs: Int) async throws {
        throw CommandError.deviceUnavailable
    }
    func typeText(_ text: String) async throws { throw CommandError.deviceUnavailable }
    func openApp(bundleId: String) async throws { throw CommandError.deviceUnavailable }
    func calibrateHomeIcons(_ icons: [IconRect]) async throws { throw CommandError.deviceUnavailable }
    func verifyHomeIconTap(x: Double, y: Double) async throws -> String { throw CommandError.deviceUnavailable }
    func waitForInputReady() async throws { throw CommandError.noSession }
    var diagnostics: DeviceDiagnostics {
        DeviceDiagnostics(inputReady: false, ready: false, frameAgeSeconds: nil)
    }
}
