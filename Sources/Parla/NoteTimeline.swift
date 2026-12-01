import Foundation
import ParlaCore

/// Lane 08: places a recording's chunks and measured gaps on the host clock, in ms from its earliest chunk. Lives in the
/// app target because the shared `NoteTranscript.swift` must not import the meeting store.
enum NoteTimeline {
    /// nil unless every chunk has validated µs timing; the note then keeps lane 04's approximate order.
    static func place(_ chunks: [(id: UUID, timing: MeetingSession.Timing)], gaps: [MeetingSession.Gap])
        -> (starts: [UUID:Int64], gaps: [NoteTranscript.Gap])? {
        func micros(_ t: MeetingSession.Timing) -> Bool { t.mapping == .validated && t.denominator == 1_000_000 }
        guard let earliest = chunks.map(\.timing.pts).min(),chunks.allSatisfy({ micros($0.timing) }),
              gaps.allSatisfy({ $0.startDenominator == 1_000_000 && $0.extentDenominator == 1_000_000 }) else { return nil }
        let starts = Dictionary(chunks.map { ($0.id,($0.timing.pts-earliest)/1000) },uniquingKeysWith:{ a,_ in a })
        let placed = gaps.filter { $0.kind == .measured }.map {
            NoteTranscript.Gap(track:$0.track,start:($0.start-earliest)/1000,end:($0.start+$0.extent-earliest)/1000)
        }
        return (starts,placed)
    }
}
