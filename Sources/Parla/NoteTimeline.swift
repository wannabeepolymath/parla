import Foundation
import ParlaCore

enum NoteTimeline {
    static func place(_ chunks: [MeetingSessionStore.ChunkMetadata])
        -> (starts: [UUID:Int64], gaps: [NoteTranscript.Gap], approximate: Bool, end: Int64) {
        // Placeholder for the green step. Keep the test process alive to report every failure.
        ([:], [], true, 0)
    }
}
