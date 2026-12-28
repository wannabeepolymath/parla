import AppKit
import Carbon.HIToolbox // IsSecureEventInputEnabled
import NaturalLanguage
import ParlaCore
import ScreenCaptureKit
@preconcurrency import Vision // a request may be canceled from another thread

/// Names from the window being dictated into, for that one local Whisper dictation.
/// Recording and the final pass never wait for this: late or doubtful means no names.
final class ScreenVocabulary {
    struct Window: Equatable {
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

    static let limit: TimeInterval = 2
    let port: Port
    private let lock = NSLock()
    private var reading = false
    private var current: (operation: PendingOperation, job: Task<Void, Never>)? // main only

    init(port: Port) { self.port = port }

    /// The only place that may ask macOS for Screen Recording.
    func setEnabled(_ enabled: Bool, in settings: inout Settings) {
        settings.screenVocabularyEnabled = enabled
        if enabled, !port.hasPermission() { _ = port.requestPermission() }
    }

    @discardableResult func observe(_ effect: DictationSession.Effect) -> Task<Void, Never>? {
        switch effect {
        case .abortOperation(let operation) where operation != current?.operation: return nil // an earlier dictation was discarded
        case .captureAccepted, .stopCapture, .stopOwnedCapture, .abortOperation:
            current?.operation.recordingEnded(); current?.job.cancel(); current = nil
            return nil
        case .captureAcknowledged(let s):
            // Both the main engine and the one this app's profile chose, so a greyed-out switch really is off.
            guard s.settings.screenVocabularyEnabled, s.cleanupFailoverOrigin == .physicalOrdinary,
                  s.settings.recognitionEngine == .whisper, s.recognition.selection.engine == .whisper,
                  lock.withLock({ if reading { return false }; reading = true; return true }) else { return nil }
            let operation = s.operation, started = port.now()
            let job = Task.detached(priority: .utility) {
                await self.read(for: operation, since: started)
                self.lock.withLock { self.reading = false }
            }
            current = (operation, job)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.limit) { job.cancel() }
            return job
        default: return nil
        }
    }

    private func read(for operation: PendingOperation, since started: TimeInterval) async {
        func live() -> Bool { !Task.isCancelled && !operation.shouldAbort && port.now() - started < Self.limit }
        func safe() -> Bool {
            let security = port.security()
            return security.focus == .editable && !security.secureInput && live()
        }
        /// The front app's front window, when it is also the only one that can have the keyboard focus.
        func focused(in front: Front?) -> Window? {
            guard let front else { return nil }
            let windows = front.windows.filter { $0.pid == front.pid && $0.layer == 0 }
            guard windows.filter({ $0.frame == front.focusedFrame }).count == 1 else { return nil }
            return windows.first.flatMap { $0.frame == front.focusedFrame ? $0 : nil }
        }
        guard live(), port.hasPermission(), safe(), let front = port.front(),
              SurroundingTextPort.allowsApp(front.bundle), !port.opensHTTPS(front.bundle),
              let window = focused(in: front), live() else { return }
        let matches = await port.shareable().filter { $0.id == window.id && $0.pid == window.pid }
        // Still the same window both times: names from one must not reach a dictation into another.
        guard matches.count == 1, focused(in: port.front()) == window, safe() else { return }
        let terms = ScreenTerms.select(await matches[0].recognize(), known: port.known)
        guard focused(in: port.front()) == window, safe() else { return }
        operation.acceptTemporaryTerms(terms)
    }
}

