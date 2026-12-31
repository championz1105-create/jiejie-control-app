import Foundation

/// Wire protocol between this app and our own cloud endpoint (WSS, JSON text frames).
///
/// Cloud -> app:
///   {"id":"1","type":"screenshot"}
///   {"id":"2","type":"tap","x":0.5,"y":0.5}
///   {"id":"3","type":"swipe","x":0.5,"y":0.8,"x2":0.5,"y2":0.3,"durationMs":400}
///   {"id":"4","type":"type","text":"hello"}
///   {"id":"5","type":"open","bundleId":"com.ss.iphone.ugc.Aweme"}
///
/// App -> cloud:
///   {"id":"1","type":"result","ok":true,"foregroundBundleId":"...","screenshotPNGBase64":"..."}
///   {"id":"2","type":"result","ok":false,"error":"control_off"}
///   {"type":"state","sharing":true,"control":false}
///   {"type":"hello","protocol":1,"sharing":false,"control":false}
///
/// Coordinates are normalized [0,1), origin top-left.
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
}

struct CommandResult: Encodable, Sendable {
    let id: String
    let type: String = "result"
    let ok: Bool
    let error: String?
    let foregroundBundleId: String?
    let screenshotPNGBase64: String?

    init(id: String, ok: Bool, error: String? = nil,
         foregroundBundleId: String? = nil, screenshotPNG: Data? = nil) {
        self.id = id
        self.ok = ok
        self.error = error
        self.foregroundBundleId = foregroundBundleId
        self.screenshotPNGBase64 = screenshotPNG?.base64EncodedString()
    }
}

struct StateEvent: Encodable, Sendable {
    let type: String
    let sharing: Bool
    let control: Bool
    let `protocol`: Int?

    init(type: String, sharing: Bool, control: Bool, protocol: Int? = nil) {
        self.type = type
        self.sharing = sharing
        self.control = control
        self.protocol = `protocol`
    }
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
    case cancelled = "cancelled"
}
