import Darwin
import Foundation
import ParlaCore
import Security

/// Checks who is on the other end of an accepted link socket.
protocol LinkPeerVerifying {
    func verify(socket: Int32) -> Bool
}

/// Live check: the peer's audit token must belong to Witty, signed by Parla's
/// own team. The team ID is read from Parla's signature at runtime.
struct SignedPeerVerifier: LinkPeerVerifying {
    static let wittyBundleID = "app.heywitty.witty"
    let requirement: SecRequirement

    /// nil when Parla itself has no team signature (source/dev builds).
    init?(peerIdentifier: String = Self.wittyBundleID) {
        var me: SecCode?, staticMe: SecStaticCode?, info: CFDictionary?, req: SecRequirement?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &staticMe) == errSecSuccess, let staticMe,
              SecCodeCopySigningInformation(staticMe, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              SecRequirementCreateWithString(
                  "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(peerIdentifier)\"" as CFString,
                  [], &req) == errSecSuccess, let req
        else { return nil }
        requirement = req
    }

    func verify(socket: Int32) -> Bool {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0 else { return false }
        var code: SecCode?
        let attrs = [kSecGuestAttributeAudit: withUnsafeBytes(of: &token) { Data($0) }] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

/// Runs `body` on the main actor from any thread: inline on main, queued otherwise
/// (a bare `MainActor.assumeIsolated` traps off main).
func onMainActor(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(body) }
    else { DispatchQueue.main.async { MainActor.assumeIsolated(body) } }
}

#if DEBUG
private struct UnsignedPeerAllowed: LinkPeerVerifying { func verify(socket: Int32) -> Bool { true } }
#endif

/// Parla's end of the Witty link: listens on a Unix socket, accepts one
/// verified Witty connection at a time, sends Parla's states, delivers Witty's
/// messages on the main actor.
@MainActor
final class WittyLink {
    static let shared = WittyLink(socketPath: defaultSocketPath, verifier: liveVerifier())

    static var defaultSocketPath: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Parla/link.sock").path
    }

