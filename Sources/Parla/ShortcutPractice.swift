import ParlaCore

/// Onboarding's shortcut practice. While the try-out is on screen and focused,
/// push-to-talk edges drive the try-out (the same recorder and recognizer, no
/// `Inserter`) instead of dictation, so the text can only land in the try-out field.
@MainActor final class ShortcutPractice {
    enum Action: Equatable { case start, stop, cancel }
    private let active: () -> Bool
    private let send: (Action) -> Void
    /// A press practice took. Its release stays with practice even if the window
    /// lost focus in between, so a stop never reaches dictation without its start.
    private var holding = false

    init(active: @escaping () -> Bool, send: @escaping (Action) -> Void) {
        self.active = active; self.send = send
    }

    var isActive: Bool { active() }

    /// True when practice took the edge; the caller must not pass it on.
    func route(_ edge: HotkeyMonitor.Edge) -> Bool {
        switch edge {
        case .down:
            guard active() else { return false }
            holding = true; send(.start); return true
        case .up(let short):
            guard holding else { return active() }
            holding = false; send(short ? .cancel : .stop); return true
        case .cancel:
            guard holding else { return active() }
            holding = false; send(.cancel); return true
        default:
            // Hands-free latch, paste last, Scratchpad, presets: nothing of
            // these may act on another app during practice.
            return holding || active()
        }
    }
}
