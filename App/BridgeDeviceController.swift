import CellUse
import CellUseRuntime
import Combine
import DeviceHubClient
import DeviceHubCore
import DeviceHubLive
import DeviceHubMedia
import DeviceHubTransport
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Real device layer, adapted from the audited upstream skeleton
/// (JuanQuenga/skydive-ios @1045601, Apache-2.0; DeviceHub/idevice pinned
/// in Vendor/skydive-ios/dependencies.json, see SECURITY-AUDIT.md).
///
/// - Pairing / discovery / session: CellUseConnection, pairing record in
///   the native Keychain vault, route via the EXTERNAL loopback VPN
///   (10.7.0.1). No tunnel extension, no Network Extension entitlement.
/// - Screenshot: newest frame from the paired screenshot service.
/// - Tap / swipe / type: HID injection via PhoneInputDelivery +
///   CellUseRuntime.nativeCommand, coordinates normalized [0,1).
/// - Open app: fixed-target quick launch only (Douyin / X / Xiaohongshu,
///   patched in Vendor Patches/quick-launch.rs; no caller-supplied bundle
///   id reaches Rust) and Home button for SpringBoard. Anything else is
///   refused here too, on top of CommandExecutor's allowlist.
/// - Foreground app: the upstream stack cannot identify it, so it comes
///   from our existing Shortcuts heartbeat state box (StateBoxForeground),
///   fail-closed when unconfigured or stale.
/// - Diagnostics: upstream default recorder is in-memory only, uploader
///   throws, persistence is a no-op. No diagnostic upload is connected.
@MainActor
final class BridgeDeviceController: ObservableObject, DeviceController {
    @Published private(set) var statusLine = "手机还没连"
    @Published private(set) var pairingCode: String?
    @Published private(set) var ready = false
    @Published private(set) var deviceChoices: [(id: String, name: String)] = []
    @Published private(set) var isPairing = false
    /// AppModel uses this to hold background keep-alive during pairing
    /// independently of the sharing/control gates.
    var onPairingChange: ((Bool) -> Void)?

    private var connection: CellUseConnection?
    private var latestFrame: RemoteDisplayFrame?
    private var frameWaiters: [CheckedContinuation<RemoteDisplayFrame, Error>] = []

    // MARK: - Connection lifecycle (driven from the UI, never from cloud)

    func prepareIfNeeded() {
        guard connection == nil else { return }
        do {
            let conn = try CellUseConnection(
                configuration: .init(
                    appName: "JieJie",
                    pairingService: "com.jiejiecontrol.app.pairing"
                ),
                nativeSessions: try .deviceHubLive(probeScreenshots: true)
            )
            conn.onStateChange = { [weak self] state in self?.apply(state) }
            conn.onFrame = { [weak self] frame in self?.receive(frame) }
            connection = conn
            statusLine = "先开回环软件，再点连接手机"
        } catch {
            statusLine = "连接层起不来，检查回环和开发者模式"
        }
    }

    func connect() {
        prepareIfNeeded()
        pairingCode = nil
        statusLine = "连着…"
        connection?.connect()
    }

    func pair() {
        prepareIfNeeded()
        // Never show a stale code from a previous round: clear it before
        // the new session emits its own code.
        pairingCode = nil
        setPairing(true)
        statusLine = "配对中，去设置-隐私与安全性-开发者模式选 Pair with JieJie"
        connection?.pair()
    }

    private func setPairing(_ on: Bool) {
        guard isPairing != on else { return }
        isPairing = on
        onPairingChange?(on)
    }

    func connect(deviceID: String) {
        deviceChoices = []
        connection?.connect(deviceID: deviceID)
    }

    func disconnect() {
        pairingCode = nil
        setPairing(false)
        ready = false
        latestFrame = nil
        resumeWaiters(throwing: CommandError.deviceUnavailable)
        statusLine = "已断开"
        Task { await connection?.disconnect() }
    }

    /// Sharing gate closed: drop the cached frame so nothing captured
    /// before the cut can be uploaded afterwards.
    func clearFrame() {
        latestFrame = nil
        resumeWaiters(throwing: CommandError.sharingOff)
    }

    private func apply(_ state: PhoneConnectionState) {
        switch state {
        case .idle:
            pairingCode = nil; setPairing(false)
            ready = false; statusLine = "手机还没连"
        case .startingTunnel:
            statusLine = "找手机中…（回环要开着）"
        case .pairingRequired:
            pairingCode = nil; setPairing(false)
            ready = false; statusLine = "还没配对，点配对"
        case .pairing(let code):
            pairingCode = code
            statusLine = "去设置-隐私与安全性-开发者模式，选 Pair with JieJie 输码"
        case .chooseDevice(let devices):
            deviceChoices = devices.map { ($0.id, $0.name) }
            statusLine = "选一台手机"
        case .connecting:
            statusLine = "连手机中…"
        case .checkingReadiness:
            statusLine = "等画面和点按就绪…"
        case .ready:
            ready = true; pairingCode = nil; setPairing(false); statusLine = "手机连上了，能截图能点按"
        case .needsAction(let issue):
            pairingCode = nil; setPairing(false)
            ready = false; statusLine = Self.describe(issue)
        case .stopping:
            pairingCode = nil; setPairing(false)
            ready = false; statusLine = "断开中…"
        }
    }

