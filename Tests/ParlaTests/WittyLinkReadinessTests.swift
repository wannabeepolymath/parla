import XCTest
import Darwin
@testable import ParlaCore
@testable import Parla

private struct AcceptingVerifier: LinkPeerVerifying { func verify(socket: Int32) -> Bool { true } }

@MainActor
final class WittyLinkReadinessTests: XCTestCase {
    private func eval(model: Bool = true, mic: Bool = true, ax: Bool = true, safeStart: Bool = false, meeting: Bool = false) -> WittyLinkReadiness {
        WittyLinkReadiness.evaluate(modelInstalled: model, micAllowed: mic, accessibilityAllowed: ax, safeStart: safeStart, meetingActive: meeting)
    }

    func testSafeStartWinsOverEverything() {
        XCTAssertEqual(eval(model: false, mic: false, ax: false, safeStart: true, meeting: true), .init(ready: false, reason: "safeStart"))
    }

    func testMissingModelWinsOverPermissionsAndMeeting() {
        XCTAssertEqual(eval(model: false, mic: false, meeting: true), .init(ready: false, reason: "model"))
    }

    func testMicOrAccessibilityMissingIsPermissions() {
        XCTAssertEqual(eval(mic: false, meeting: true), .init(ready: false, reason: "permissions"))
        XCTAssertEqual(eval(ax: false), .init(ready: false, reason: "permissions"))
    }

    func testMeetingActiveIsMeeting() {
        XCTAssertEqual(eval(meeting: true), .init(ready: false, reason: "meeting"))
    }

    func testAllGoodIsReady() {
        XCTAssertEqual(eval(), .init(ready: true, reason: nil))
    }

    func testSafeStartOnWithAppleSpeechIsReady() throws {
        let root = URL(fileURLWithPath: "/tmp/pl-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let core = RecognitionPreparation(storage: { try PrivatePreparationStorage(root: root.appendingPathComponent("v1")) })
        let preparation = NativePreparation(core: core)
        let consent = UUID()
        try core.prepareConsent(consent)
        var settings = Settings()
        settings.recognitionEngine = .appleSpeech; settings.appleSpeechLocale = "en-US"
        settings.nativePreparationSafeStartEnabled = true; settings.nativePreparationConsent = consent
        preparation.configure(settings, epoch: UUID())
        XCTAssertEqual(preparation.snapshot.status, .unsupportedSelection, "the raw status alone would read as blocked")
        XCTAssertFalse(AppDelegate.safeStartBlocks(preparation, request: RecognitionRequest(settings: settings)))
    }

    func testModelInstallFlipsReadyWithoutReconnect() async {
        let dir = "/tmp/pl-\(UUID().uuidString.prefix(8))/Parla"
        defer { try? FileManager.default.removeItem(atPath: (dir as NSString).deletingLastPathComponent) }
        let path = dir + "/link.sock"
        var installed = false
        let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        link.readiness = { WittyLinkReadiness.evaluate(modelInstalled: installed, micAllowed: true, accessibilityAllowed: true, safeStart: false, meetingActive: false) }
        link.start()
        defer { link.stop() }
        link.readinessChanged() // not connected yet: nothing to send

        // Witty: one connection, read every line until Parla goes quiet.
        let lines = Task.detached { () -> [String] in
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(fd) }
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            guard WittyLink.connect(fd, path: path) else { return [] }
            var got = Data(), buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = read(fd, &buf, buf.count)
                if n <= 0 { break }
                got.append(contentsOf: buf[0..<n])
            }
            return String(decoding: got, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        for _ in 0..<50 where !link.isConnected { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(link.isConnected)
        link.readinessChanged() // unchanged: no second hello
        installed = true
        link.readinessChanged()
        link.readinessChanged() // unchanged again
        let got = await lines.value
        XCTAssertEqual(got, [#"{"ready":false,"reason":"model","t":"hello","v":1}"#, #"{"ready":true,"t":"hello","v":1}"#])
    }
}
