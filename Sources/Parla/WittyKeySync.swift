import Foundation
import ParlaCore

/// Shares provider keys with a linked Witty. Witty asks for consent and sends `share` after
/// every `hello`; Parla treats sharing as off on each connection until it arrives, and lets
/// the Keys page switch send `share` back. Only fingerprints travel until
/// a key is missing on one side. Key values are never logged or kept outside Keychain.
@MainActor
final class WittyKeySync: ObservableObject {
    static let shared = WittyKeySync(credentials: .shared,
                                     send: { WittyLink.shared.send($0) },
                                     linkReady: { WittyLink.shared.peerVersion == ParlaLinkOutgoing.version })

    /// Witty confirmed sharing on the current connection (or the Parla switch turned it on).
    @Published private(set) var sharing = false
    @Published private(set) var conflicts: [LinkProvider] = []
    /// Bumped after a received key is saved, so the Keys page re-reads its statuses.
    @Published private(set) var receivedSaves = 0
    /// Saves a received key through the app's credential save path (set at launch).
    var save: ((CredentialScope, String) throws -> Void)?
    /// Removes a key through the app's credential path when Witty removed the same key (set at launch).
    var remove: ((CredentialScope) throws -> Void)?

    private let credentials: CredentialStore
    private let send: (ParlaLinkOutgoing) -> Void
    /// True once Witty's v1 `hello` arrived on the current connection.
    private let linkReady: () -> Bool
    /// The provider whose received key is being saved; its save isn't sent back.
    private var receiving: LinkProvider?
    /// "Use Witty's" was chosen; re-index once Witty's key for it is saved.
    private var awaitingWitty: Set<LinkProvider> = []

    init(credentials: CredentialStore, send: @escaping (ParlaLinkOutgoing) -> Void, linkReady: @escaping () -> Bool) {
        self.credentials = credentials
        self.send = send; self.linkReady = linkReady
    }

    func handle(_ m: WittyLinkMessage) {
        guard linkReady() else { return } // nothing before Witty's v1 hello
        switch m {
        case .hello:
            apply(false) // a new connection: off until Witty's `share` confirms it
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
        case let .keyRemove(provider, fp):
            // Only the same key goes: a different Parla key is Parla's own. Never sent back.
            guard sharing, let p = LinkProvider(rawValue: provider), let remove,
                  case let .value(key) = credentials.read(p.scope, interactive: false), LinkKeyFingerprint.of(key) == fp else { return }
            receiving = p
            defer { receiving = nil }
            do {
                try remove(p.scope)
                conflicts.removeAll { $0 == p }
                receivedSaves += 1
            } catch {
                NSLog("Parla: couldn't remove the %@ key Witty removed: %@", p.rawValue, (error as? CredentialFailure)?.description ?? "error")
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

    /// A key was removed in Parla: Witty removes its copy if it is the same key.
    func localRemoved(_ p: LinkProvider, fp: String) {
        guard sharing, p != receiving, linkReady() else { return }
        conflicts.removeAll { $0 == p }
        send(.keyRemove(provider: p.rawValue, fp: fp))
    }

    /// The conflict card: send Parla's key, or ask for Witty's (its `keyPut` clears the card).
    func resolve(_ p: LinkProvider, useParla: Bool) {
        guard sharing, linkReady() else { return }
        // Re-index once Parla holds the chosen key so Witty's card clears. ponytail: a crossed
        // resolution (Witty chose the other way at the same moment) ends with the keys swapped;
        // accepted for one owner on one Mac.
        if useParla { conflicts.removeAll { $0 == p }; put(p); sendIndex() }
        else { awaitingWitty.insert(p); send(.keyWant([p.rawValue])) }
    }

    private func apply(_ on: Bool) {
        sharing = on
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
