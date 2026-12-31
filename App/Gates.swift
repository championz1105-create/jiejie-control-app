import Combine
import Foundation

/// The two independent hard gates behind the blue and red dots.
///
/// - sharing (blue): off = no screenshot is taken, no frame is uploaded,
///   in-flight screenshot work is cancelled, screenshot commands are
///   refused. This is enforced in CommandExecutor before capture and
///   again after capture (frame dropped if the gate closed meanwhile).
/// - control (red): off = every tap/swipe/type/open command is refused
///   before it reaches the device layer, and in-flight input work is
///   cancelled (see WSSClient.controlCut).
///
/// Both start OFF on every launch. Turning one on never turns the other on.
@MainActor
final class Gates: ObservableObject {
    @Published private(set) var sharingOn = false
    @Published private(set) var controlOn = false

    /// Bumped every time sharing is switched off, so any screenshot that
    /// started before the switch can tell its frame must be discarded.
    private(set) var sharingGeneration = 0

    /// Bumped every time control is switched off, so any input command
    /// that started before the switch is refused at the device layer.
    private(set) var controlGeneration = 0

    var anyOn: Bool { sharingOn || controlOn }

    func setSharing(_ on: Bool) {
        guard on != sharingOn else { return }
        sharingOn = on
        if !on { sharingGeneration += 1 }
    }

    func setControl(_ on: Bool) {
        guard on != controlOn else { return }
        controlOn = on
        if !on { controlGeneration += 1 }
    }

    func stopAll() {
        setSharing(false)
        setControl(false)
    }
}
