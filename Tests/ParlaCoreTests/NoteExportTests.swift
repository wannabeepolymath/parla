import Foundation
import XCTest
@testable import ParlaCore

final class NoteExportTests: XCTestCase {
    private let utc = TimeZone(identifier:"UTC")!
    /// 28 Nov 2026, 15:10 UTC, in nanoseconds.
    private let created: Int64 = 1_795_878_600 * 1_000_000_000
    private func line(_ id: Int, _ start: Int64, _ track: Int, _ text: String) -> NoteTranscript.Line {
        .init(id:id,track:track,start:start,end:start+2_000,text:text,audio:"chunk",offset:start)
    }
    private var transcript: NoteTranscript {
        .init(lines:[line(1,724_000,1,"If legal signs off by Thursday, we can go live Friday."),
                     line(2,731_000,0,"Okay, Friday then."),
                     line(3,1_900_000,0,"I'll send the revised quote by Wednesday.")],
              gaps:[],approximate:true,speakers:["You","Others"])
    }
    private func record(checked: [String] = []) -> NoteRecord {
        NoteRecord(id:UUID(),created:created,sources:[.init(label:"Microphone",kind:"microphone"),.init(label:"Zoom",kind:"application")],
                   status:.ready,route:"onDevice",audioKept:true,title:"Pricing call",durationMs:2_520_000,kind:"meeting",checked:checked)
    }
    private let decision = NoteDocument.Item(type:"point",text:"Launch moves to Friday, only if legal approves",owner:nil,due:nil,lines:[2,1])
    private let task = NoteDocument.Item(type:"task",text:"Send the revised quote",owner:"You",due:"Wednesday",lines:[3])
    private func document(_ sections: [NoteDocument.Section]) -> NoteDocument {
        .init(kind:"meeting",title:"Pricing call",sections:sections,route:"onDevice",model:"",generatedAt:0,dropped:0,incompleteWindows:[])
    }

    func testMarkdownShape() {
        let text = NoteExport.markdown(record:record(),document:document([.init(id:"decisions",items:[decision]),.init(id:"actions",items:[task])]),
                                       transcript:transcript,timeZone:utc)
        XCTAssertEqual(text,"""
        # Pricing call

        28 Nov 2026, 3:10 PM · 42 min · Mic and Zoom · Notes written on this Mac

        ## Decisions

        - Launch moves to Friday, only if legal approves [12:04]

        ## Action items

        - [ ] Send the revised quote (You, Wednesday) [31:40]

        ## Transcript

        [12:04] Others: If legal signs off by Thursday, we can go live Friday.
        [12:11] You: Okay, Friday then.
        [31:40] You: I'll send the revised quote by Wednesday.

        """)
    }
    func testTasksRenderCheckedState() {
        let other = NoteDocument.Item(type:"task",text:"Check with legal",owner:nil,due:nil,lines:[1])
        let text = NoteExport.notes(record:record(checked:[task.id]),document:document([.init(id:"actions",items:[task,other])]),
                                    transcript:transcript,timeZone:utc)
        XCTAssertTrue(text.contains("- [x] Send the revised quote (You, Wednesday) [31:40]\n"))
        XCTAssertTrue(text.contains("- [ ] Check with legal [12:04]\n"))
        XCTAssertFalse(text.contains("## Transcript"), "Copy takes the notes part only")
    }
    func testEmptySectionsOmitted() {
        let unproven = NoteDocument.Item(type:"point",text:"Cites a line that is not there",owner:nil,due:nil,lines:[9])
        let text = NoteExport.notes(record:record(),document:document([.init(id:"decisions",items:[]),.init(id:"risks",items:[unproven]),
                                                                        .init(id:"actions",items:[task])]),transcript:transcript,timeZone:utc)
        XCTAssertFalse(text.contains("## Decisions")); XCTAssertFalse(text.contains("## Risks"))
        XCTAssertFalse(text.contains("Cites a line"), "an item is shown only if every line it cites exists")
        XCTAssertTrue(text.contains("## Action items"))
    }
    func testLiteralContentIsEscaped() {
        var hostile = record(); hostile.title = "# Owned\n<script>alert(1)</script>"
        let point = NoteDocument.Item(type:"point",text:"*bold* [link](http://x) `code` &amp; a_b",owner:nil,due:nil,lines:[1])
        let listy = NoteDocument.Item(type:"point",text:"- nested\n\n> quote",owner:nil,due:nil,lines:[1])
        let numbered = NoteDocument.Item(type:"point",text:"1. not a list",owner:nil,due:nil,lines:[1])
        let task = NoteDocument.Item(type:"task",text:"Ship",owner:"Ann\n## Bob",due:"<b>Fri</b> | ~soon~",lines:[1])
        let lines = NoteTranscript(lines:[line(1,0,0,"# not a heading\n- nor a list <img src=x>")],gaps:[],approximate:true,speakers:["You"])
        let text = NoteExport.markdown(record:hostile,document:document([.init(id:"decisions",items:[point,listy,numbered]),.init(id:"actions",items:[task])]),
                                       transcript:lines,timeZone:utc)
        XCTAssertTrue(text.hasPrefix("# \\# Owned \\<script\\>alert(1)\\</script\\>\n\n"), text)
        XCTAssertTrue(text.contains("- \\*bold\\* \\[link\\](http://x) \\`code\\` \\&amp; a\\_b [0:00]\n"), text)
        XCTAssertTrue(text.contains("- \\- nested \\> quote [0:00]\n"), text)
        XCTAssertTrue(text.contains("- 1\\. not a list [0:00]\n"), text)
        XCTAssertTrue(text.contains("- [ ] Ship (Ann ## Bob, \\<b\\>Fri\\</b\\> \\| \\~soon\\~) [0:00]\n"), text)
        XCTAssertTrue(text.contains("[0:00] You: \\# not a heading - nor a list \\<img src=x\\>\n"), text)
        XCTAssertEqual(text.components(separatedBy:"\n").filter { $0.hasPrefix("#") }.count,4, "only the title and three real headings")
    }
    /// Only where the shown notes were written, from notes.json: no historical claim, and the provider is never named.
    func testProcessedDescribesOnlyTheShownNotes() {
        var failedProvider = record(); failedProvider.route = "provider"
        XCTAssertNil(NoteExport.processed(nil), "no notes, no claim")
        XCTAssertFalse(NoteExport.notes(record:failedProvider,document:nil,transcript:transcript,timeZone:utc).contains("Notes written"))
        XCTAssertEqual(NoteExport.processed(document([])),"Notes written on this Mac", "even after a later provider attempt")
        let provided = NoteDocument(kind:"meeting",title:"",sections:[],route:"provider",model:"claude-haiku-4-5",generatedAt:0,dropped:0,incompleteWindows:[])
        XCTAssertEqual(NoteExport.processed(provided),"Notes written by your AI provider")
        XCTAssertTrue(NoteExport.notes(record:record(),document:provided,transcript:transcript,timeZone:utc).contains("· Notes written by your AI provider\n"))
    }
}