    private static func liveVerifier() -> LinkPeerVerifying? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARLA_LINK_ALLOW_UNSIGNED"] == "1" { return UnsignedPeerAllowed() }
        #endif
        return SignedPeerVerifier()
    }

    private(set) var isListening = false
    private(set) var isConnected = false
    private(set) var peerVersion: Int?
    /// Falls to false on `notch: false` or when the connection drops.
    private(set) var wittyShowsNotch = false
    /// A v1 Witty is connected and drawing the notch, so it receives Parla's states.
    var drawsParlaStates: Bool { isConnected && wittyShowsNotch && peerVersion == ParlaLinkOutgoing.version }
    /// Parla's current readiness; read on connect and by `readinessChanged()`.
    var readiness: @MainActor () -> WittyLinkReadiness = { .isReady }
    private var sentReadiness: WittyLinkReadiness?
    var onMessage: (WittyLinkMessage) -> Void = { _ in }
    /// `drawsParlaStates` fell: Witty quit, dropped, or said `notch: false`.
    var onNotchReleased: () -> Void = {}
    /// `drawsParlaStates` rose: a v1 Witty now draws the notch.
    var onNotchTaken: () -> Void = {}
    private var announcedDraws = false

    private let socketPath: String
    private let verifier: LinkPeerVerifying?
    private var listener: DispatchSourceRead?
    private var connection: DispatchSourceRead?
    private var connectionFD: Int32 = -1
    private var framer = LinkLineFramer()

    /// `verifier: nil` disables the link (unsigned build): no socket is created.
    init(socketPath: String, verifier: LinkPeerVerifying?) {
        self.socketPath = socketPath
        self.verifier = verifier
    }

    func start() {
        guard !isListening else { return }
        guard verifier != nil else {
            NSLog("Parla: Witty link off (this build has no team signature)")
            return
        }
        let dir = (socketPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        } catch {
            NSLog("Parla: Witty link off (socket directory: %@)", "\(error)")
            return
        }
        // Another Parla already serving this path keeps it; only a dead file is removed.
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        let live = Self.connect(probe, path: socketPath)
        let probeErr = errno
        close(probe)
        if live { NSLog("Parla: Witty link off (socket already served)"); return }
        if probeErr == ECONNREFUSED { unlink(socketPath) }
        else if probeErr != ENOENT { NSLog("Parla: Witty link off (probe errno %d)", probeErr); return }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, Self.withAddress(socketPath, { bind(fd, $0, $1) }) == 0,
              chmod(socketPath, 0o600) == 0, listen(fd, 4) == 0 else {
            NSLog("Parla: Witty link off (listen errno %d)", errno)
            if fd >= 0 { close(fd) }
            return
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        // ponytail: sources run on the main queue; link traffic is a few small lines.
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptPending(fd) } }
        src.setCancelHandler { close(fd) }
        src.resume()
        listener = src
        isListening = true
    }

    /// Stops listening, drops the connection and removes the socket file.
    func stop() {
        guard isListening else { return }
        dropConnection()
        listener?.cancel()
        listener = nil
        unlink(socketPath)
        isListening = false
    }

    /// Writes one message to Witty. Beyond `hello`, only a v1 peer gets messages.
    func send(_ m: ParlaLinkOutgoing) {
        guard connectionFD >= 0 else { return }
        if case .hello = m {} else if peerVersion != ParlaLinkOutgoing.version { return }
        let data = m.encoded()
        let written = data.withUnsafeBytes { write(connectionFD, $0.baseAddress, $0.count) }
        // A peer that stops reading is dropped rather than blocking the main thread.
        if written != data.count { dropConnection() }
    }

    private func acceptPending(_ listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            // A peer that already hung up fails setsockopt; writing to it would raise SIGPIPE.
            var on: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  verifier?.verify(socket: fd) == true else { close(fd); continue }
            dropConnection() // one connection at a time; the newest Witty wins
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readPending(fd) } }
            src.setCancelHandler { close(fd) }
            src.resume()
            connection = src
            connectionFD = fd
            framer = LinkLineFramer()
            isConnected = true
            sendHello(readiness())
        }
    }

    /// Re-reads readiness and sends a new `hello` only when it differs from the last one sent.
    func readinessChanged() {
        guard isConnected else { return }
        let now = readiness()
        if now != sentReadiness { sendHello(now) }
    }

    private func sendHello(_ r: WittyLinkReadiness) {
        sentReadiness = r
        send(.hello(ready: r.ready, reason: r.reason))
    }

    private func readPending(_ fd: Int32) {
        guard fd == connectionFD else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &buf, buf.count)
        if n < 0, errno == EAGAIN || errno == EINTR { return }
        guard n > 0, let lines = try? framer.append(Data(buf[0..<n])) else { return dropConnection() }
        for line in lines {
            guard let m = WittyLinkMessage.decode(line) else { continue }
            switch m {
            case let .hello(v, notch): peerVersion = v; wittyShowsNotch = notch
            case let .notch(available): wittyShowsNotch = available
            default: break
            }
            announceDraws()
            onMessage(m)
            guard fd == connectionFD else { return } // a callback may have dropped us
        }
    }

    private func dropConnection() {
        connection?.cancel()
        connection = nil
        connectionFD = -1
        isConnected = false
        sentReadiness = nil
        wittyShowsNotch = false
        peerVersion = nil
        announceDraws()
    }

    /// Signals each edge of `drawsParlaStates` once.
    private func announceDraws() {
        let now = drawsParlaStates
        guard now != announcedDraws else { return }
        announcedDraws = now
        if now { onNotchTaken() } else { onNotchReleased() }
    }

    nonisolated static func connect(_ fd: Int32, path: String) -> Bool {
        withAddress(path) { Darwin.connect(fd, $0, $1) } == 0
    }

    private nonisolated static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { errno = ENAMETOOLONG; return -1 }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}
