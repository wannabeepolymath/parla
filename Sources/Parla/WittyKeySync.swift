import Foundation
import ParlaCore

/// Shares provider keys with a linked Witty. Witty asks for consent; Parla mirrors its
/// `share` and lets the Keys page switch send `share` back. Only fingerprints travel until
/// a key is missing on one side. Key values are never logged or kept outside Keychain.
@MainActor
final class WittyKeySync: ObservableObject {
    static let shared = WittyKeySync(credentials: .shared, defaults: .standard,
                                     send: { WittyLink.shared.send($0) },
                                     linkReady: { WittyLink.shared.peerVersion == ParlaLinkOutgoing.version })
    private static let sharingKey = "wittyKeySharing"

    @Published private(set) var sharing: Bool
    @Published private(set) var conflicts: [LinkProvider] = []
    /// Bumped after a received key is saved, so the Keys page re-reads its statuses.
    @Published private(set) var receivedSaves = 0
    /// Saves a received key through the app's credential save path (set at launch).
    var save: ((CredentialScope, String) throws -> Void)?

    private let credentials: CredentialStore
    private let defaults: UserDefaults
    private let send: (ParlaLinkOutgoing) -> Void
    /// True once Witty's v1 `hello` arrived on the current connection.
    private let linkReady: () -> Bool
    /// The provider whose received key is being saved; its save isn't sent back.
    private var receiving: LinkProvider?
    /// "Use Witty's" was chosen; re-index once Witty's key for it is saved.
    private var awaitingWitty: Set<LinkProvider> = []

    init(credentials: CredentialStore, defaults: UserDefaults,
         send: @escaping (ParlaLinkOutgoing) -> Void, linkReady: @escaping () -> Bool) {
        self.credentials = credentials; self.defaults = defaults
        self.send = send; self.linkReady = linkReady
        sharing = defaults.bool(forKey: Self.sharingKey)
    }

    func handle(_ m: WittyLinkMessage) {
        guard linkReady() else { return } // nothing before Witty's v1 hello
        switch m {
        case .hello:
            conflicts = []; awaitingWitty = []
            if sharing { sendIndex() } // reconnect while sharing
        case let .share(on):
            apply(on)
            if on { sendIndex() }
        case let .keyIndex(items):
            guard sharing else { return }
            let theirs = Dictionary(items.compactMap { i in LinkProvider(rawValue: i.p).map { ($0, i.fp) } },
                                    uniquingKeysWith: { a, _ in a })
            // Keys only Parla has aren't pushed: Witty asks for them with keyWant.
            var want: [String] = [], clash: [LinkProvider] = []
            for p in LinkProvider.allCases {
                guard let fp = theirs[p] else { continue }
                switch credentials.read(p.scope, interactive: false) {
                case .missing: want.append(p.rawValue)
                case let .value(key) where fp != LinkKeyFingerprint.of(key): clash.append(p)
                default: break // same key, or ours needs a prompt
                }
            }
            conflicts = clash
            if !want.isEmpty { send(.keyWant(want)) }
        case let .keyWant(ids):
            guard sharing else { return }
            for p in ids.compactMap(LinkProvider.init(rawValue:)) { put(p) }
        case let .keyPut(provider, key):
            guard sharing else { return }
            guard let p = LinkProvider(rawValue: provider), let save else {
                return NSLog("Parla: ignored a Witty key for %@", provider)
            }
            receiving = p
            defer { receiving = nil }
            do {
                try save(p.scope, key)
                conflicts.removeAll { $0 == p }
                receivedSaves += 1
                if awaitingWitty.remove(p) != nil { sendIndex() } // "Use Witty's" is done
            } catch {
                NSLog("Parla: couldn't save Witty's %@ key: %@", p.rawValue, (error as? CredentialFailure)?.description ?? "error")
            }
        case .notch: break
        }
    }

    /// The Keys page switch.
    func setSharing(_ on: Bool) {
        apply(on)
        send(.share(on: on))
        if on { sendIndex() }
    }

    /// A key was saved in Parla (Keys page or AI Cleanup): the newest save wins on both sides.
    func localSaved(_ p: LinkProvider) {
        guard sharing, p != receiving, linkReady() else { return }
        conflicts.removeAll { $0 == p }
        put(p)
    }

    /// The conflict card: send Parla's key, or ask for Witty's (its `keyPut` clears the card).
    func resolve(_ p: LinkProvider, useParla: Bool) {
        guard sharing, linkReady() else { return }
        // Re-index once Parla holds the chosen key, so a crossed resolution (Witty chose the other
        // way at the same moment) shows the conflict again instead of silently swapping keys.
        if useParla { conflicts.removeAll { $0 == p }; put(p); sendIndex() }
        else { awaitingWitty.insert(p); send(.keyWant([p.rawValue])) }
    }

    private func apply(_ on: Bool) {
        sharing = on
        defaults.set(on, forKey: Self.sharingKey)
        if !on { conflicts = []; awaitingWitty = [] }
    }

    private func sendIndex() {
        send(.keyIndex(LinkProvider.allCases.compactMap { p in
            guard case let .value(key) = credentials.read(p.scope, interactive: false) else { return nil }
            return LinkKeyFingerprint(p: p.rawValue, fp: LinkKeyFingerprint.of(key))
        }))
    }

    private func put(_ p: LinkProvider) {
        guard case let .value(key) = credentials.read(p.scope, interactive: false) else { return }
        send(.keyPut(provider: p.rawValue, key: key))
    }
}