    private static func describe(_ issue: PhoneSetupIssue) -> String {
        switch issue {
        case .pairing: return "配对没成，重新点配对"
        case .developerMode: return "开发者模式没开，去设置打开"
        case .unlockPhone: return "手机锁着，解锁再连"
        case .prepareServices: return "开发者服务没准备好，插电脑准备一次"
        case .localNetwork: return "本地网络权限没给，去设置允许"
        case .unreachable: return "找不到手机，回环和 Wi-Fi 开着吗"
        case .anotherSession: return "别的控屏会话占着，先关掉"
        case .screenUnavailable: return "画面没来，手机亮着再连"
        case .inputUnavailable: return "点按没就绪，重连"
        case .portraitRequired: return "手机竖着放"
        case .connectionLost: return "连接断了，重连"
        case .tunnel, .incompatibleRuntime, .invalidSelection, .failed:
            return "连不上，检查回环后重连"
        }
    }

    private func receive(_ frame: RemoteDisplayFrame) {
        latestFrame = frame
        resumeWaiters(returning: frame)
    }

    private func resumeWaiters(returning frame: RemoteDisplayFrame) {
        let waiters = frameWaiters; frameWaiters = []
        waiters.forEach { $0.resume(returning: frame) }
    }

    private func resumeWaiters(throwing error: Error) {
        let waiters = frameWaiters; frameWaiters = []
        waiters.forEach { $0.resume(throwing: error) }
    }

    // MARK: - DeviceController

    func foregroundBundleId(maxAgeSeconds: Double) async throws -> String {
        try await StateBoxForeground.currentBundleId(maxAgeSeconds: maxAgeSeconds)
    }

    func screenshotPNG() async throws -> Data {
        let frame = try await freshFrame()
        guard let png = Self.encodePNG(frame) else {
            throw CommandError.deviceUnavailable
        }
        return png
    }

    func tap(x: Double, y: Double) async throws {
        try await deliver(.tap(x: x, y: y))
    }

    func swipe(x: Double, y: Double, x2: Double, y2: Double, durationMs: Int) async throws {
        let duration = min(max(Double(durationMs) / 1000, 0.2), 1.0)
        try await deliver(.swipe(fromX: x, fromY: y, toX: x2, toY: y2, duration: duration))
    }

    func typeText(_ text: String) async throws {
        // Upstream HID typing accepts at most 32 printable ASCII chars
        // per action; chunk longer strings, never replay a chunk.
        var rest = Substring(text)
        while !rest.isEmpty {
            // Control cut mid-typing: stop before the next chunk.
            try Task.checkCancellation()
            let chunk = String(rest.prefix(32))
            rest = rest.dropFirst(chunk.count)
            try await deliver(.typeText(chunk))
        }
    }

    func openApp(bundleId: String) async throws {
        guard let connection, connection.hasSession else {
            throw CommandError.deviceUnavailable
        }
        if bundleId == Allowlist.springboard {
            try await connection.send(.buttonTap(.home))
            return
        }
        // Fixed targets only; the Rust side maps 1/2/3 to the allowlist
        // and accepts no caller-supplied bundle id.
        let target: UInt32
        switch bundleId {
        case Allowlist.douyin: target = 1
        case Allowlist.x: target = 2
        case Allowlist.xiaohongshu: target = 3
        default: throw CommandError.controlNotAllowedTarget
        }
        guard skydive_launch_available() else {
            throw CommandError.deviceUnavailable
        }
        let id = skydive_launch_begin(target)
        guard id != 0 else { throw CommandError.deviceUnavailable }
        defer { _ = skydive_launch_poll(id, true) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            switch skydive_launch_poll(id, false) {
            case 1: return
            case 0: try await Task.sleep(for: .milliseconds(10))
            default: throw CommandError.deviceUnavailable
            }
        }
        throw CommandError.deviceUnavailable
    }

    // MARK: - Internals

    private func freshFrame() async throws -> RemoteDisplayFrame {
        if let frame = latestFrame,
           Date().timeIntervalSince(frame.metadata.receivedAt) <= 2 {
            return frame
        }
        guard connection?.hasSession == true else {
            throw CommandError.deviceUnavailable
        }
        return try await withCheckedThrowingContinuation { cont in
            frameWaiters.append(cont)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self, !self.frameWaiters.isEmpty else { return }
                self.resumeWaiters(throwing: CommandError.deviceUnavailable)
            }
        }
    }

    private func deliver(_ action: PhoneAction) async throws {
        guard let connection, connection.hasSession, connection.inputReady else {
            throw CommandError.deviceUnavailable
        }
        let frame = try await freshFrame()
        let width = frame.image.width
        let height = frame.image.height
        try await PhoneInputDelivery.deliver(action, contextIsValid: { [weak self] in
            guard let self, let latest = self.latestFrame else { return false }
            return latest.image.width == width && latest.image.height == height
                && Date().timeIntervalSince(latest.metadata.receivedAt) <= 5
        }, send: { [weak self] event in
            guard let connection = self?.connection else {
                throw CommandError.deviceUnavailable
            }
            try await connection.send(
                CellUseRuntime.nativeCommand(event, width: width, height: height))
        })
    }

    private static func encodePNG(_ frame: RemoteDisplayFrame) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
                data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, frame.image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
