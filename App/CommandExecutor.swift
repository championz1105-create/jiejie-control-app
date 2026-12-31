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
            return CommandResult(id: cmd.id, ok: false, error: CommandError.deviceUnavailable.rawValue)
        }
    }

    private func screenshot(_ cmd: CloudCommand) async throws -> CommandResult {
        guard gates.sharingOn else { throw CommandError.sharingOff }
        let generation = gates.sharingGeneration

        // Check 1: before capture.
        let before = try await device.foregroundBundleId(maxAgeSeconds: 6)
        guard !Denylist.isForbidden(before) else { throw CommandError.forbiddenApp }
        // Screenshot whitelist: only the four allowlisted apps may be
        // viewed. Everything else is refused before capture.
        guard Allowlist.isControllable(before) else { throw CommandError.viewNotAllowedApp }

        var png = try await device.screenshotPNG()

        // Check 2: after capture. Gate closed, task cancelled, or the
        // foreground switched into a forbidden app while capturing:
        // the frame is discarded here and never uploaded.
        if Task.isCancelled || !gates.sharingOn || gates.sharingGeneration != generation {
            png.resetBytes(in: 0..<png.count)
            throw CommandError.sharingOff
        }
        let after = try await device.foregroundBundleId(maxAgeSeconds: 6)
        if Denylist.isForbidden(after) {
            png.resetBytes(in: 0..<png.count)
            throw CommandError.forbiddenApp
        }
        if !Allowlist.isControllable(after) {
            png.resetBytes(in: 0..<png.count)
            throw CommandError.viewNotAllowedApp
        }
        return CommandResult(id: cmd.id, ok: true, foregroundBundleId: after, screenshotPNG: png)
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
            let fg = try await device.foregroundBundleId(maxAgeSeconds: 6)
            guard !Denylist.isForbidden(fg) else { throw CommandError.forbiddenApp }
            guard Allowlist.isControllable(fg) else { throw CommandError.controlNotAllowedApp }
            foreground = fg

            // Re-check the gate and the foreground immediately before
            // touching the device, so a switch into a non-allowlisted
            // or forbidden app in between cannot receive the input.
            guard gates.controlOn else { throw CommandError.controlOff }
            let foregroundNow = try await device.foregroundBundleId(maxAgeSeconds: 6)
            guard !Denylist.isForbidden(foregroundNow) else { throw CommandError.forbiddenApp }
            guard Allowlist.isControllable(foregroundNow) else { throw CommandError.controlNotAllowedApp }
        }
        // Control switched off (or this task cancelled) while checking:
        // the input must not reach the device layer at all.
        guard gates.controlOn, gates.controlGeneration == generation,
              !Task.isCancelled else { throw CommandError.controlOff }

        switch cmd.type {
        case "tap":
            let (x, y) = try coords(cmd.x, cmd.y)
            try await device.tap(x: x, y: y)
        case "swipe":
            let (x, y) = try coords(cmd.x, cmd.y)
            let (x2, y2) = try coords(cmd.x2, cmd.y2)
            let ms = min(max(cmd.durationMs ?? 400, 100), 2000)
            try await device.swipe(x: x, y: y, x2: x2, y2: y2, durationMs: ms)
        case "type":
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
        guard let x, let y, (0..<1).contains(x), (0..<1).contains(y) else {
            throw CommandError.invalidCoordinates
        }
        return (x, y)
    }
}
