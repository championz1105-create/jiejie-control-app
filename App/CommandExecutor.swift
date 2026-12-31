import Foundation

/// Executes cloud commands under the two gates, the control allowlist
/// and the denylist. Every refusal is explicit; nothing falls through
/// to the device layer.
///
/// Permission model (user-set, 2026-12-30):
/// - Denylist apps (Photos / WeChat / Mail / Wallet / passwords ...):
///   cannot even be viewed. No screenshot, no input, no `open` target.
/// - Allowlist apps (Douyin / X / Xiaohongshu / SpringBoard): the only
///   apps that can be viewed (screenshot) or controlled, and the only
///   `open` targets.
/// - Every other app: neither viewed nor controlled. Screenshot and
///   tap/swipe/type refused. `open` is the one exception to the
///   foreground rule: it may launch an allowlisted app from any
///   foreground (it injects nothing into the current app).
@MainActor
final class CommandExecutor {
    private let gates: Gates
    private let device: DeviceController

    init(gates: Gates, device: DeviceController) {
        self.gates = gates
        self.device = device
    }

    func execute(_ cmd: CloudCommand) async -> CommandResult {
        do {
            switch cmd.type {
            case "screenshot":
                return try await screenshot(cmd)
            case "calibrate":
                return try await calibrate(cmd)
            case "tap", "swipe", "type", "open":
                return try await input(cmd)
            default:
                throw CommandError.invalidCommand
            }
        } catch let e as CommandError {
            return CommandResult(id: cmd.id, ok: false, error: e.rawValue)
        } catch is CancellationError {
            return CommandResult(id: cmd.id, ok: false, error: CommandError.cancelled.rawValue)
        } catch {
            return CommandResult(id: cmd.id, ok: false,
                                 error: CommandError.deviceUnavailable.rawValue,
                                 detail: String(describing: type(of: error)))
        }
    }

    private var screenshotInFlight = false

    /// One sharing frame for the cloud's newest-only slot, or nil when
    /// sharing is off / foreground not viewable / picture unchanged.
    /// Frame-level gate: every push re-checks sharing + foreground
    /// (15s budget); a cut or a switch into a forbidden app stops the
    /// stream instead of leaking frames.
    func nextSharingFrame() async -> FrameEvent? {
        guard gates.sharingOn, !screenshotInFlight else { return nil }
        let generation = gates.sharingGeneration
        guard let fg = try? await device.foregroundBundleId(maxAgeSeconds: 15),
              !Denylist.isForbidden(fg), Allowlist.isControllable(fg)
        else { return nil }
        // After-capture switch check runs concurrently with encode so
        // it adds no serial latency; the 0.7s verdict cache bounds box
        // fetches while the 15s freshness budget still fails closed.
        async let afterFetch = device.foregroundBundleId(maxAgeSeconds: 15)
        let jpeg: Data
        do {
            guard let changed = try await device.changedFrameJPEG() else { return nil }
            jpeg = changed
        } catch { return nil }
        guard gates.sharingOn, gates.sharingGeneration == generation,
              let after = try? await afterFetch,
              !Denylist.isForbidden(after), Allowlist.isControllable(after)
        else { return nil }
        return FrameEvent(foregroundBundleId: after,
                          screenshotJPEGBase64: jpeg.base64EncodedString())
    }

    private func calibrate(_ cmd: CloudCommand) async throws -> CommandResult {
        // Calibration reads the home screen, so it needs the sharing
        // gate (viewing) and a fresh SpringBoard foreground.
        guard gates.sharingOn else { throw CommandError.sharingOff }
        guard let icons = cmd.icons, !icons.isEmpty else {
            throw CommandError.invalidCommand
        }
        let fg = try await device.foregroundBundleIdFresh(maxAgeSeconds: 15)
        guard fg == Allowlist.springboard else {
            throw CommandError.viewNotAllowedApp
        }
        try await device.calibrateHomeIcons(icons)
        return CommandResult(id: cmd.id, ok: true, foregroundBundleId: fg)
    }

    private func screenshot(_ cmd: CloudCommand) async throws -> CommandResult {
        guard gates.sharingOn else { throw CommandError.sharingOff }
        guard !screenshotInFlight else { throw CommandError.deviceUnavailable }
        screenshotInFlight = true
        defer { screenshotInFlight = false }
        let generation = gates.sharingGeneration

        // Check 1: before capture. Screenshots tolerate a 15s signal:
        // the after-capture check below discards the frame if the
        // foreground switched meanwhile, so a looser budget is safe.
        let before = try await device.foregroundBundleIdFresh(maxAgeSeconds: 15)
        guard !Denylist.isForbidden(before) else { throw CommandError.forbiddenApp }
        // Screenshot whitelist: only the four allowlisted apps may be
        // viewed. Everything else is refused before capture.
        guard Allowlist.isControllable(before) else { throw CommandError.viewNotAllowedApp }

        var shot = try await device.screenshot(full: cmd.quality == "full")

        // Check 2: after capture. Gate closed, task cancelled, or the
        // foreground switched into a forbidden app while capturing:
        // the frame is discarded here and never uploaded.
        if Task.isCancelled || !gates.sharingOn || gates.sharingGeneration != generation {
            shot.data.resetBytes(in: 0..<shot.data.count)
            throw CommandError.sharingOff
        }
        let after = try await device.foregroundBundleIdUncached(maxAgeSeconds: 15)
        if Denylist.isForbidden(after) {
            shot.data.resetBytes(in: 0..<shot.data.count)
            throw CommandError.forbiddenApp
        }
        if !Allowlist.isControllable(after) {
            shot.data.resetBytes(in: 0..<shot.data.count)
            throw CommandError.viewNotAllowedApp
        }
        return CommandResult(
            id: cmd.id, ok: true, foregroundBundleId: after,
            screenshotPNG: shot.isJPEG ? nil : shot.data,
            screenshotJPEG: shot.isJPEG ? shot.data : nil)
    }

