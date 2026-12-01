import Foundation
import XCTest
@testable import Parla
@testable import ParlaCore

final class HubNotesModelTests: XCTestCase {
    /// Lane 07 audio read, owner side: a page change while a chunk is being read cannot fail the store.
    /// (Named in the lane under MeetingSessionStoreTests; the owner lives in the app target, so it is tested here.)
    @MainActor func testAuthorizationRevokedDuringSourceReadDoesNotFailStore() async throws {
        let r = MeetingSequenceRig()
        guard await hubComplete({ do { try await r.seed(1) } catch { XCTFail("seed failed: \(error)") } }) else { return }
        final class Page: @unchecked Sendable { let lock = NSLock(); var open = true; var value: Bool { lock.withLock { open } } }
        let page = Page(), chunk = r.ids[0]
        r.bottom.observe = { operation,name in
            if operation == "read-open",name?.hasSuffix(".source.wav") == true { page.lock.withLock { page.open = false } }
        }
        guard await hubComplete({
            do { _ = try await r.owner.readSource(chunk:chunk,authorized:{ page.value }); XCTFail("a read whose page closed is discarded") } catch {}
        }) else { return }
        r.bottom.observe = nil
        XCTAssertNotEqual(r.owner.state,.unavailable)
        guard await hubComplete({
            do { let bytes = try await r.owner.readSource(chunk:chunk,authorized:{true}); XCTAssertEqual(bytes.prefix(4),Data("RIFF".utf8)); XCTAssertEqual(bytes.count,16_044) }
            catch { XCTFail("the store failed after a revoked read: \(error)") }
        }) else { return }
        guard await hubComplete({ do { try await r.detach() } catch { XCTFail("detach failed") } }) else { return }
    }
}
