import Foundation
import XCTest
@testable import Parla
@testable import ParlaCore

final class NoteTimelineTests: XCTestCase {
    private let epoch = UUID()
    private func timing(_ pts: Int64, sample: UInt64 = 0) -> MeetingSession.Timing {
        .init(pts:pts,denominator:1_000_000,sample:sample,rate:16_000,epoch:epoch,mapping:.validated)
    }
    private func chunk(_ audio: UUID, track: Int, start: Int64, text: String) -> NoteTranscript.Chunk {
        .init(audio:audio.uuidString,track:track,start:start,duration:2_000,text:text,cues:nil,lost:false)
    }
    func testValidatedSegmentsPlaceTracksOnOneClock() throws {
        let mic = UUID(), app = UUID()
        let placed = try XCTUnwrap(NoteTimeline.place([(mic,timing(10_000_000)),(app,timing(10_180_000))],gaps:[]))
        XCTAssertEqual(placed.starts,[mic:0,app:180]); XCTAssertTrue(placed.gaps.isEmpty)
        // Both chunks start at frame 0 of their own track; only the clock puts the app line 180 ms later.
        let transcript = NoteTranscript.build(chunks:[chunk(app,track:1,start:placed.starts[app]!,text:"Others"),
                                                      chunk(mic,track:0,start:placed.starts[mic]!,text:"You")],
                                              speakers:["You","Others"],measuredGaps:placed.gaps,approximate:false)
        XCTAssertEqual(transcript.lines.map(\.text),["You","Others"]); XCTAssertEqual(transcript.lines.map(\.start),[0,180])
        XCTAssertFalse(transcript.approximate)
    }
    func testMeasuredLedgerGapAppearsInTranscript() throws {
        let mic = UUID(), later = UUID()
        let gap = MeetingSession.Gap(id:UUID(),track:0,segment:1,sequence:1,kind:.measured,
                                     start:1_500_000,startDenominator:1_000_000,extent:2_000_000,extentDenominator:1_000_000)
        let placed = try XCTUnwrap(NoteTimeline.place([(mic,timing(1_000_000)),(later,timing(3_500_000,sample:8_000))],gaps:[gap]))
        XCTAssertEqual(placed.starts,[mic:0,later:2_500])
        XCTAssertEqual(placed.gaps,[.init(track:0,start:500,end:2_500)])
        let transcript = NoteTranscript.build(chunks:[chunk(mic,track:0,start:0,text:"Before"),chunk(later,track:0,start:2_500,text:"After")],
                                              speakers:[],measuredGaps:placed.gaps,approximate:false)
        XCTAssertEqual(transcript.gaps,[.init(track:0,start:500,end:2_500)])
    }
    func testAnyUnknownSegmentKeepsApproximate() {
        let unknown = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:epoch,mapping:.unknown)
        XCTAssertNil(NoteTimeline.place([(UUID(),timing(1_000_000)),(UUID(),unknown)],gaps:[]))
        XCTAssertNil(NoteTimeline.place([(UUID(),unknown)],gaps:[]))
        XCTAssertNil(NoteTimeline.place([],gaps:[])) // nothing recorded: nothing to place
    }
}
