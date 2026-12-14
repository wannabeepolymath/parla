import Darwin
import XCTest
import ParlaCore
@testable import Parla

@MainActor
final class WittyKeySyncTests: XCTestCase {
    private var backend: FakeCredentialBackend!
    private var sent: [ParlaLinkOutgoing] = []
    private var linkReady = true
    private var saved: [(CredentialScope, String)] = []
    private var saveError: Error?
    private var removed: [CredentialScope] = []

    override func setUp() {
        backend = FakeCredentialBackend()
        sent = []; saved = []; removed = []; linkReady = true; saveError = nil
    }

    private func makeSync() -> WittyKeySync {
        let credentials = CredentialStore(backend: backend)
        let sync = WittyKeySync(credentials: credentials,
                                send: { [unowned self] in sent.append($0) },
                                linkReady: { [unowned self] in linkReady })
        sync.save = { [unowned self] scope, key in
            if let saveError { throw saveError }
            saved.append((scope, key)); try credentials.replace(key, scope: scope)
        }
        sync.remove = { [unowned self] scope in
            removed.append(scope); backend.values[scope] = nil
            sync.localRemoved(LinkProvider.allCases.first { $0.scope == scope }!, fp: "echo") // the Hub's hook: never echoed
        }
        return sync
    }

    private func fp(_ key: String) -> String { LinkKeyFingerprint.of(key) }

