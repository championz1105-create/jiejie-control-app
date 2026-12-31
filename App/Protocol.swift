import Foundation

/// Wire protocol v3 between this app and our own cloud endpoint.
/// Control/state stay JSON text; frames and screenshot payloads travel
/// as binary WebSocket messages: 4-byte big-endian header length, a
/// JSON header, then raw JPEG/PNG bytes (no base64 +33% tax).
///
/// Cloud -> app:
///   {"id":"1","type":"screenshot"}                      scaled JPEG (default)
///   {"id":"1","type":"screenshot","quality":"full"}     original-size PNG
///   {"id":"2","type":"tap","x":0.5,"y":0.5}
///   {"id":"3","type":"swipe","x":0.5,"y":0.8,"x2":0.5,"y2":0.3,"durationMs":400}
///   {"id":"4","type":"type","text":"hello"}
///   {"id":"5","type":"open","bundleId":"com.ss.iphone.ugc.Aweme"}
///   {"id":"6","type":"calibrate","icons":[{bundleId,x,y,w,h}...]}
///   {"id":"7","type":"longpress","x":0.5,"y":0.5,"durationMs":600}
///   {"id":"8","type":"doubletap","x":0.5,"y":0.5}
///   {"id":"9","type":"screenshot","crop":{"x":0.1,"y":0.2,"w":0.5,"h":0.3}}
///        local zoom: that region only, native resolution JPEG.
///        home-screen icon rects (normalized) for Douyin/X/Xiaohongshu/Muse only;
///        the app fingerprints each rect from the current frame and later
///        refuses home-screen taps anywhere else (and cuts control).
///
/// App -> cloud:
///   binary result: header {"id":"1","type":"result","ok":true,
///    "foregroundBundleId":"...","payload":"jpeg","timingsMs":{...}}
///    + raw bytes. Results without a payload stay JSON text.
///   {"id":"2","type":"result","ok":false,"error":"control_off"}
///   binary frame: header {"type":"frame","seq":N,"foregroundBundleId":"..."}
///    + raw JPEG. One unacked frame at a time (cloud replies
///    {"type":"frame_ack","seq":N}); a newer frame replaces any unsent
///    older one, so a slow link never builds a stale queue. Only
///    changed pictures are pushed; the cloud keeps just the newest.
///   {"type":"state","sharing":true,"control":false,
///    "inputReady":true,"ready":true,"frameAgeSeconds":0.4}
///   {"type":"hello","protocol":3,"sharing":false,"control":false}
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
    /// "full" = original-size PNG; anything else = scaled JPEG.
    let quality: String?
    let icons: [IconRect]?
    let crop: CropRect?
}

/// Normalized screenshot crop rectangle (local zoom).
struct CropRect: Codable, Sendable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

/// One calibrated home-screen icon rectangle, normalized coordinates.
struct IconRect: Codable, Sendable {
    let bundleId: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct CommandResult: Sendable {
    let id: String
    let type: String = "result"
    let ok: Bool
    let error: String?
    let foregroundBundleId: String?
    /// Underlying error type for unmapped failures (diagnosis only).
    let detail: String?
    /// Raw screenshot bytes; sent as a binary WS payload, never base64.
    let screenshotData: Data?
    let screenshotIsJPEG: Bool
    /// Per-phase timings (foreground/capture/device/total, ms) so the
    /// sister side can see where latency actually sits.
    var timingsMs: [String: Int] = [:]

    init(id: String, ok: Bool, error: String? = nil,
         foregroundBundleId: String? = nil, detail: String? = nil,
         screenshotPNG: Data? = nil, screenshotJPEG: Data? = nil) {
        self.id = id
        self.ok = ok
        self.error = error
        self.foregroundBundleId = foregroundBundleId
        self.detail = detail
        self.screenshotData = screenshotJPEG ?? screenshotPNG
        self.screenshotIsJPEG = screenshotJPEG != nil
    }
}

/// One pushed sharing frame (newest only in the cloud). The
/// fingerprint is committed as "pushed" only after the cloud acks
/// this seq, so a dropped send is retried instead of deduped away.
struct SharingFrame: Sendable {
    let foregroundBundleId: String
    let jpeg: Data
    let fingerprint: [UInt8]
    let sharp: Bool
}

/// Binary envelope: 4-byte BE header length + JSON header + payload.
enum BinaryEnvelope {
    static func encode(header: [String: Any], payload: Data) -> Data? {
        guard let head = try? JSONSerialization.data(withJSONObject: header),
              head.count < 65536 else { return nil }
        var out = Data()
        var len = UInt32(head.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(head)
        out.append(payload)
        return out
    }
}

/// The only hosts this app will ever talk to (token-leak lock): the
/// cloud relay and the heartbeat state box, both ours. A changed URL
/// field cannot redirect tokens or frames anywhere else.
enum LockedHosts {
    static let cloud = "jiejie-control.broken-wood-ba73.workers.dev"
    static let stateBox = "jiejie-lock.broken-wood-ba73.workers.dev"
    static let cloudURL = "wss://\(cloud)/jiejie"
    static let stateBoxURL = "https://\(stateBox)"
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
    let appVersion: String?
    let frameAckRttMs: Int?
    let reconnects: Int?

    init(type: String, sharing: Bool, control: Bool, protocol: Int? = nil,
         diagnostics: DeviceDiagnostics? = nil,
         frameAckRttMs: Int? = nil, reconnects: Int? = nil) {
        self.type = type
        self.sharing = sharing
        self.control = control
        self.protocol = `protocol`
        self.inputReady = diagnostics?.inputReady
        self.ready = diagnostics?.ready
        self.frameAgeSeconds = diagnostics?.frameAgeSeconds
        self.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        self.frameAckRttMs = frameAckRttMs
        self.reconnects = reconnects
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