    private func input(_ cmd: CloudCommand) async throws -> CommandResult {
        guard gates.controlOn else { throw CommandError.controlOff }
        let generation = gates.controlGeneration

        if cmd.type == "open" {
            guard let target = cmd.bundleId, !target.isEmpty else { throw CommandError.invalidCommand }
            guard !Denylist.isForbidden(target) else { throw CommandError.forbiddenTarget }
            // `open` may only ever launch an allowlisted app.
            guard Allowlist.isControllable(target) else { throw CommandError.controlNotAllowedTarget }
        }

        // `open` does not require the foreground to be allowlisted:
        // launching an allowlisted app injects nothing into whatever
        // is currently on screen, and requiring a fresh foreground
        // signal would block opening Douyin/X/Xiaohongshu from the
        // home screen or any other app. Target is still allowlist-only
        // (checked above) and the control gate still applies.
        // tap/swipe/type keep the full foreground check.
        var foreground: String? = nil
        if cmd.type != "open" {
            // HID readiness may drop in background and recover; wait
            // for it BEFORE the foreground check, so waiting can never
            // stale the foreground verdict a tap then lands on.
            try await device.waitForInputReady()
            guard gates.controlOn, gates.controlGeneration == generation,
                  !Task.isCancelled else { throw CommandError.controlOff }
            // Input budget is 10s (a tap cannot be taken back), with
            // 查岗刷新: a stale signal polls for the next heartbeat
            // instead of refusing outright. Timeout fails closed.
            let fg = try await device.foregroundBundleIdFresh(maxAgeSeconds: 10)
            guard !Denylist.isForbidden(fg) else { throw CommandError.forbiddenApp }
            guard Allowlist.isControllable(fg) else { throw CommandError.controlNotAllowedApp }
            foreground = fg
            guard gates.controlOn else { throw CommandError.controlOff }
        }
        // Control switched off (or this task cancelled) while checking:
        // the input must not reach the device layer at all.
        guard gates.controlOn, gates.controlGeneration == generation,
              !Task.isCancelled else { throw CommandError.controlOff }

        switch cmd.type {
        case "tap":
            let (x, y) = try coords(cmd.x, cmd.y)
            if foreground == Allowlist.springboard {
                // Home screen: tap only calibrated Douyin/X/Xiaohongshu
                // icons, re-verified against a fresh frame. Anything
                // else is refused AND cuts the control gate, so a
                // mis-aimed tap cannot be retried into another app.
                do {
                    _ = try await device.verifyHomeIconTap(x: x, y: y)
                } catch {
                    gates.setControl(false)
                    throw error
                }
            }
            try await device.tap(x: x, y: y)
        case "swipe":
            let (x, y) = try coords(cmd.x, cmd.y)
            let (x2, y2) = try coords(cmd.x2, cmd.y2)
            if foreground == Allowlist.springboard {
                // Home screen paging only: horizontal, mid-screen.
                // No pull-down notification shade / swipe-up gestures.
                guard abs(x2 - x) > abs(y2 - y) * 2,
                      (0.15...0.9).contains(y), (0.15...0.9).contains(y2)
                else { throw CommandError.homeSwipeBlocked }
            }
            let ms = min(max(cmd.durationMs ?? 320, 100), 2000)
            try await device.swipe(x: x, y: y, x2: x2, y2: y2, durationMs: ms)
        case "type":
            guard foreground != Allowlist.springboard else {
                throw CommandError.controlNotAllowedApp
            }
            guard let text = cmd.text, !text.isEmpty, text.count <= 256,
                  text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F })
            else { throw CommandError.invalidText }
            // HID keyboard is a US layout: printable ASCII only for now.
            try await device.typeText(text)
        case "open":
            try await device.openApp(bundleId: cmd.bundleId!)
        default:
            throw CommandError.invalidCommand
        }
        return CommandResult(id: cmd.id, ok: true, foregroundBundleId: foreground)
    }

    private func coords(_ x: Double?, _ y: Double?) throws -> (Double, Double) {
        guard let x, let y, (0...1).contains(x), (0...1).contains(y) else {
            throw CommandError.invalidCoordinates
        }
        // HID space is [0,1); clamp the far edge instead of refusing it.
        return (min(x, 0.999), min(y, 0.999))
    }
}
