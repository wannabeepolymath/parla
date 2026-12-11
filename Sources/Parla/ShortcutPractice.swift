import ParlaCore

/// Onboarding's shortcut practice. While the try-out is on screen and focused,
/// push-to-talk edges drive the try-out (the same recorder and recognizer, no
/// `Inserter`) instead of dictation, so the text can only land in the try-out field.
@MainActor final class ShortcutPractice {
    enum Action: Equatable { case start, stop, cancel }
    enum Source: Equatable { case keyboard, mouse(MousePress) }
    private let session: DictationSession
    private let active: () -> Bool
    private let send: (Action) -> Void
    /// A press practice took. Its release stays with practice even if the window
    /// lost focus in between, so a stop never reaches dictation without its start.
    private var holding: Source?

    init(session: DictationSession, active: @escaping () -> Bool, send: @escaping (Action) -> Void) {
        self.session = session; self.active = active; self.send = send
    }

    /// Checking a shortcut must not instantiate the Hub or its window.
    convenience init(session: DictationSession, hub: HubBootstrapState, isKey: @escaping () -> Bool) {
        self.init(session: session, active: { hub.existingHub?.practiceArmed == true && isKey() },
                  send: { hub.existingHub?.practiceEdges.send($0) })
    }

    var isActive: Bool { !session.isCapturing && active() }

    /// The window can leave practice without an up, including after fn+Space.
    /// Never end a session whose down went to regular dictation.
    func reset(_ monitor: HotkeyMonitor) {
        guard holding != nil else { return }
        holding = nil
        monitor.endSession()
    }

    /// True when practice took the edge; the caller must not pass it on.
    func route(_ edge: HotkeyMonitor.Edge, from source: Source = .keyboard) -> Bool {
        guard !session.isCapturing else { return false }
        switch edge {
        case .down:
            guard active() else { return false }
            holding = source; send(.start); return true
        case .up(let short):
            guard holding == source else { return active() }
            holding = nil; send(short ? .cancel : .stop); return true
        case .cancel:
            guard holding == source else { return active() }
            holding = nil; send(.cancel); return true
        default:
            // Hands-free latch, paste last, Scratchpad, presets: nothing of
            // these may act on another app during practice.
            return holding != nil || active()
        }
    }
}
