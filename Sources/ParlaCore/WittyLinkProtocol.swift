import CryptoKit
import Foundation

/// Wire format of the Witty link: one JSON object per line, UTF-8, at most
/// 16 KiB per line. See docs/superpowers/specs/2026-12-11-witty-parla-link-design.md.
public enum LinkError: Error { case lineTooLong }

/// One provider's key fingerprint, as sent in `keyIndex` (`{p, fp}`).
public struct LinkKeyFingerprint: Codable, Equatable {
    public let p: String
    public let fp: String
    public init(p: String, fp: String) { self.p = p; self.fp = fp }

    /// First 16 lowercase hex chars of SHA-256 of the key.
    public static func of(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// What Witty sends.
public enum WittyLinkMessage: Equatable {
    case hello(v: Int, notch: Bool)
    case notch(available: Bool)
    case share(on: Bool)
    case keyIndex([LinkKeyFingerprint])
    case keyWant([String])
    case keyPut(provider: String, key: String)
    /// Witty removed its key; `fp` is that key's fingerprint, so Parla removes only the same key.
    case keyRemove(provider: String, fp: String)

    /// nil for malformed lines and unknown `t` values (forward compatible).
    public static func decode(_ line: Data) -> WittyLinkMessage? {
        struct Tag: Decodable { let t: String }
        struct Hello: Decodable { let v: Int; let notch: Bool }
        struct Notch: Decodable { let available: Bool }
        struct Share: Decodable { let on: Bool }
        struct Index: Decodable { let items: [LinkKeyFingerprint] }
        struct Want: Decodable { let p: [String] }
        struct Put: Decodable { let p: String; let key: String }
        struct Remove: Decodable { let p: String; let fp: String }
        let d = JSONDecoder()
        func get<M: Decodable>(_: M.Type) -> M? { try? d.decode(M.self, from: line) }
        switch get(Tag.self)?.t {
        case "hello": return get(Hello.self).map { .hello(v: $0.v, notch: $0.notch) }
        case "notch": return get(Notch.self).map { .notch(available: $0.available) }
        case "share": return get(Share.self).map { .share(on: $0.on) }
        case "keyIndex": return get(Index.self).map { .keyIndex($0.items) }
        case "keyWant": return get(Want.self).map { .keyWant($0.p) }
        case "keyPut": return get(Put.self).map { .keyPut(provider: $0.p, key: $0.key) }
        case "keyRemove": return get(Remove.self).map { .keyRemove(provider: $0.p, fp: $0.fp) }
        default: return nil
        }
    }
}

/// What Parla sends.
public enum ParlaLinkOutgoing: Equatable, Encodable {
    public static let version = 1

    case hello(ready: Bool, reason: String?)
    case state(String, text: String?)
    case share(on: Bool)
    case keyIndex([LinkKeyFingerprint])
    case keyWant([String])
    case keyPut(provider: String, key: String)
    /// Parla removed its key; `fp` is that key's fingerprint.
    case keyRemove(provider: String, fp: String)

    private enum K: String, CodingKey { case t, v, ready, reason, s, text, on, items, p, key, fp }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case let .hello(ready, reason):
            try c.encode("hello", forKey: .t); try c.encode(Self.version, forKey: .v)
            try c.encode(ready, forKey: .ready); try c.encodeIfPresent(reason, forKey: .reason)
        case let .state(s, text):
            try c.encode("state", forKey: .t); try c.encode(s, forKey: .s); try c.encodeIfPresent(text, forKey: .text)
        case let .share(on):
            try c.encode("share", forKey: .t); try c.encode(on, forKey: .on)
        case let .keyIndex(items):
            try c.encode("keyIndex", forKey: .t); try c.encode(items, forKey: .items)
        case let .keyWant(ids):
            try c.encode("keyWant", forKey: .t); try c.encode(ids, forKey: .p)
        case let .keyPut(provider, key):
            try c.encode("keyPut", forKey: .t); try c.encode(provider, forKey: .p); try c.encode(key, forKey: .key)
        case let .keyRemove(provider, fp):
            try c.encode("keyRemove", forKey: .t); try c.encode(provider, forKey: .p); try c.encode(fp, forKey: .fp)
        }
    }

    /// One line: sorted-key JSON plus `\n`.
    public func encoded() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // ponytail: only strings, bools, ints and arrays of them; encoding cannot fail.
        return try! e.encode(self) + Data([0x0A])
    }
}

/// Splits a byte stream into lines; a line past 16 KiB throws.
public struct LinkLineFramer {
    public static let maxLine = 16_384
    private var buffer = Data()
    public init() {}

    public mutating func append(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<nl])
            if line.count > Self.maxLine { throw LinkError.lineTooLong }
            lines.append(line)
            buffer = Data(buffer[buffer.index(after: nl)...])
        }
        if buffer.count > Self.maxLine { throw LinkError.lineTooLong }
        return lines
    }
}

// Log-safe printing: key values and dictated text never appear in a description.
extension WittyLinkMessage: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        switch self {
        case let .hello(v, notch): return "hello(v: \(v), notch: \(notch))"
        case let .notch(available): return "notch(available: \(available))"
        case let .share(on): return "share(on: \(on))"
        case let .keyIndex(items): return "keyIndex(\(items.map(\.p)))"
        case let .keyWant(ids): return "keyWant(\(ids))"
        case let .keyPut(provider, _): return "keyPut(provider: \(provider), key: <redacted>)"
        case let .keyRemove(provider, _): return "keyRemove(provider: \(provider))"
        }
    }
    public var debugDescription: String { description }
}

extension ParlaLinkOutgoing: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        switch self {
        case let .hello(ready, reason): return "hello(ready: \(ready), reason: \(reason ?? "nil"))"
        case let .state(s, text): return "state(\(s), text: \(text == nil ? "nil" : "<redacted>"))"
        case let .share(on): return "share(on: \(on))"
        case let .keyIndex(items): return "keyIndex(\(items.map(\.p)))"
        case let .keyWant(ids): return "keyWant(\(ids))"
        case let .keyPut(provider, _): return "keyPut(provider: \(provider), key: <redacted>)"
        case let .keyRemove(provider, _): return "keyRemove(provider: \(provider))"
        }
    }
    public var debugDescription: String { description }
}
