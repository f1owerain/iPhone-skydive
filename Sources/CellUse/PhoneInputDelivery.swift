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
        acknowledgesKeyRelease: Bool = false,
        contextIsValid: @MainActor () -> Bool,
        send: @MainActor (PhoneInputEvent) async throws -> Void,
        now: @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime },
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
                // Count transport time toward the gesture instead of adding it
                // to each step. Keep the final stationary hold after the last move.
                let start = now()
                try await send(.touch(x: x, y: y, phase: .began))
                let settle = settleVertical && abs(endY - y) > abs(endX - x)
                let steps = 12
                for index in 1...steps {
                    let remaining = duration * Double(index) / Double(steps) - (now() - start)
                    if remaining > 0 { try await sleep(remaining) }
                    try check()
                    let t = Double(index) / Double(steps)
                    let fraction = settle ? t * (2 - t) : t
                    try await send(.touch(x: x + (endX - x) * fraction,
                                          y: y + (endY - y) * fraction,
                                          phase: index == steps && !settle ? .ended : .moved))
                }
                if settle {
                    try await sleep(0.12)
                    try check()
                    try await send(.touch(x: endX, y: endY, phase: .ended))
                }
            case let .typeText(text):
                // The native command returns on enqueue, before the native
                // key hold finishes. Allow release time even on the last key
                // so consecutive text commands use the same pacing.
                for character in text {
                    try check()
                    try await send(.character(character))
                    if !acknowledgesKeyRelease { try await sleep(0.020) }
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
