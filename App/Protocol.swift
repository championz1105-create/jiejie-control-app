import Foundation

/// Wire protocol between this app and our own cloud endpoint (WSS, JSON text frames).
///
/// Cloud -> app:
///   {"id":"1","type":"screenshot"}                      scaled JPEG (default)
///   {"id":"1","type":"screenshot","quality":"full"}     original-size PNG
///   {"id":"2","type":"tap","x":0.5,"y":0.5}
///   {"id":"3","type":"swipe","x":0.5,"y":0.8,"x2":0.5,"y2":0.3,"durationMs":400}
///   {"id":"4","type":"type","text":"hello"}
///   {"id":"5","type":"open","bundleId":"com.ss.iphone.ugc.Aweme"}
///   {"id":"6","type":"calibrate","icons":[{bundleId,x,y,w,h}...]}
///        home-screen icon rects (normalized) for Douyin/X/Xiaohongshu/Muse only;
///        the app fingerprints each rect from the current frame and later
///        refuses home-screen taps anywhere else (and cuts control).
///
/// App -> cloud:
///   {"id":"1","type":"result","ok":true,"foregroundBundleId":"...",
///    "screenshotJPEGBase64":"..."}   (or screenshotPNGBase64 for full)
///   {"id":"2","type":"result","ok":false,"error":"control_off"}
///   {"type":"frame","foregroundBundleId":"...","screenshotJPEGBase64":"..."}
///        pushed at most 1fps while sharing is on, only when the picture
///        changed; the cloud keeps only the newest frame and sister
///        fetches it on demand, so frames do not burn tokens by existing.
///   {"type":"state","sharing":true,"control":false,
///    "inputReady":true,"ready":true,"frameAgeSeconds":0.4}
///   {"type":"hello","protocol":2,"sharing":false,"control":false}
///
/// Coordinates are normalized [0,1], origin top-left.
struct CloudCommand: Decodable, Sendable {
    let id: String
    let type: String
    let x: Double?
    let y: Double?
    let x2: Double?
    let y2: Double?
    let durationMs: Int?
    let text: String?
    let bundleId: String?
    /// "full" = original-size PNG; anything else = 0.5x JPEG q0.85.
    let quality: String?
    let icons: [IconRect]?
}

/// One calibrated home-screen icon rectangle, normalized coordinates.
struct IconRect: Codable, Sendable {
    let bundleId: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct CommandResult: Encodable, Sendable {
    let id: String
    let type: String = "result"
    let ok: Bool
    let error: String?
    let foregroundBundleId: String?
    /// Underlying error type for unmapped failures (diagnosis only).
    let detail: String?
    let screenshotPNGBase64: String?
    let screenshotJPEGBase64: String?

    init(id: String, ok: Bool, error: String? = nil,
         foregroundBundleId: String? = nil, detail: String? = nil,
         screenshotPNG: Data? = nil, screenshotJPEG: Data? = nil) {
        self.id = id
        self.ok = ok
        self.error = error
        self.foregroundBundleId = foregroundBundleId
        self.detail = detail
        self.screenshotPNGBase64 = screenshotPNG?.base64EncodedString()
        self.screenshotJPEGBase64 = screenshotJPEG?.base64EncodedString()
    }
}

/// One pushed sharing frame (newest only in the cloud).
struct FrameEvent: Encodable, Sendable {
    let type: String = "frame"
    let foregroundBundleId: String
    let screenshotJPEGBase64: String
}

struct StateEvent: Encodable, Sendable {
    let type: String
    let sharing: Bool
    let control: Bool
    let `protocol`: Int?
    /// Device diagnostics so sister side can see why input refuses:
    /// HID readiness, overall ready, age of newest frame (seconds).
    let inputReady: Bool?
    let ready: Bool?
    let frameAgeSeconds: Double?

    init(type: String, sharing: Bool, control: Bool, protocol: Int? = nil,
         diagnostics: DeviceDiagnostics? = nil) {
        self.type = type
        self.sharing = sharing
        self.control = control
        self.protocol = `protocol`
        self.inputReady = diagnostics?.inputReady
        self.ready = diagnostics?.ready
        self.frameAgeSeconds = diagnostics?.frameAgeSeconds
    }
}

/// Snapshot of the device layer for state reporting.
struct DeviceDiagnostics: Sendable {
    let inputReady: Bool
    let ready: Bool
    let frameAgeSeconds: Double?
}

enum CommandError: String, Error, Sendable {
    case sharingOff = "sharing_off"
    case controlOff = "control_off"
    case forbiddenApp = "forbidden_app"
    case forbiddenTarget = "forbidden_target"
    /// Foreground app is not Douyin / X / Xiaohongshu / SpringBoard:
    /// tap/swipe/type refused.
    case controlNotAllowedApp = "control_not_allowed_app"
    /// Foreground app is not on the screenshot whitelist (same four
    /// apps): screenshot refused, no frame taken/uploaded.
    case viewNotAllowedApp = "view_not_allowed_app"
    /// `open` target is not on the control allowlist.
    case controlNotAllowedTarget = "control_not_allowed_target"
    case invalidCommand = "invalid_command"
    case invalidCoordinates = "invalid_coordinates"
    case invalidText = "invalid_text"
    case deviceUnavailable = "device_unavailable"
    // Distinct device-layer failures (were all device_unavailable):
    case noSession = "no_session"
    case inputNotReady = "input_not_ready"
    case frameTimeout = "frame_timeout"
    case deliveryContextChanged = "delivery_context_changed"
    case hidSendFailed = "hid_send_failed"
    case cancelled = "cancelled"
    // Distinct foreground-signal failures (were all device_unavailable):
    case stateBoxUnconfigured = "statebox_unconfigured"
    case stateBoxUnreachable = "statebox_unreachable"
    case foregroundStale = "foreground_stale"
    case foregroundUnknown = "foreground_unknown"
    // Home-screen icon gate:
    case homeNotCalibrated = "home_not_calibrated"
    case homeTapBlocked = "home_tap_blocked"
    case homeIconMismatch = "home_icon_mismatch"
    case homeSwipeBlocked = "home_swipe_blocked"
}