extension ScreenVocabulary.Port {
    static let live = Self(
        hasPermission: { CGPreflightScreenCaptureAccess() },
        requestPermission: { CGRequestScreenCaptureAccess() },
        security: { (focus(), DispatchQueue.main.sync { IsSecureEventInputEnabled() }) }, // main thread only; nothing there waits for a read
        front: front,
        opensHTTPS: { bundle in
            let apps = NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.com")!)
            return apps.isEmpty || apps.contains { Bundle(url: $0)?.bundleIdentifier?.lowercased() == bundle.lowercased() }
        },
        shareable: {
            guard #available(macOS 14.2, *),
                  let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return [] }
            return content.windows.compactMap { window in
                window.owningApplication.map { app in .init(id: window.windowID, pid: app.processID) { await recognize(window) } }
            }
        },
        known: isKnown, now: { ProcessInfo.processInfo.systemUptime })

    /// Per-element timeouts, never the system-wide element's: see NativeSurroundingText.swift.
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(element, 0.25) == .success,
              AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
    private static func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// Stricter than the insertion probe: only a field that says it takes text counts, and no app is woken.
    private static func focus() -> Inserter.FocusTarget {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              let field = child(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute),
              let role = attribute(field, kAXRoleAttribute) as? String else { return .unknown }
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == app.processIdentifier else { return .unknown }
        // Only a field that says it has no subrole has none: a failed read could be hiding a password field.
        var subrole: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard status == .success ? subrole is String : status == .noValue || status == .attributeUnsupported else { return .unknown }
        let kind = (role + (subrole as? String ?? "")).lowercased()
        if kind.contains("secure") || kind.contains("password") { return .secure }
        var settable = DarwinBoolean(false)
        guard ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role),
              AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable) == .success else { return .unknown }
        return settable.boolValue ? .editable : .unknown
    }

    private static func front() -> ScreenVocabulary.Front? {
        guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              let focused = child(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute),
              let position = attribute(focused, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let extent = attribute(focused, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin),
              AXValueGetValue(extent as! AXValue, .cgSize, &frame.size), !frame.isEmpty else { return nil }
        // Front to back. Only ids, owners, layers and frames are read, never titles.
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return .init(bundle: bundle, pid: app.processIdentifier, focusedFrame: frame, windows: list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? UInt32, let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let layer = info[kCGWindowLayer as String] as? Int, let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return .init(id: id, pid: pid, frame: frame, layer: layer)
        })
    }

    /// The picture and the full text exist only in here.
    @available(macOS 14.2, *) private static func recognize(_ window: SCWindow) async -> [String] {
        let filter = SCContentFilter(desktopIndependentWindow: window), size = filter.contentRect.size
        let scale = min(CGFloat(filter.pointPixelScale), 2_560 / max(size.width, size.height, 1))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(size.width * scale)); configuration.height = max(1, Int(size.height * scale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true; configuration.includeChildWindows = false
        guard !Task.isCancelled,
              let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else { return [] }
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3; request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true; request.usesLanguageCorrection = false
        return await withTaskCancellationHandler {
            guard !Task.isCancelled, (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [] }
            return (request.results ?? []).compactMap { $0.topCandidates(1).first }.filter { $0.confidence >= 0.5 }.map(\.string)
        } onCancel: { DispatchQueue.global(qos: .utility).async { request.cancel() } } // letting go of the key never waits for Vision
    }

    /// Ordinary words, from the system's on-device word lists. Not NSSpellChecker: it belongs to the main thread, where
    /// its first request froze it for 0.3 s, and it already accepts names Whisper gets wrong (Sinead).
    // ponytail: English plus this Mac's languages that have a list; others let some ordinary capitalized words through.
    private static let words = (tagger: NLTagger(tagSchemes: [.lemma]),
        languages: Set(["en"] + Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier })
            .map { NLLanguage($0) }.filter { NLTagger.availableTagSchemes(for: .word, language: $0).contains(.lemma) })
    /// One read runs at a time, so one thread at a time uses the tagger.
    private static func isKnown(_ word: String) -> Bool {
        let word = word.lowercased()
        words.tagger.string = word; defer { words.tagger.string = nil } // keeps no word from the window
        return words.languages.contains { language in
            words.tagger.setLanguage(language, range: word.startIndex..<word.endIndex)
            return words.tagger.tag(at: word.startIndex, unit: .word, scheme: .lemma).0 != nil
        }
    }
}
