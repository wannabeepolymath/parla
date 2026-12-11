import XCTest
@testable import ParlaCore

final class LinkProviderScopeTests: XCTestCase {
    /// A key saved on the Keys page must be the one AI Cleanup reads for the same server.
    func testScopesMatchCleanupScopes() throws {
        XCTAssertEqual(LinkProvider.anthropic.scope, .anthropic)
        let urls: [LinkProvider: String] = [
            .openai: "https://api.openai.com/v1",
            .openrouter: "https://openrouter.ai/api/v1",
            .deepinfra: "https://api.deepinfra.com/v1/openai",
            .google: "https://generativelanguage.googleapis.com/v1beta/openai",
        ]
        for (provider, url) in urls {
            XCTAssertEqual(provider.scope, try CredentialScope.compatible(url), provider.rawValue)
            XCTAssertEqual(provider.scope.account, "openai-compatible|" + url, provider.rawValue)
        }
        // The same server typed with a trailing slash or upper-case host still lands in that slot.
        XCTAssertEqual(LinkProvider.openai.scope, try CredentialScope.compatible("https://API.openai.com/v1/"))
        XCTAssertEqual(Set(LinkProvider.allCases.map(\.scope)).count, LinkProvider.allCases.count)
    }

    func testDeepgramAccountName() {
        XCTAssertEqual(CredentialScope.deepgram.account, "deepgram")
        XCTAssertEqual(CredentialScope.deepgram.baseURL, "https://api.deepgram.com")
        XCTAssertEqual(LinkProvider.deepgram.scope, .deepgram)
    }
}