    func testNotSharingSendsNothing() {
        backend.values[.anthropic] = "sk-ant"
        let sync = makeSync()
        sync.handle(.hello(v: 1, notch: true))
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "openai", fp: fp("sk-o"))]))
        sync.handle(.keyWant(["anthropic"]))
        sync.handle(.keyPut(provider: "openai", key: "sk-o"))
        sync.localSaved(.anthropic)
        XCTAssertFalse(sync.sharing)
        XCTAssertEqual(sent, [])
        XCTAssertTrue(saved.isEmpty)
        XCTAssertNil(backend.values[LinkProvider.openai.scope])
    }

    func testMissingKeysFlowBothWays() {
        backend.values[.anthropic] = "sk-ant"
        let sync = makeSync()
        sync.handle(.share(on: true))
        XCTAssertTrue(sync.sharing)
        XCTAssertEqual(sent, [.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-ant"))])])
        sent = []
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "openai", fp: fp("sk-o"))]))
        XCTAssertEqual(sent, [.keyWant(["openai"])], "Parla's own keys wait for Witty's keyWant")
        sent = []
        sync.handle(.keyWant(["anthropic", "deepgram"])) // deepgram isn't held: nothing for it
        XCTAssertEqual(sent, [.keyPut(provider: "anthropic", key: "sk-ant")])
        // Index and put reads never prompt (the save path's own verification read may).
        XCTAssertFalse(backend.interactiveReads.isEmpty)
        XCTAssertFalse(backend.interactiveReads.contains(true))
        sync.handle(.keyPut(provider: "openai", key: "sk-o"))
        XCTAssertEqual(backend.values[LinkProvider.openai.scope], "sk-o")
        XCTAssertEqual(sync.conflicts, [])
    }

    func testDifferentFingerprintsBecomeConflictAndCopyNothing() {
        backend.values[.anthropic] = "sk-parla"
        let sync = makeSync()
        sync.handle(.share(on: true)); sent = []
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-witty"))]))
        XCTAssertEqual(sync.conflicts, [.anthropic])
        XCTAssertEqual(sent, [])
        XCTAssertEqual(backend.values[.anthropic], "sk-parla")
        // Same fingerprint on the next index: nothing to do, and the conflict is gone.
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-parla"))]))
        XCTAssertEqual(sync.conflicts, [])
        XCTAssertEqual(sent, [])
    }

    func testResolveUseParlaSendsKeyPut() {
        backend.values[.anthropic] = "sk-parla"
        let sync = makeSync()
        sync.handle(.share(on: true))
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-witty"))])); sent = []
        sync.resolve(.anthropic, useParla: true)
        XCTAssertEqual(sent, [.keyPut(provider: "anthropic", key: "sk-parla"),
                              .keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-parla"))])])
        XCTAssertEqual(sync.conflicts, [])
        // Witty chose its own key at the same moment: its index still differs, so the card returns.
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-witty"))]))
        XCTAssertEqual(sync.conflicts, [.anthropic])
    }

    func testResolveUseWittyAsksAndStoresItsKey() {
        backend.values[.anthropic] = "sk-parla"
        let sync = makeSync()
        sync.handle(.share(on: true))
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-witty"))])); sent = []
        sync.resolve(.anthropic, useParla: false)
        XCTAssertEqual(sent, [.keyWant(["anthropic"])], "no index with Parla's old fingerprint")
        sent = []
        sync.handle(.keyPut(provider: "anthropic", key: "sk-witty"))
        XCTAssertEqual(backend.values[.anthropic], "sk-witty")
        XCTAssertEqual(sync.conflicts, [])
        XCTAssertEqual(sent, [.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-witty"))])])
        // Later keyPuts (newest save wins) don't re-index.
        sent = []
        sync.handle(.keyPut(provider: "anthropic", key: "sk-witty-2"))
        XCTAssertEqual(sent, [])
    }

    func testLocalSaveSendsKeyPutOnlyWhenSharing() {
        backend.values[.anthropic] = "sk-ant"
        let sync = makeSync()
        sync.localSaved(.anthropic)
        XCTAssertEqual(sent, [])
        sync.handle(.share(on: true)); sent = []
        sync.localSaved(.anthropic)
        XCTAssertEqual(sent, [.keyPut(provider: "anthropic", key: "sk-ant")])
        sync.handle(.share(on: false)); sent = []
        XCTAssertFalse(sync.sharing)
        sync.localSaved(.anthropic)
        XCTAssertEqual(sent, [])
    }

    func testReceivedKeyIsNotEchoedBack() {
        let sync = makeSync()
        sync.handle(.share(on: true)); sent = []
        // The app's save path reports every save, including this one.
        sync.save = { [unowned self, unowned sync] scope, key in
            backend.values[scope] = key; sync.localSaved(.openai)
        }
        sync.handle(.keyPut(provider: "openai", key: "sk-o"))
        XCTAssertEqual(backend.values[LinkProvider.openai.scope], "sk-o")
        XCTAssertEqual(sent, [])
    }

    func testKeyMessagesIgnoredBeforeV1Hello() {
        backend.values[.anthropic] = "sk-ant"
        linkReady = false
        let sync = makeSync()
        sync.handle(.share(on: true))
        sync.handle(.keyPut(provider: "openai", key: "sk-o"))
        XCTAssertFalse(sync.sharing)
        XCTAssertEqual(sent, [])
        XCTAssertNil(backend.values[LinkProvider.openai.scope])
    }

    func testSharingNeedsWittysShareOnEachConnection() {
        backend.values[.anthropic] = "sk-ant"
        let sync = makeSync()
        sync.handle(.share(on: true)); sent = []
        sync.handle(.hello(v: 1, notch: true)) // reconnect: Witty may have turned sharing off meanwhile
        XCTAssertFalse(sync.sharing, "unconfirmed until Witty's share")
        sync.localSaved(.anthropic)
        sync.handle(.keyWant(["anthropic"]))
        XCTAssertEqual(sent, [])
        sync.handle(.share(on: true))
        XCTAssertEqual(sent, [.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-ant"))])])
        sent = []
        sync.handle(.hello(v: 1, notch: true))
        sync.handle(.share(on: false))
        XCTAssertFalse(sync.sharing)
        XCTAssertEqual(sent, [])
    }

    func testRelaunchWaitsForWittysShare() {
        backend.values[.anthropic] = "sk-ant"
        makeSync().handle(.share(on: true))
        sent = []
        let relaunched = makeSync()
        XCTAssertFalse(relaunched.sharing)
        relaunched.handle(.hello(v: 1, notch: true))
        relaunched.localSaved(.anthropic)
        XCTAssertEqual(sent, [])
    }

    func testParlaSwitchSendsShare() {
        backend.values[.anthropic] = "sk-ant"
        let sync = makeSync()
        sync.setSharing(true)
        XCTAssertTrue(sync.sharing)
        XCTAssertEqual(sent, [.share(on: true), .keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-ant"))])])
        sent = []
        sync.setSharing(false)
        XCTAssertFalse(sync.sharing)
        XCTAssertEqual(sent, [.share(on: false)])
    }

    func testKeyNeedingPromptIsSkippedAndNotRequested() {
        backend.values[.anthropic] = "sk-ant"
        backend.readState = .denied
        let sync = makeSync()
        sync.handle(.share(on: true))
        XCTAssertEqual(sent, [.keyIndex([])])
        sent = []
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "anthropic", fp: fp("sk-witty"))]))
        XCTAssertEqual(sent, [])
        XCTAssertEqual(sync.conflicts, [])
        XCTAssertFalse(backend.interactiveReads.contains(true))
    }

    func testWittyRemovingTheSameKeyRemovesParlasCopyOnly() {
        backend.values[.anthropic] = "sk-ant"; backend.values[LinkProvider.openai.scope] = "sk-parla-o"
        let sync = makeSync()
        sync.handle(.keyRemove(provider: "anthropic", fp: fp("sk-ant"))) // sharing off: ignored
        XCTAssertEqual(backend.values[.anthropic], "sk-ant")
        sync.handle(.share(on: true)); sent = []
        sync.handle(.keyIndex([LinkKeyFingerprint(p: "openai", fp: fp("sk-witty-o"))]))
        XCTAssertEqual(sync.conflicts, [.openai])
        sync.handle(.keyRemove(provider: "openai", fp: fp("sk-witty-o"))) // a different key is Parla's own
        XCTAssertEqual(backend.values[LinkProvider.openai.scope], "sk-parla-o")
        sync.handle(.keyRemove(provider: "anthropic", fp: fp("sk-ant")))
        XCTAssertNil(backend.values[.anthropic])
        XCTAssertEqual(removed, [.anthropic])
        XCTAssertEqual(sent, [], "a removal from Witty is not sent back")
        XCTAssertEqual(sync.receivedSaves, 1)
    }

    func testParlaRemovalReachesWittyWhileSharing() {
        let sync = makeSync()
        sync.localRemoved(.openai, fp: "ab")
        XCTAssertEqual(sent, [])
        sync.handle(.share(on: true)); sent = []
        sync.localRemoved(.openai, fp: "ab")
        XCTAssertEqual(sent, [.keyRemove(provider: "openai", fp: "ab")])
        sent = []; linkReady = false
        sync.localRemoved(.openai, fp: "ab")
        XCTAssertEqual(sent, [])
    }

    func testKeyPutNeverLogged() throws {
        let secret = "sk-never-log-\(UUID().uuidString)"
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("keysync-\(UUID()).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let fd = open(log.path, O_WRONLY)
        let savedErr = dup(2), savedOut = dup(1)
        fflush(stdout); fflush(stderr)
        dup2(fd, 2); dup2(fd, 1)
        do {
            NSLog("keysync-probe") // proves NSLog lands in the capture
            backend.values[.anthropic] = secret
            let sync = makeSync()
            sync.handle(.share(on: true))
            sync.handle(.keyIndex([]))
            sync.handle(.keyWant(["anthropic"]))
            sync.localSaved(.anthropic)
            sync.handle(.keyPut(provider: "openai", key: secret))
            saveError = CredentialFailure("Keychain access was denied.")
            sync.handle(.keyPut(provider: "google", key: secret)) // failed save is logged
            sync.handle(.keyPut(provider: "nope", key: secret))   // unknown provider is logged
        }
        fflush(stdout); fflush(stderr)
        dup2(savedErr, 2); dup2(savedOut, 1); close(savedErr); close(savedOut); close(fd)
        let captured = try String(contentsOf: log, encoding: .utf8)
        try? FileManager.default.removeItem(at: log)
        XCTAssertTrue(captured.contains("keysync-probe"))
        XCTAssertTrue(captured.contains("google"), "the failed save is logged by provider")
        XCTAssertFalse(captured.contains(secret))
        XCTAssertFalse(captured.contains(String(secret.suffix(12))))
    }
}
