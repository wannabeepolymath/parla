import XCTest
@testable import ParlaCore

final class NoteKindsTests: XCTestCase {
    func testTenKindsWithUniqueIds() {
        XCTAssertEqual(NoteKind.all.count, 10)
        XCTAssertEqual(Set(NoteKind.all.map(\.id)).count, 10)
        for kind in NoteKind.all {
            XCTAssertEqual(NoteKind.named(kind.id), kind)
            XCTAssertFalse(kind.guidance.isEmpty, kind.id)
        }
        XCTAssertNil(NoteKind.named("custom"))
    }

    func testSectionIdsUniqueWithinKind() {
        for kind in NoteKind.all {
            XCTAssertFalse(kind.sections.isEmpty, kind.id)
            XCTAssertEqual(Set(kind.sections.map(\.id)).count, kind.sections.count, kind.id)
        }
    }

    func testEverySectionTypeIsAKnownItemType() {
        let known: Set = ["prose", "point", "task", "quote", "question"]
        for kind in NoteKind.all {
            for section in kind.sections { XCTAssertTrue(known.contains(section.type), "\(kind.id).\(section.id)") }
        }
    }

    func testTableMatchesFixture() throws {
        struct Fixture: Decodable { let kinds: [NoteKind] }
        XCTAssertEqual(try JSONDecoder().decode(Fixture.self, from: NoteGeneratorTests.fixtureData).kinds, NoteKind.all)
    }
}
