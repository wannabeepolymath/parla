import Foundation
import os
import ParlaCore

/// Where each chunk of a note sits on its timeline. The transcript, Retry and the note's length all use this one answer.
enum NoteTimeline {
    /// The shortest silence between two chunks of a track that is reported as lost audio.
    static let gapThresholdMs: Int64 = 1_000

    /// Chunks come in ledger order (ascending on each track). Positions are kept in 16 kHz frames until the end, so
    /// sample-count positions round exactly like canonicalStart / 16.
    static func place(_ chunks: [MeetingSessionStore.ChunkMetadata])
        -> (starts: [UUID:Int64], gaps: [NoteTranscript.Gap], approximate: Bool, end: Int64) {
        // A chunk that never finished saving has no audio to place.
        let chunks = chunks.filter { $0.stage != .registered && $0.stage != .written }
        // Host times compare only within one epoch. The recorder writes one per note; anything else counts as untimed.
        let mixed = Set(chunks.lazy.filter { $0.timing.mapping == .validated }.map(\.timing.epoch)).count > 1
        if mixed { Logger().fault("Note chunks carry more than one timing epoch; placing them by sample count") }
        let tracks = Dictionary(grouping:chunks,by:\.track).sorted { $0.key < $1.key }.map(\.value)
        // How far host time runs ahead of each track's sample count, chunk by chunk: a chunk of unknown timing takes it
        // from the last timed chunk before it, else from the first one after it. Empty: the track has no timed chunk.
        let shifts: [[Int64]] = tracks.map { track in
            guard !mixed,var shift = track.lazy.compactMap(hostShift).first else { return [] }
            return track.map { shift = hostShift($0) ?? shift; return shift }
        }
        let zero = zip(tracks,shifts).flatMap { zip($0,$1).map { Int64($0.canonicalStart) &+ $1 } }.min() ?? 0
        var starts: [UUID:Int64] = [:], gaps: [NoteTranscript.Gap] = [], end: Int64 = 0
        for (track,shifts) in zip(tracks,shifts) {
            var previousEnd: Int64?
            for (index,chunk) in track.enumerated() {
                // A track with no timed chunk keeps its own sample count from zero.
                let start = Int64(chunk.canonicalStart) &+ (shifts.isEmpty ? 0 : shifts[index] &- zero)
                if !mixed,let previousEnd,chunk.timing.mapping == .validated,start &- previousEnd >= gapThresholdMs * 16 {
                    gaps.append(.init(track:chunk.track,start:previousEnd / 16,end:start / 16,measured:true))
                }
                starts[chunk.id] = start / 16
                let chunkEnd = start &+ Int64(chunk.frames)
                previousEnd = chunkEnd; end = max(end,chunkEnd)
            }
        }
        return (starts,gaps,mixed || chunks.contains { $0.timing.mapping == .unknown },end / 16)
    }

    /// Host start minus sample-count start, in frames; nil when the chunk's timing is unknown. Whole seconds are
    /// converted apart from the rest so real host times never overflow; absurd ones wrap instead of trapping.
    private static func hostShift(_ chunk: MeetingSessionStore.ChunkMetadata) -> Int64? {
        guard chunk.timing.mapping == .validated else { return nil }
        let (seconds,rest) = chunk.timing.pts.quotientAndRemainder(dividingBy:Int64(chunk.timing.denominator))
        return seconds &* 16_000 &+ rest * 16_000 / Int64(chunk.timing.denominator) &- Int64(chunk.canonicalStart)
    }
}
