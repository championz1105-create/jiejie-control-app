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
/// - Open app: fixed-target quick launch only (Douyin / X / Xiaohongshu / Muse,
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
    /// True while a connect/pair attempt or live session exists, so
    /// gate-on auto-connect does not stack attempts.
    @Published private(set) var connectionActive = false
    /// AppModel uses this to hold background keep-alive during pairing
    /// independently of the sharing/control gates.
    var onPairingChange: ((Bool) -> Void)?

    private var connection: CellUseConnection?
    private var latestFrame: RemoteDisplayFrame?
    private var frameWaiters: [UUID: CheckedContinuation<RemoteDisplayFrame, Error>] = [:]
    /// Fingerprint of the last pushed sharing frame (static dedupe).
    private var lastPushedFingerprint: [UInt8]?
    private static let homeIconsDefaultsKey = "home-icons-v1"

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
        connectionActive = true
        statusLine = "连着…"
        connection?.connect()
    }

    /// Gate turned on: connect the phone session if not already
    /// ready/connecting. Pairing is never started automatically.
    func connectIfNeeded() {
        guard !ready, !connectionActive else { return }
        connect()
    }

    func pair() {
        prepareIfNeeded()
        // Never show a stale code from a previous round: clear it before
        // the new session emits its own code.
        pairingCode = nil
        connectionActive = true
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
        connectionActive = false
        ready = false
        latestFrame = nil
        resumeWaiters(throwing: CommandError.noSession)
        statusLine = "已断开"
        Task { await connection?.disconnect() }
    }

    /// Sharing gate closed: drop the cached frame so nothing captured
    /// before the cut can be uploaded afterwards.
    func clearFrame() {
        latestFrame = nil
        lastPushedFingerprint = nil
        resumeWaiters(throwing: CommandError.sharingOff)
    }

    private func apply(_ state: PhoneConnectionState) {
        switch state {
        case .idle:
            pairingCode = nil; setPairing(false); connectionActive = false
            ready = false; statusLine = "手机还没连"
        case .startingTunnel:
            statusLine = "找手机中…（回环要开着）"
        case .pairingRequired:
            pairingCode = nil; setPairing(false); connectionActive = false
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
            pairingCode = nil; setPairing(false); connectionActive = false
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
        let waiters = frameWaiters; frameWaiters = [:]
        waiters.values.forEach { $0.resume(returning: frame) }
    }

    private func resumeWaiters(throwing error: Error) {
        let waiters = frameWaiters; frameWaiters = [:]
        waiters.values.forEach { $0.resume(throwing: error) }
    }

    var diagnostics: DeviceDiagnostics {
        DeviceDiagnostics(
            inputReady: connection?.inputReady ?? false,
            ready: ready,
            frameAgeSeconds: latestFrame.map {
                Date().timeIntervalSince($0.metadata.receivedAt)
            })
    }

    /// HID readiness can drop while the app is backgrounded (user in
    /// Douyin) and come back on its own; the session is kept open
    /// (PhoneConnectionSetup no longer tears it down after first
    /// ready). Wait up to 5s for recovery, fail closed otherwise.
    /// Executor calls this before its foreground check.
    func waitForInputReady() async throws {
        guard let connection, connection.hasSession else {
            throw CommandError.noSession
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !connection.inputReady {
            try Task.checkCancellation()
            guard connection.hasSession else { throw CommandError.noSession }
            guard ContinuousClock.now < deadline else {
                throw CommandError.inputNotReady
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: - DeviceController

    func foregroundBundleId(maxAgeSeconds: Double) async throws -> String {
        try await StateBoxForeground.currentBundleId(maxAgeSeconds: maxAgeSeconds)
    }

    func foregroundBundleIdFresh(maxAgeSeconds: Double) async throws -> String {
        try await StateBoxForeground.waitForFresh(maxAgeSeconds: maxAgeSeconds)
    }

    func foregroundBundleIdUncached(maxAgeSeconds: Double) async throws -> String {
        try await StateBoxForeground.currentBundleId(maxAgeSeconds: maxAgeSeconds,
                                                     allowCache: false)
    }

    func screenshot(full: Bool, crop: CropRect?) async throws -> (data: Data, isJPEG: Bool) {
        let frame = try await freshFrame()
        // Encode off the main actor: JPEG/PNG work must not stall HID
        // delivery or the UI (phone-lag fix). CGImage is immutable.
        let box = ImageBox(frame.image)
        let data = await Task.detached(priority: .userInitiated) {
            if let crop {
                return Self.encodeCropJPEG(box.image, crop: crop)
            }
            return full ? Self.encodePNG(box.image)
                        : Self.encodeScaledJPEG(box.image, scale: 0.5, quality: 0.84)
        }.value
        guard let data else { throw CommandError.deviceUnavailable }
        return (data, crop != nil || !full)
    }

    /// Scaled JPEG of the newest frame at the caller's adaptive
    /// profile, nil when unchanged since the last ACKED frame
    /// (16x16 luma fingerprint). force re-encodes unchanged pictures
    /// for the sharp settle frame. Fingerprint commits on ack only.
    func changedFrameJPEG(scale: Double, quality: Double, force: Bool)
        async throws -> (jpeg: Data, fingerprint: [UInt8])? {
        let frame = try await freshFrame()
        let box = ImageBox(frame.image)
        let last = lastPushedFingerprint
        let result = await Task.detached(priority: .userInitiated) {
            Self.processSharingFrame(box.image, last: last,
                                     scale: scale, quality: quality,
                                     force: force)
        }.value
        guard let print = result.fingerprint else {
            throw CommandError.deviceUnavailable
        }
        guard let jpeg = result.jpeg else { return nil }  // unchanged
        return (jpeg, print)
    }

    func commitPushedFingerprint(_ fingerprint: [UInt8]) {
        lastPushedFingerprint = fingerprint
    }

    private struct SharingFrameResult: Sendable {
        let fingerprint: [UInt8]?
        let jpeg: Data?
    }

    private nonisolated static func processSharingFrame(
        _ image: CGImage, last: [UInt8]?,
        scale: Double, quality: Double, force: Bool
    ) -> SharingFrameResult {
        guard let print = fingerprint(image, side: 16) else {
            return SharingFrameResult(fingerprint: nil, jpeg: nil)
        }
        if !force, let last, meanAbsDiff(last, print) < 1.5 {
            return SharingFrameResult(fingerprint: print, jpeg: nil)
        }
        return SharingFrameResult(
            fingerprint: print,
            jpeg: encodeScaledJPEG(image, scale: scale, quality: quality))
    }

    func tap(x: Double, y: Double) async throws {
        try await deliver(.tap(x: x, y: y))
    }

    func longPress(x: Double, y: Double, durationMs: Int) async throws {
        let hold = min(max(Double(durationMs) / 1000, 0.3), 3.0)
        try await deliverGesture { send in
            try await send(.touch(x: x, y: y, phase: .began))
            try await Task.sleep(for: .seconds(hold))
            try Task.checkCancellation()
            try await send(.touch(x: x, y: y, phase: .ended))
        }
    }

    func doubleTap(x: Double, y: Double) async throws {
        try await deliverGesture { send in
            try await send(.tap(x: x, y: y))
            try await Task.sleep(for: .milliseconds(90))
            try Task.checkCancellation()
            try await send(.tap(x: x, y: y))
        }
    }

    func swipe(x: Double, y: Double, x2: Double, y2: Double, durationMs: Int) async throws {
        // Same 100...2000ms range CommandExecutor allows; no silent
        // re-clamp to a different duration than the caller asked for.
        let duration = min(max(Double(durationMs) / 1000, 0.1), 2.0)
        try await deliver(.swipe(fromX: x, fromY: y, toX: x2, toY: y2, duration: duration),
                          settleVertical: abs(y2 - y) > abs(x2 - x))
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
            throw CommandError.noSession
        }
        if bundleId == Allowlist.springboard {
            do { try await connection.send(.buttonTap(.home)) }
            catch let issue as PhoneSetupIssue where issue == .inputUnavailable {
                throw CommandError.inputNotReady
            } catch is CancellationError { throw CancellationError() }
            catch { throw CommandError.hidSendFailed }
            return
        }
        // Fixed targets only; the Rust side maps 1/2/3/4 to the allowlist
        // and accepts no caller-supplied bundle id.
        let target: UInt32
        switch bundleId {
        case Allowlist.douyin: target = 1
        case Allowlist.x: target = 2
        case Allowlist.xiaohongshu: target = 3
        case Allowlist.muse: target = 4
        default: throw CommandError.controlNotAllowedTarget
        }
        guard skydive_launch_available() else {
            throw CommandError.hidSendFailed
        }
        let id = skydive_launch_begin(target)
        guard id != 0 else { throw CommandError.hidSendFailed }
        defer { _ = skydive_launch_poll(id, true) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            switch skydive_launch_poll(id, false) {
            case 1: return
            case 0: try await Task.sleep(for: .milliseconds(5))
            default: throw CommandError.hidSendFailed
            }
        }
        throw CommandError.hidSendFailed
    }

    // MARK: - Internals

    /// Newest frame, waiting for the next one when the cached frame is
    /// older than maxAge. Viewing paths use 0.75s so the picture sister
    /// sees is never seconds stale; input delivery only needs the
    /// frame dimensions plus its own 5s context check, so it passes 2s
    /// and does not wait on a static screen.
    private func freshFrame(maxAge: Double = 0.75) async throws -> RemoteDisplayFrame {
        if let frame = latestFrame,
           Date().timeIntervalSince(frame.metadata.receivedAt) <= maxAge {
            return frame
        }
        guard connection?.hasSession == true else {
            throw CommandError.noSession
        }
        // Each waiter owns its timeout AND its cancellation: a cut
        // gate wakes the waiter at once instead of hanging to the
        // 3s frame timeout, and one waiter's expiry never kills
        // another waiter's pending frame.
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                frameWaiters[id] = cont
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self,
                          let waiter = self.frameWaiters.removeValue(forKey: id)
                    else { return }
                    waiter.resume(throwing: CommandError.frameTimeout)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self,
                      let waiter = self.frameWaiters.removeValue(forKey: id)
                else { return }
                waiter.resume(throwing: CancellationError())
            }
        }
    }

    /// Bounded custom gesture (long press / double tap) over the same
    /// HID path and context checks as deliver(). Release-all on any
    /// failure or cancellation; never replayed.
    private func deliverGesture(
        _ body: @MainActor (@MainActor (PhoneInputEvent) async throws -> Void) async throws -> Void
    ) async throws {
        guard let connection, connection.hasSession else {
            throw CommandError.noSession
        }
        guard connection.inputReady else { throw CommandError.inputNotReady }
        let frame = try await freshFrame(maxAge: 2)
        let width = frame.image.width
        let height = frame.image.height
        func send(_ event: PhoneInputEvent) async throws {
            guard let connection = self.connection, connection.hasSession else {
                throw CommandError.noSession
            }
            guard let latest = self.latestFrame,
                  latest.image.width == width, latest.image.height == height,
                  Date().timeIntervalSince(latest.metadata.receivedAt) <= 5
            else { throw CommandError.deliveryContextChanged }
            do {
                try await connection.send(
                    CellUseRuntime.nativeCommand(event, width: width, height: height))
            } catch let issue as PhoneSetupIssue where issue == .inputUnavailable {
                throw CommandError.inputNotReady
            } catch let e as CommandError { throw e }
            catch is CancellationError { throw CancellationError() }
            catch { throw CommandError.hidSendFailed }
        }
        do {
            try Task.checkCancellation()
            try await body(send)
        } catch {
            try? await send(.releaseAll)
            throw error
        }
    }

    private func deliver(_ action: PhoneAction, settleVertical: Bool = false) async throws {
        guard let connection, connection.hasSession else {
            throw CommandError.noSession
        }
        guard connection.inputReady else {
            throw CommandError.inputNotReady
        }
        let frame = try await freshFrame(maxAge: 2)
        let width = frame.image.width
        let height = frame.image.height
        do {
            try await PhoneInputDelivery.deliver(action, settleVertical: settleVertical, contextIsValid: { [weak self] in
                guard let self, let latest = self.latestFrame else { return false }
                return latest.image.width == width && latest.image.height == height
                    && Date().timeIntervalSince(latest.metadata.receivedAt) <= 5
            }, send: { [weak self] event in
                guard let connection = self?.connection, connection.hasSession else {
                    throw CommandError.noSession
                }
                do {
                    try await connection.send(
                        CellUseRuntime.nativeCommand(event, width: width, height: height))
                } catch let issue as PhoneSetupIssue where issue == .inputUnavailable {
                    throw CommandError.inputNotReady
                } catch let e as CommandError {
                    throw e
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw CommandError.hidSendFailed
                }
            })
        } catch let failure as PhoneInputDelivery.Failure {
            switch failure {
            case .contextChanged: throw CommandError.deliveryContextChanged
            case .invalidAction: throw CommandError.invalidCommand
            }
        }
    }

    // MARK: - Home-screen icon calibration

    private struct StoredIcon: Codable {
        let rect: IconRect
        let fingerprint: Data  // 12x12 RGBA sample of the icon rect (legacy 8x8 still accepted)
    }

    func calibrateHomeIcons(_ icons: [IconRect]) async throws {
        let allowed: Set<String> = [
            Allowlist.douyin, Allowlist.x, Allowlist.xiaohongshu, Allowlist.muse,
        ]
        func valid(_ icon: IconRect) -> Bool {
            allowed.contains(icon.bundleId)
                && (0...1).contains(icon.x) && (0...1).contains(icon.y)
                && icon.w > 0.02 && icon.w < 0.4 && icon.h > 0.02 && icon.h < 0.4
                && icon.x + icon.w <= 1.01 && icon.y + icon.h <= 1.01
        }
        guard !icons.isEmpty, icons.count <= allowed.count,
              Set(icons.map(\.bundleId)).count == icons.count,
              icons.allSatisfy(valid)
        else { throw CommandError.invalidCoordinates }
        let frame = try await freshFrame()
        // Merge by bundle id: calibrating one icon (e.g. adding Muse)
        // must not erase the icons calibrated earlier. Stored entries
        // are re-validated against the same allowlist/rect rules and
        // dropped if they no longer pass.
        var byBundleId: [String: StoredIcon] = [:]
        if let data = UserDefaults.standard.data(forKey: Self.homeIconsDefaultsKey),
           let existing = try? JSONDecoder().decode([StoredIcon].self, from: data) {
            for entry in existing where valid(entry.rect)
                && (entry.fingerprint.count == 8 * 8 * 4
                    || entry.fingerprint.count == 12 * 12 * 4) {
                byBundleId[entry.rect.bundleId] = entry
            }
        }
        for icon in icons {
            guard let print = Self.rectFingerprint(frame.image, rect: icon) else {
                throw CommandError.deviceUnavailable
            }
            byBundleId[icon.bundleId] = StoredIcon(rect: icon, fingerprint: Data(print))
        }
        let stored = byBundleId.values.sorted { $0.rect.bundleId < $1.rect.bundleId }
        let data = try JSONEncoder().encode(stored)
        UserDefaults.standard.set(data, forKey: Self.homeIconsDefaultsKey)
    }

    func verifyHomeIconTap(x: Double, y: Double) async throws -> String {
        guard let data = UserDefaults.standard.data(forKey: Self.homeIconsDefaultsKey),
              let stored = try? JSONDecoder().decode([StoredIcon].self, from: data),
              !stored.isEmpty
        else { throw CommandError.homeNotCalibrated }
        // Tap must land well inside a calibrated rect (10% margin), so
        // edge taps between icons never count as an icon tap.
        guard let hit = stored.first(where: {
            let r = $0.rect
            return x >= r.x + r.w * 0.1 && x <= r.x + r.w * 0.9
                && y >= r.y + r.h * 0.1 && y <= r.y + r.h * 0.9
        }) else { throw CommandError.homeTapBlocked }
        // Re-check a fresh frame: the icon must still look like itself
        // (moved icons, different page, folder open -> mismatch, refuse).
        let frame = try await freshFrame()
        let side = hit.fingerprint.count == 12 * 12 * 4 ? 12 : 8
        guard let now = Self.rectFingerprint(frame.image, rect: hit.rect, side: side),
              Self.meanAbsDiff([UInt8](hit.fingerprint), now) < 18
        else { throw CommandError.homeIconMismatch }
        return hit.rect.bundleId
    }

    // MARK: - Image helpers

    /// Scaled JPEG at an adaptive profile (scale/quality chosen by
    /// link RTT and motion in WSSClient). Full-size PNG remains
    /// available via quality:"full" for small text.
    private nonisolated static func encodeScaledJPEG(
        _ image: CGImage, scale: Double, quality: Double
    ) -> Data? {
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        return encodeJPEG(scaled, quality: quality)
    }

    /// Local zoom: crop region at native resolution, JPEG q0.92.
    private nonisolated static func encodeCropJPEG(
        _ image: CGImage, crop: CropRect
    ) -> Data? {
        let rect = CGRect(
            x: crop.x * Double(image.width), y: crop.y * Double(image.height),
            width: crop.w * Double(image.width),
            height: crop.h * Double(image.height))
        guard let cropped = image.cropping(to: rect) else { return nil }
        return encodeJPEG(cropped, quality: 0.92)
    }

    private nonisolated static func encodeJPEG(
        _ image: CGImage, quality: Double
    ) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
                data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// side x side luma fingerprint of the whole frame.
    private nonisolated static func fingerprint(_ image: CGImage, side: Int) -> [UInt8]? {
        sample(image, rect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
               side: side)?.enumerated().compactMap { index, value in
            index % 4 == 0 ? value : nil
        }
    }

    /// RGBA fingerprint of a normalized rect (12x12 for new
    /// calibrations; finer sample = fewer false icon matches).
    private nonisolated static func rectFingerprint(
        _ image: CGImage, rect: IconRect, side: Int = 12
    ) -> [UInt8]? {
        let pixelRect = CGRect(
            x: rect.x * Double(image.width), y: rect.y * Double(image.height),
            width: rect.w * Double(image.width), height: rect.h * Double(image.height))
        return sample(image, rect: pixelRect, side: side)
    }

    private nonisolated static func sample(_ image: CGImage, rect: CGRect, side: Int) -> [UInt8]? {
        guard let cropped = image.cropping(to: rect) else { return nil }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? pixels : nil
    }

    private nonisolated static func meanAbsDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var total = 0
        for i in a.indices { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(a.count)
    }

    private nonisolated static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
                data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// CGImage is immutable and thread-safe; this box lets encode work run
/// off the main actor under Swift 6 strict concurrency.
private final class ImageBox: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}
