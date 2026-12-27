import Foundation
import OSLog
import XCTest
@testable import Parla
@testable import ParlaCore

final class NoteTimelineTests: XCTestCase {
    private let epoch = UUID(), mic = UUID(), app = UUID()

    /// One second of audio per chunk. Host times are in ms here and µs in the ledger.
    private func chunk(_ sequence: UInt64, track: Int = 0, host: Int64? = nil, epoch: UUID? = nil) -> MeetingSessionStore.ChunkMetadata {
        let timing = MeetingSession.Timing(pts:(host ?? 0) * 1_000,denominator:1_000_000,sample:sequence * 16_000,
                                           rate:16_000,epoch:epoch ?? self.epoch,mapping:host == nil ? .unknown : .validated)
        return .init(id:UUID(),generation:1,source:track == 0 ? mic : app,sourceGeneration:1,track:track,sequence:sequence,
                     canonicalStart:sequence * 16_000,frames:16_000,timing:timing,audioRemoved:false,stage:.sealed,accepted:nil,lastAttempt:nil)
    }

    func testSingleEpochPreservesTrackOffsetAndMeasuredGap() {
        let chunks = [chunk(0,host:10_000),chunk(1,host:13_000),chunk(0,track:1,host:10_500)]
        let p = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { p.starts[$0.id] },[0,3_000,500])
        XCTAssertEqual(p.gaps,[.init(track:0,start:1_000,end:3_000,measured:true)])
        XCTAssertFalse(p.approximate)
        let partial = NoteTimeline.place(chunks + [chunk(1,track:1,epoch:UUID())])
        XCTAssertEqual(partial.gaps,p.gaps) // Only timed chunks have to agree on an epoch.
        XCTAssertTrue(partial.approximate)
    }

    func testSparseMixedEpochsCannotMeasureAGapFromSampleCounts() {
        let chunks = [chunk(0,host:10_000),chunk(3,host:16_000,epoch:UUID())]
        let p = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { p.starts[$0.id] },[0,3_000])
        XCTAssertEqual(p.end,4_000)
        XCTAssertTrue(p.gaps.isEmpty && p.approximate)
    }

    func testMixedEpochsLogAFault() throws {
        let log = try OSLogStore(scope:.currentProcessIdentifier)
        let start = log.position(date:Date())
        _ = NoteTimeline.place([chunk(0,host:10_000),chunk(1,host:13_000,epoch:UUID())])
        let entries = try log.getEntries(at:start).compactMap { $0 as? OSLogEntryLog }
        XCTAssertTrue(entries.contains { $0.level == .fault && $0.composedMessage.contains("timing epoch") })
    }

    func testMixedTimedEpochsFallBackForEveryTrack() {
        let chunks = [chunk(0,host:10_000),chunk(1,host:13_000),chunk(0,track:1,host:10_500,epoch:UUID())]
        let p = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { p.starts[$0.id] },[0,1_000,0])
        XCTAssertTrue(p.gaps.isEmpty && p.approximate && p.end == 2_000)
    }

    func testUnknownChunkKeepsMeasuredGapsAndMarksApproximate() {
        let chunks = [chunk(0,host:10_000),chunk(1,host:13_000),chunk(2),chunk(3,host:17_000)]
        let placed = NoteTimeline.place(chunks)
        // The unknown chunk follows the second chunk. Counting back from the fourth would move the second gap.
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[0,3_000,4_000,7_000])
        XCTAssertEqual(placed.gaps,[.init(track:0,start:1_000,end:3_000,measured:true),
                                    .init(track:0,start:5_000,end:7_000,measured:true)])
        XCTAssertTrue(placed.approximate)
        XCTAssertEqual(placed.end,8_000)
    }

    func testAllUnknownChunksKeepSampleCountPositions() {
        let chunks = [chunk(0),chunk(1),chunk(2),chunk(0,track:1),chunk(1,track:1)]
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[0,1_000,2_000,0,1_000])
        XCTAssertTrue(placed.gaps.isEmpty)
        XCTAssertTrue(placed.approximate)
        XCTAssertEqual(placed.end,3_000)
    }

    func testLeadingUnknownChunkMovesZeroBeforeBothTimedStarts() {
        let chunks = [chunk(0),chunk(1,host:10_500),chunk(0,track:1,host:10_000)]
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[0,1_000,500])
        XCTAssertTrue(placed.gaps.isEmpty)
        XCTAssertTrue(placed.approximate)
    }

    func testUntimedTrackKeepsItsOwnSamplePositionsBesideTimedTrack() {
        let chunks = [chunk(0,host:10_000),chunk(1,host:13_000),chunk(0,track:1),chunk(1,track:1)]
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[0,3_000,0,1_000])
        XCTAssertEqual(placed.gaps,[.init(track:0,start:1_000,end:3_000,measured:true)])
        XCTAssertTrue(placed.approximate)
    }

    func testTimedTracksShareEarliestStartWithoutAnInitialGap() {
        let chunks = [chunk(0,host:12_180),chunk(0,track:1,host:10_000)]
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[2_180,0])
        XCTAssertTrue(placed.gaps.isEmpty)
        XCTAssertFalse(placed.approximate)
        XCTAssertEqual(placed.end,3_180)
    }

    func testMeasuredGapThresholdIncludesOneSecondButNot999Milliseconds() {
        let chunks = [chunk(0,host:10_000),chunk(1,host:11_999),chunk(2,host:13_999)]
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[0,1_999,3_999])
        XCTAssertEqual(placed.gaps,[.init(track:0,start:2_999,end:3_999,measured:true)])
        XCTAssertFalse(placed.approximate)
    }

    func testLeadingUnknownUsesFirstClockAndTiedGapsKeepTrackOrder() {
        let chunks = [chunk(0,track:1,host:10_500),chunk(0),chunk(1,host:10_500),
                      chunk(1,track:1,host:13_500),chunk(2,host:13_500)]
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[1_000,0,1_000,4_000,4_000])
        XCTAssertEqual(placed.gaps,[.init(track:0,start:2_000,end:4_000,measured:true),
                                    .init(track:1,start:2_000,end:4_000,measured:true)])
    }

    func testOnlyTimedStartsCanMeasureMissingAudioInASparseTrack() {
        // Only part of the track remains. A jump in sample counts alone cannot measure a gap.
        let chunks = [chunk(1,host:10_000),chunk(3),chunk(4,host:15_000)]
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[0,2_000,5_000])
        XCTAssertEqual(placed.gaps,[.init(track:0,start:3_000,end:5_000,measured:true)])
    }

    func testGapThresholdUsesFramesBeforeRoundingToMilliseconds() {
        // The first two losses are one frame short. Only the last is a full second.
        let ticks: [Int64] = [1_631_999,1_663_998,1_695_998]
        var chunks = [chunk(0,host:100_000)]
        for pts in ticks {
            let sequence = UInt64(chunks.count), frame = sequence * 16_000
            chunks.append(.init(id:UUID(),generation:1,source:mic,sourceGeneration:1,track:0,sequence:sequence,
                                canonicalStart:frame,frames:16_000,
                                timing:.init(pts:pts,denominator:16_000,sample:frame,rate:16_000,epoch:epoch,mapping:.validated),
                                audioRemoved:false,stage:.sealed,accepted:nil,lastAttempt:nil))
        }
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(chunks.compactMap { placed.starts[$0.id] },[0,1_999,3_999,5_999])
        XCTAssertEqual(placed.gaps,[.init(track:0,start:4_999,end:5_999,measured:true)])
        XCTAssertEqual(placed.end,6_999)
    }

    func testExtremeHostTimesStillPlaceEveryChunkWithoutTrapping() {
        // Span both signed limits, including a half-second tick that overflows when added to whole seconds.
        let times: [(Int64,UInt64)] = [(.min,16_000),(0,16_000),(.max / 16_000 * 2 + 1,2),(.max,1)]
        let chunks: [MeetingSessionStore.ChunkMetadata] = times.enumerated().map { index,time in
            let frame = UInt64(index) * 16_000
            return .init(id:UUID(),generation:1,source:mic,sourceGeneration:1,track:0,sequence:UInt64(index),
                         canonicalStart:frame,frames:16_000,
                         timing:.init(pts:time.0,denominator:time.1,sample:frame,rate:16_000,epoch:epoch,mapping:.validated),
                         audioRemoved:false,stage:.sealed,accepted:nil,lastAttempt:nil)
        }
        let placed = NoteTimeline.place(chunks)
        XCTAssertEqual(Set(placed.starts.keys),Set(chunks.map(\.id)))
        XCTAssertEqual(placed.starts[chunks[0].id],0)
    }

    func testEmptyRecordingHasNoPositionsOrGaps() {
        let placed = NoteTimeline.place([])
        XCTAssertTrue(placed.starts.isEmpty)
        XCTAssertTrue(placed.gaps.isEmpty)
        XCTAssertEqual(placed.end,0)
    }
}
