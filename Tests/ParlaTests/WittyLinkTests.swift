import AppKit
import XCTest
import Darwin
@testable import ParlaCore
@testable import Parla

private struct RejectingVerifier: LinkPeerVerifying { func verify(socket: Int32) -> Bool { false } }
private struct AcceptingVerifier: LinkPeerVerifying { func verify(socket: Int32) -> Bool { true } }

/// Connects to `path` and reads until EOF or the first newline, off the main
/// thread so the link's main-queue sources keep running.
private func readFirstLine(_ path: String) async -> Data? {
    await withCheckedContinuation { done in
        DispatchQueue.global().async {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(fd) }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            guard WittyLink.connect(fd, path: path) else { return done.resume(returning: nil) }
            var got = Data(), buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = read(fd, &buf, buf.count)
                if n <= 0 { break }
                got.append(contentsOf: buf[0..<n])
                if got.contains(0x0A) { break }
            }
            done.resume(returning: got)
        }
    }
}

@MainActor
final class WittyLinkTests: XCTestCase {
    private var dir = ""
    private var path: String { dir + "/link.sock" }

    override func setUp() {
        dir = "/tmp/pl-\(UUID().uuidString.prefix(8))/Parla"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: (dir as NSString).deletingLastPathComponent)
    }

    func testUnverifiedPeerIsClosedBeforeAnySend() async {
        let link = WittyLink(socketPath: path, verifier: RejectingVerifier())
        link.start()
        defer { link.stop() }
        XCTAssertTrue(link.isListening)
        let got = await readFirstLine(path)
        XCTAssertEqual(got, Data())
        XCTAssertFalse(link.isConnected)
    }

    func testVerifiedPeerGetsHello() async {
        let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        link.start()
        defer { link.stop() }
        let got = await readFirstLine(path)
        XCTAssertEqual(got.map { String(decoding: $0, as: UTF8.self) }, #"{"ready":true,"t":"hello","v":1}"# + "\n")
    }

    func testSecondServerOnLiveSocketDoesNotStealIt() async {
        let a = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        a.start()
        defer { a.stop() }
        let b = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        b.start()
        defer { b.stop() }
        XCTAssertTrue(a.isListening)
        XCTAssertFalse(b.isListening)
        let got = await readFirstLine(path)
        XCTAssertEqual(got?.last, 0x0A, "A still accepts and says hello")
    }

    func testStaleSocketFileIsReplaced() {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // A crashed Parla leaves a bound socket file nobody listens on.
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let dead = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(dead, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(dead)
        XCTAssertEqual(bound, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        link.start()
        defer { link.stop() }
        XCTAssertTrue(link.isListening)
    }

    func testSocketFileIs0600AndDirectory0700() {
        let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        link.start()
        defer { link.stop() }
        var s = stat(), d = stat()
        XCTAssertEqual(stat(path, &s), 0)
        XCTAssertEqual(stat(dir, &d), 0)
        XCTAssertEqual(s.st_mode & 0o777, 0o600)
        XCTAssertEqual(d.st_mode & 0o777, 0o700)
    }

    func testNotchReleasedWhenWittyQuits() async {
        let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        link.start()
        defer { link.stop() }
        var released = 0
        link.onNotchReleased = { released += 1 }
        let path = self.path
        // Witty: connect, say hello with the notch, then quit.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                if WittyLink.connect(fd, path: path) {
                    let hello = Array(#"{"t":"hello","v":1,"notch":true}"#.utf8) + [0x0A]
                    _ = write(fd, hello, hello.count)
                    usleep(300_000)
                }
                close(fd)
                done.resume()
            }
        }
        for _ in 0..<50 where released == 0 { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(released, 1)
        XCTAssertFalse(link.wittyShowsNotch)
        XCTAssertFalse(link.isConnected)
    }

    /// Connects as Witty, sends `hello`, and returns the open socket (the caller closes it).
    private func connectWitty(hello: String) async -> Int32 {
        let path = self.path
        let fd = await withCheckedContinuation { (done: CheckedContinuation<Int32, Never>) in
            DispatchQueue.global().async {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                if WittyLink.connect(fd, path: path) {
                    let line = Array(hello.utf8) + [0x0A]
                    _ = write(fd, line, line.count)
                }
                done.resume(returning: fd)
            }
        }
        return fd
    }

    private func writeLine(_ fd: Int32, _ line: String) {
        let bytes = Array(line.utf8) + [0x0A]
        _ = write(fd, bytes, bytes.count)
    }

    func testNotchFalseFiresRelease() async {
        let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        link.start()
        defer { link.stop() }
        var taken = 0, released = 0
        link.onNotchTaken = { taken += 1 }
        link.onNotchReleased = { released += 1 }
        let fd = await connectWitty(hello: #"{"t":"hello","v":1,"notch":true}"#)
        defer { close(fd) }
        for _ in 0..<50 where taken == 0 { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(taken, 1)
        writeLine(fd, #"{"t":"notch","available":false}"#)
        for _ in 0..<50 where released == 0 { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(released, 1)
        XCTAssertTrue(link.isConnected)
        XCTAssertFalse(link.drawsParlaStates)
    }

    func testIdleBarFollowsWittyNotch() async throws {
        let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
        link.start()
        defer { link.stop() }
        let hud = HUD()
        let panel = try XCTUnwrap(Mirror(reflecting: hud).children.first { $0.label == "panel" }?.value as? NSPanel)
        panel.alphaValue = 0
        hud.wittyDraws = { link.drawsParlaStates }
        hud.sendToWitty = { link.send($0) }
        link.onNotchTaken = { hud.wittyTookNotch() }
        link.onNotchReleased = { hud.wittyReleasedNotch() }
        defer { hud.wittyDraws = { false }; hud.showAlways = false; hud.hide(); panel.orderOut(nil) }
        hud.showAlways = true // startup shows the idle bar before Witty connects
        XCTAssertTrue(panel.isVisible)
        let fd = await connectWitty(hello: #"{"t":"hello","v":1,"notch":true}"#)
        defer { close(fd) }
        for _ in 0..<50 where panel.isVisible { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(panel.isVisible, "Witty's notch replaces the idle bar")
        writeLine(fd, #"{"t":"notch","available":false}"#)
        for _ in 0..<50 where !panel.isVisible { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(panel.isVisible, "idle bar back")
    }

    func testOnlyV1WittyDrawsParlaStates() async {
        for (hello, draws) in [(#"{"t":"hello","v":2,"notch":true}"#, false), (#"{"t":"hello","v":1,"notch":true}"#, true)] {
            let link = WittyLink(socketPath: path, verifier: AcceptingVerifier())
            link.start()
            let fd = await connectWitty(hello: hello)
            for _ in 0..<50 where !link.wittyShowsNotch { try? await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertTrue(link.wittyShowsNotch, hello)
            XCTAssertEqual(link.drawsParlaStates, draws, hello)
            // The pill follows: a v2 Witty that gets nothing leaves Parla's pill showing.
            let hud = HUD()
            let panel = try? XCTUnwrap(Mirror(reflecting: hud).children.first { $0.label == "panel" }?.value as? NSPanel)
            panel?.alphaValue = 0
            hud.wittyDraws = { link.drawsParlaStates }
            hud.show(.listening(command: false))
            XCTAssertEqual(panel?.isVisible, !draws, hello)
            hud.wittyDraws = { false }
            hud.hide()
            close(fd)
            link.stop()
        }
    }

    func testNoVerifierMeansNoSocket() {
        let link = WittyLink(socketPath: path, verifier: nil)
        link.start()
        XCTAssertFalse(link.isListening)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}
