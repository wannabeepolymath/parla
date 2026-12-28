import XCTest
@testable import ParlaCore

final class EvalCollectionTests: XCTestCase {
    func testForcedAppleIntelligenceRefusesUnavailableAndOnlyCreatesLocalClient() throws {
        let unavailable = LocalCleanupRuntime(availability: { _ in .disabled })
        XCTAssertThrowsError(try EvalCleanupSelection.appleIntelligence(runtime: unavailable)) {
            XCTAssertEqual($0 as? LocalCleanupReason, .disabled)
        }
        let ready = LocalCleanupRuntime(availability: { _ in nil })
        let selected = try EvalCleanupSelection.appleIntelligence(runtime: ready)
        XCTAssertTrue(selected.settings.usesAppleIntelligence)
        XCTAssertTrue(selected.client is AppleIntelligenceCleanup)
    }
}
