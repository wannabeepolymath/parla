import XCTest
@testable import ParlaCore

final class WittyLinkProtocolTests: XCTestCase {
    func testFingerprintIsFirst16HexOfSHA256() {
        XCTAssertEqual(LinkKeyFingerprint.of("abc"), "ba7816bf8f01cfea")
    }

    func testDecodesNotchAndIgnoresUnknown() {
        XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"notch","available":false}"#.utf8)), .notch(available: false))
        XCTAssertNil(WittyLinkMessage.decode(Data(#"{"t":"later"}"#.utf8)))
    }

    func testDecodesEveryWittyMessage() {
        XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"hello","v":1,"notch":true}"#.utf8)), .hello(v: 1, notch: true))
        XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"share","on":true}"#.utf8)), .share(on: true))
        XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"keyIndex","items":[{"p":"openai","fp":"0123456789abcdef"}]}"#.utf8)),
                       .keyIndex([LinkKeyFingerprint(p: "openai", fp: "0123456789abcdef")]))
        XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"keyWant","p":["openai","deepgram"]}"#.utf8)), .keyWant(["openai", "deepgram"]))
        XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"keyPut","p":"openai","key":"sk-x"}"#.utf8)), .keyPut(provider: "openai", key: "sk-x"))
        XCTAssertEqual(WittyLinkMessage.decode(Data(#"{"t":"keyRemove","p":"openai","fp":"0123456789abcdef"}"#.utf8)), .keyRemove(provider: "openai", fp: "0123456789abcdef"))
        XCTAssertNil(WittyLinkMessage.decode(Data(#"{"t":"keyRemove","p":"openai"}"#.utf8)))
        XCTAssertNil(WittyLinkMessage.decode(Data(#"{"t":"hello","v":1}"#.utf8)))
        XCTAssertNil(WittyLinkMessage.decode(Data("not json".utf8)))
    }

    func testFramerRejectsOversizeLine() {
        var f = LinkLineFramer()
        XCTAssertThrowsError(try f.append(Data(repeating: 0x61, count: 16_385)))
    }

    func testFramerSplitsLinesAcrossChunks() throws {
        var f = LinkLineFramer()
        XCTAssertEqual(try f.append(Data("{\"a\":1}\n{\"b\"".utf8)), [Data("{\"a\":1}".utf8)])
        XCTAssertEqual(try f.append(Data(":2}\n".utf8)), [Data("{\"b\":2}".utf8)])
        XCTAssertEqual(try f.append(Data(repeating: 0x61, count: 16_384) + Data("\n".utf8)).map(\.count), [16_384])
    }

    func testStateEncodesWithoutTextWhenNil() {
        XCTAssertEqual(String(decoding: ParlaLinkOutgoing.state("transcribing", text: nil).encoded(), as: UTF8.self), #"{"s":"transcribing","t":"state"}"# + "\n")
    }

    func testHelloCarriesVersion() {
        XCTAssertEqual(String(decoding: ParlaLinkOutgoing.hello(ready: false, reason: "model").encoded(), as: UTF8.self),
                       #"{"ready":false,"reason":"model","t":"hello","v":1}"# + "\n")
        XCTAssertEqual(String(decoding: ParlaLinkOutgoing.keyPut(provider: "openai", key: "sk-x").encoded(), as: UTF8.self),
                       #"{"key":"sk-x","p":"openai","t":"keyPut"}"# + "\n")
        XCTAssertEqual(String(decoding: ParlaLinkOutgoing.keyRemove(provider: "openai", fp: "ff").encoded(), as: UTF8.self),
                       #"{"fp":"ff","p":"openai","t":"keyRemove"}"# + "\n")
    }

    func testPrintingMessagesRedactsKeysAndText() {
        let key = "sk-secret-key-123", text = "my private dictation"
        let printed: [Any] = [WittyLinkMessage.keyPut(provider: "openai", key: key),
                              ParlaLinkOutgoing.keyPut(provider: "openai", key: key),
                              ParlaLinkOutgoing.state("preview", text: text)]
        for m in printed {
            for s in ["\(m)", String(reflecting: m), String(describing: m)] {
                XCTAssertFalse(s.contains(key) || s.contains(text), s)
            }
        }
        XCTAssertTrue("\(ParlaLinkOutgoing.keyPut(provider: "openai", key: key))".contains("openai"))
    }
}
