import Foundation

/// The device layer: screenshot + HID input + app launch, reached through
/// the phone's own developer services over the 10.7.0.1 loopback route
/// (external loopback VPN, e.g. sing-box; this app ships no tunnel
/// extension and needs no Network Extension entitlement).
///
/// Concrete implementation: BridgeDeviceController (adapted from the
/// audited upstream skeleton). UnavailableDeviceController below is a
/// loud-failing fallback, never used in the shipped wiring.
@MainActor
protocol DeviceController: AnyObject {
    /// Foreground bundle id, only if known within maxAgeSeconds.
    /// Throws (fail closed) when unknown, unconfigured or stale.
    func foregroundBundleId(maxAgeSeconds: Double) async throws -> String
    func screenshotPNG() async throws -> Data
    func tap(x: Double, y: Double) async throws
    func swipe(x: Double, y: Double, x2: Double, y2: Double, durationMs: Int) async throws
    func typeText(_ text: String) async throws
    func openApp(bundleId: String) async throws
}

final class UnavailableDeviceController: DeviceController {
    func foregroundBundleId(maxAgeSeconds: Double) async throws -> String { throw CommandError.deviceUnavailable }
    func screenshotPNG() async throws -> Data { throw CommandError.deviceUnavailable }
    func tap(x: Double, y: Double) async throws { throw CommandError.deviceUnavailable }
    func swipe(x: Double, y: Double, x2: Double, y2: Double, durationMs: Int) async throws {
        throw CommandError.deviceUnavailable
    }
    func typeText(_ text: String) async throws { throw CommandError.deviceUnavailable }
    func openApp(bundleId: String) async throws { throw CommandError.deviceUnavailable }
}
