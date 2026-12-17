/// The link's `state` message for a pill state: `s` plus optional `text`.
/// Preview text keeps only its last 200 characters (the newest words).
public func linkState(for state: HUDState) -> (s: String, text: String?)? {
    switch state {
    case .listening(let command): return (command ? "command" : "listening", nil)
    case .handsFree: return ("handsFree", nil)
    case .preview(let text): return ("preview", String(text.suffix(200)))
    case .speculativePreview(.draft(let text, _)): return ("preview", String(text.suffix(200)))
    case .speculativePreview(.status(let status)): return ("preview", status.message)
    case .transcribing: return ("transcribing", nil)
    case .polishing: return ("polishing", nil)
    case .done: return ("done", nil)
    case .savedToHistory: return ("savedToHistory", nil)
    case .cleanedInHistory: return ("cleanedInHistory", nil)
    case .rawFallback(let reason): return ("rawFallback", reason)
    case .cancelled: return ("cancelled", nil)
    case .error(let message): return ("error", message)
    case .notice(let message), .progress(let message): return ("notice", message)
    // Note pills carry Stop and Open, which Witty can't draw, so they stay on Parla's own pill.
    case .noteRecording, .noteNotice, .noteSaved: return nil
    }
}
