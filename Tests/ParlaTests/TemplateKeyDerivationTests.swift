import XCTest
@testable import Parla
import ParlaCore

final class TemplateKeyDerivationTests: XCTestCase {
    func testDerivedKeysAreValidAndUnique() {
        XCTAssertEqual(HubTemplatesView.derivedKey("Steps to reproduce", avoiding: []), "steps_to_reproduce")
        XCTAssertEqual(HubTemplatesView.derivedKey("Chief complaint (short)", avoiding: []), "chief_complaint_short")
        XCTAssertEqual(HubTemplatesView.derivedKey("Zoë's plan", avoiding: []), "zoe_s_plan")
        XCTAssertEqual(HubTemplatesView.derivedKey("3rd step", avoiding: []), "field_3rd_step")
        XCTAssertEqual(HubTemplatesView.derivedKey("Title", avoiding: ["title"]), "title_2")
        XCTAssertEqual(HubTemplatesView.derivedKey("!!!", avoiding: []), "")
        XCTAssertLessThanOrEqual(HubTemplatesView.derivedKey(String(repeating: "word ", count: 20), avoiding: []).count, 32)
    }

    func testClearingAQuestionKeepsItsPlaceholderUntilANewOneIsTyped() throws {
        var editor = GuidedTemplateDefinition(name: "Bug", body: "## {{title}}", fields: [.init(key: "title", label: "Title")])
        editor = HubTemplatesView.renamingField(editor, at: 0, to: "")
        XCTAssertEqual(editor.fields[0].key, "title")
        XCTAssertEqual(editor.body, "## {{title}}", "never rewritten to {{}}")
        for prefix in ["S", "Su", "Subject"] { editor = HubTemplatesView.renamingField(editor, at: 0, to: prefix) }
        XCTAssertEqual(editor.fields[0].key, "subject")
        XCTAssertEqual(editor.body, "## {{subject}}")
        XCTAssertNoThrow(try editor.compiled())
    }

    func testRenamingAQuestionLeavesEscapedLiteralMarkersByteIdentical() throws {
        let body = "Write {{{{title}}}} literally. Title: {{title}}\n{{{{ {{title}} }}}}"
        var editor = GuidedTemplateDefinition(name: "Doc", body: body, fields: [.init(key: "title", label: "Title")])
        editor = HubTemplatesView.renamingField(editor, at: 0, to: "Subject")
        XCTAssertEqual(editor.fields[0].key, "subject")
        XCTAssertEqual(editor.body, "Write {{{{title}}}} literally. Title: {{subject}}\n{{{{ {{subject}} }}}}")
        XCTAssertEqual(try editor.compiled().segments.filter { if case .field = $0 { return true }; return false }.count, 2)
    }

    func testRenamingAQuestionStillRenamesEveryRealPlaceholder() throws {
        var editor = GuidedTemplateDefinition(name: "Bug", body: "{{title}}{{title}} — {title} {{titles}} ünïcödé {{steps}}",
                                              fields: [.init(key: "title", label: "Title"), .init(key: "steps", label: "Steps")])
        editor = HubTemplatesView.renamingField(editor, at: 0, to: "Summary")
        XCTAssertEqual(editor.body, "{{summary}}{{summary}} — {title} {{titles}} ünïcödé {{steps}}")
    }

    func testAQuestionWithoutLatinLettersGetsAStableUniqueFieldMarker() throws {
        var editor = GuidedTemplateDefinition(name: "फ़ॉर्म", body: "", fields: [
            .init(key: "field1", label: "Field one"), .init(key: "", label: ""), .init(key: "", label: "")])
        editor = HubTemplatesView.renamingField(editor, at: 1, to: "नाम")
        XCTAssertEqual(editor.fields[1].key, "field2")
        editor = HubTemplatesView.renamingField(editor, at: 1, to: "नाम और पता")
        XCTAssertEqual(editor.fields[1].key, "field2", "stays put while the question still yields nothing")
        editor = HubTemplatesView.renamingField(editor, at: 2, to: "名前")
        XCTAssertEqual(editor.fields[2].key, "field3")
        editor.body = "{{field1}} {{field2}} {{field3}}"
        XCTAssertNoThrow(try editor.compiled())
    }

    func testLatinQuestionsKeepTheirDerivedMarker() {
        var editor = GuidedTemplateDefinition(name: "Bug", body: "", fields: [.init(key: "", label: "")])
        for prefix in ["S", "St", "Steps to reproduce"] { editor = HubTemplatesView.renamingField(editor, at: 0, to: prefix) }
        XCTAssertEqual(editor.fields[0].key, "steps_to_reproduce")
        editor = HubTemplatesView.renamingField(editor, at: 0, to: "")
        XCTAssertEqual(editor.fields[0].key, "steps_to_reproduce")
        editor = HubTemplatesView.renamingField(editor, at: 0, to: "चरण")
        XCTAssertEqual(editor.fields[0].key, "steps_to_reproduce", "an existing marker is never swapped for fieldN")
    }
}
