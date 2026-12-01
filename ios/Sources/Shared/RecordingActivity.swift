import ActivityKit
import Foundation

struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: String
        var started: Date
        var words: Int
        /// Dictation shows "Listening" then "Processing"; a note shows these two.
        static let noteRecording = "Recording", notePaused = "Paused by a call"
        var note: Bool { [Self.noteRecording, Self.notePaused].contains(phase) }
    }
    var sessionID: UUID
    var generation: UUID
}
