import Foundation
import ParlaCore

final class ScreenVocabulary {
    struct Window {
        var id: UInt32
        var pid: Int32
        var frame: CGRect
        var layer: Int = 0
    }
    struct Front {
        var bundle: String
        var pid: Int32
        var focusedFrame: CGRect
        var windows: [Window]
    }
    struct Source {
        var id: UInt32
        var pid: Int32
        var recognize: () async -> [String]
    }
    struct Port {
        var hasPermission: () -> Bool
        var requestPermission: () -> Bool
        var security: () -> (focus: Inserter.FocusTarget, secureInput: Bool)
        var front: () -> Front?
        var opensHTTPS: (String) -> Bool
        var shareable: () async -> [Source]
        var known: (String) -> Bool
        var now: () -> TimeInterval
    }

    init(port: Port) {}
    func setEnabled(_ enabled: Bool, in settings: inout Settings) {}
    @discardableResult func observe(_ effect: DictationSession.Effect) -> Task<Void, Never>? { nil }
}
