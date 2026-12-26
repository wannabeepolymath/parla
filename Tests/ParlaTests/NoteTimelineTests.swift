import Foundation
import XCTest
@testable import Parla
@testable import ParlaCore

final class NoteTimelineTests: XCTestCase {
    private let epoch = UUID(), mic = UUID(), app = UUID()

    /// One second of audio per chunk. Host times are in ms here and µs in the ledger.
    private func chunk(_ sequence: UInt64, track: Int = 0, host: Int64? = nil) -> MeetingSessionStore.ChunkMetadata {
        let timing = MeetingSession.Timing(pts:(host ?? 0) * 1_000,denominator:1_000_000,sample:sequence * 16_000,
                                           rate:16_000,epoch:epoch,mapping:host == nil ? .unknown : .validated)
        return .init(id:UUID(),generation:1,source:track == 0 ? mic : app,sourceGeneration:1,track:track,sequence:sequence,
                     canonicalStart:sequence * 16_000,frames:16_000,timing:timing,audioRemoved:false,stage:.sealed,accepted:nil,lastAttempt:nil)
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

    func testEmptyRecordingHasNoPositionsOrGaps() {
        let placed = NoteTimeline.place([])
        XCTAssertTrue(placed.starts.isEmpty)
        XCTAssertTrue(placed.gaps.isEmpty)
        XCTAssertEqual(placed.end,0)
    }
}
