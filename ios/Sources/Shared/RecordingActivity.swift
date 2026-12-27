import ActivityKit
import Foundation

struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: String
        var started: Date
        var words: Int
        var pausedAt: Date? // the person paused here, so the time shown stops
        /// Dictation shows "Listening" then "Processing"; a note shows these three.
        static let noteRecording = "Recording", notePaused = "Paused by a call", noteUserPaused = "Paused"
        var note: Bool { [Self.noteRecording, Self.notePaused, Self.noteUserPaused].contains(phase) }
    }
    var sessionID: UUID
    var generation: UUID
}
