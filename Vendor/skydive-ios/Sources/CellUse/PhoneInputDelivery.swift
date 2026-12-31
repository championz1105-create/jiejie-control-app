import Foundation

/// Transient input only. Never serialize these events into diagnostics.
public enum PhoneInputEvent: Sendable, Equatable {
    case tap(x: Double, y: Double)
    case touch(x: Double, y: Double, phase: Phase)
    case character(Character)
    case releaseAll
    public enum Phase: Sendable { case began, moved, ended }
}

/// Delivers one bounded action. Acceptance means the transport accepted the
/// commands, not that the target app produced the intended result.
@MainActor public enum PhoneInputDelivery {
    public enum Failure: Error { case invalidAction, contextChanged }
    public static func deliver(
        _ action: PhoneAction,
        settleVertical: Bool = false,
        contextIsValid: @MainActor () -> Bool,
        send: @MainActor (PhoneInputEvent) async throws -> Void,
        sleep: @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws {
        // Validate the entire text/gesture before the first side effect.
        guard action.inputValidationError == nil else { throw Failure.invalidAction }
        func check() throws {
            try Task.checkCancellation()
            guard contextIsValid() else { throw Failure.contextChanged }
        }
        do {
            try check()
            switch action {
            case let .tap(x, y): try await send(.tap(x: x, y: y))
            case let .swipe(x, y, endX, endY, duration):
                try await send(.touch(x: x, y: y, phase: .began))
                let settle = settleVertical && abs(endY - y) > abs(endX - x)
                // ~60 steps/second, ease-out cubic: fast start, steady
                // landing, like a real finger. Pacing is deadline-based:
                // each step sleeps only until its scheduled time, so HID
                // send overhead no longer stretches a 320ms swipe well
                // past 320ms. Vertical swipes additionally settle (hold,
                // then release) so Douyin does not bounce back.
                let steps = min(max(Int((duration * 60).rounded()), 12), 60)
                let start = ContinuousClock.now
                for index in 1...steps {
                    let target = start.advanced(
                        by: .seconds(duration * Double(index) / Double(steps)))
                    let remaining = ContinuousClock.now.duration(to: target)
                    if remaining > .zero {
                        try await sleep(remaining.secondsValue)
                    }
                    try check()
                    let t = Double(index) / Double(steps)
                    let fraction = 1 - pow(1 - t, 3)
                    try await send(.touch(x: x + (endX - x) * fraction,
                                          y: y + (endY - y) * fraction,
                                          phase: index == steps && !settle ? .ended : .moved))
                }
                if settle {
                    try await sleep(0.08)
                    try check()
                    try await send(.touch(x: endX, y: endY, phase: .ended))
                }
            case let .typeText(text):
                for character in text {
                    try check()
                    try await send(.character(character))
                    try await sleep(0.025)
                }
            case .wait, .finish: throw Failure.invalidAction
            }
            try check()
        } catch {
            // Best effort even on cancellation; the session also releases input
            // on teardown. A partial gesture/string is never replayed here.
            try? await send(.releaseAll)
            throw error
        }
    }
}

private extension Duration {
    var secondsValue: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
