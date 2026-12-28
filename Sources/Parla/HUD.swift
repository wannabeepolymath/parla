import AppKit
import ParlaCore
import SwiftUI

/// Floating pill shown while dictating. All methods are main-thread only.
// ponytail: @unchecked Sendable — main-thread-only by contract, lets async
// callers hand it to DispatchQueue.main without non-Sendable capture warnings.
final class HUD: @unchecked Sendable {
    /// The cases live in ParlaCore (see HUDState) so DictationSession can name
    /// them without importing AppKit. Every call site still says `HUD.State`.
    typealias State = HUDState

    private let panel: NSPanel
    private let pill = DraggablePill(frame: HUD.activePillFrame)
    private let label = NSTextField(labelWithString: "")
    private let sphereModel = ParlaSphereModel()
    private lazy var sphere = ClickThroughHostingView(rootView: ParlaSphereView(external: sphereModel))
    /// The voice sphere is the recording cue. Detached when hidden, so its timeline stops.
    private func showSphere(_ on: Bool) {
        if on, sphere.superview == nil { pill.addSubview(sphere) } else if !on { sphere.removeFromSuperview() }
    }
    private let appIcon = NSImageView() // shown only inside the drag chip
    private var hideItem: DispatchWorkItem?
    var schedule: (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
    private enum NoticeAction {
        case copy(String)
        case spelling(DictionaryLearner.Proposal, (_ dismissed: Bool) -> Void)

        var lifetime: TimeInterval {
            switch self {
            case .copy: return 60
            case .spelling: return 6
            }
        }
    }
    private let now: () -> TimeInterval
    private let secure: () -> Bool
    private let copy: (String) -> Void
    private var actionNotice: (token: UUID, action: NoticeAction, expires: TimeInterval)?
    var canceledCaptureActions: CanceledCaptureHUDActions?
    var onCanceledCaptureDismiss: () -> Void = {}
    /// The note pill's one control: Stop while recording, Open once saved.
    var onNoteStop: () -> Void = {}
    var onNoteOpen: () -> Void = {}
    var onPolish: () -> Void = {}
    var onScratchpad: () -> Void = {}
    private let polish = HUDActionButton(frame: .zero)
    private let scratchpad = HUDActionButton(frame: .zero)
    private let grip = HUDActionButton(frame: .zero)
    private let noteButton = HUDActionButton(frame: .zero)
    private var canceledCaptureView: CanceledCaptureView = .empty
    private var undoButton = CanceledCaptureButton(title: "Undo", target: nil, action: nil)
    private var copyButton = CanceledCaptureButton(title: "Copy", target: nil, action: nil)
    private var discardButton = CanceledCaptureButton(title: "Discard", target: nil, action: nil)
    private let canceledPreview = NSTextField(wrappingLabelWithString: "")
    private func installCanceledCaptureButtons() {
        for (index, button) in [undoButton, copyButton, discardButton].enumerated() {
            button.isHidden = true; button.bezelStyle = .rounded
            button.frame = NSRect(x: index == 2 ? 300 : 16, y: 10, width: 100, height: 30)
            pill.addSubview(button)
        }
        undoButton.setAccessibilityLabel("Undo canceled dictation")
        copyButton.setAccessibilityLabel("Copy canceled dictation text")
        discardButton.setAccessibilityLabel("Discard canceled dictation")
    }
    private func clearActions(notify: Bool) {
        hideTools()
        pill.setAccessibilityCustomActions(nil)
        pill.setAccessibilityElement(false)
        actionNotice = nil
        noteButton.isHidden = true
        label.usesSingleLineMode = true; label.maximumNumberOfLines = 1 // a two-line note notice is over
        label.font = .systemFont(ofSize: 13, weight: .medium); label.setAccessibilityLabel(nil)
        let hadOwner = canceledCaptureView != .empty
        canceledCaptureView = .empty
        for button in [undoButton, copyButton, discardButton] { button.isHidden = true; button.captureToken = nil }
        canceledPreview.stringValue = ""; canceledPreview.isHidden = true
        if panel.frame.size != NSSize(width: 284, height: 68) {
            panel.setContentSize(NSSize(width: 284, height: 68)); pill.frame = Self.activePillFrame
        }
        if notify && hadOwner { onCanceledCaptureDismiss() }
    }
    private func resetButtons() {
        // A control still tracking an old mouse press must never acquire the
        // next offer's token. Retire its instance before painting new actions.
        for button in [undoButton, copyButton, discardButton] { button.removeFromSuperview() }
        undoButton = CanceledCaptureButton(title: "Undo", target: nil, action: nil)
        copyButton = CanceledCaptureButton(title: "Copy", target: nil, action: nil)
        discardButton = CanceledCaptureButton(title: "Discard", target: nil, action: nil)
        installCanceledCaptureButtons()
    }
    func showCanceledCapture(_ state: CanceledCaptureView) {
        if state == .empty {
            guard canceledCaptureView != .empty else { return }
            clearActions(notify: false); settle(); return
        }
        hideItem?.cancel(); hideItem = nil
        clearActions(notify: false)
        resetButtons()
        canceledCaptureView = state
        switch state {
        case .offer: label.stringValue = "Dictation canceled"; undoButton.isHidden = false
        case .processing: label.stringValue = "Transcribing…"
        case .preview(_, let text):
            label.stringValue = "Canceled dictation"
            canceledPreview.stringValue = text; canceledPreview.isHidden = false
            canceledPreview.frame = NSRect(x: 16, y: 48, width: 388, height: 128)
            copyButton.isHidden = false
        case .empty: break
        }
        discardButton.isHidden = false
        canceledCaptureActions?.bind(undoButton, action: .undo, token: state.token)
        canceledCaptureActions?.bind(copyButton, action: .copy, token: state.token)
        canceledCaptureActions?.bind(discardButton, action: .discard, token: state.token)
        showActionPanel(width: 420, height: canceledPreview.isHidden ? 88 : 220)
    }

    private func showActionPanel(width: CGFloat, height: CGFloat = 88) {
        isIdle = false; showingToast = true
        showSphere(false)
        appIcon.isHidden = true; label.isHidden = false
        panel.setContentSize(NSSize(width: width + 24, height: height + 24))
        pill.frame = NSRect(x: 12, y: 12, width: width, height: height)
        pill.layer?.cornerRadius = 22
        label.frame = NSRect(x: 16, y: height - 32, width: width - 32, height: 20)
        discardButton.frame.origin.x = width - 120
        if let screen = currentScreen() { panel.setFrameOrigin(dockOrigin(idle: false, on: screen)) }
        panel.orderFrontRegardless()
    }

    static func shouldOfferSpelling(added: Bool, dictating: Bool, hudBusy: Bool) -> Bool {
        added && !dictating && !hudBusy
    }

    func offerSpelling(_ proposal: DictionaryLearner.Proposal, added: Bool, dictating: Bool,
                       resolve: @escaping (_ dismissed: Bool) -> Void) {
        guard Self.shouldOfferSpelling(added: added, dictating: dictating,
                                       hudBusy: shown != nil || canceledCaptureView != .empty) else { return }
        show(.notice("Remember “\(proposal.to)”?"), action: .spelling(proposal, resolve))
    }

    func clearSpelling(_ proposal: DictionaryLearner.Proposal? = nil) {
        guard case .spelling(let current, _) = actionNotice?.action,
              proposal == nil || current == proposal else { return }
        settle()
    }

    func clearActionNotice() {
        if actionNotice != nil { settle() }
    }

    @objc private func answerNotice(_ sender: CanceledCaptureButton) {
        guard let token = sender.captureToken, actionNotice?.token == token else { return }
        let blocked = secure()
        guard let offer = actionNotice, offer.token == token else { return }
        guard !blocked, now() < offer.expires else { settle(); return }
        let dismissed = sender === discardButton
        settle() // Consume before calling out, even on a reentrant click.
        switch offer.action {
        case .copy(let text): copy(text)
        case .spelling(_, let resolve): resolve(dismissed)
        }
    }
    // Currently collapsed to the mini idle capsule (vs. the full active pill).
    private var isIdle = false
    // Whether the pill is showing a finished-state toast (which auto-hides)
    // rather than work still in progress. Esc may dismiss the former; dismissing
    // the latter would claim a cancel that never happened.
    private var showingToast = false

    /// Which screen edge the pill docks to, and where along it (0…1). A drag
    /// snaps to the nearest edge; both persist across sessions.
    enum DockEdge: String { case bottom, top, left, right }
    private var dockEdge: DockEdge = .bottom
    private var dockOffset: CGFloat = 0.5
    private static let edgeKey = "hudDockEdge"
    private static let offsetKey = "hudDockOffset"

    private static let activePillFrame = NSRect(x: 12, y: 12, width: 260, height: 44)

    /// Idle bar size, from settings.hudIdleSize. Applied live when changed while idle.
    var idleBarSize = NSSize(width: 44, height: 10) {
        didSet {
            guard idleBarSize != oldValue, isIdle else { return }
            collapse(animated: false)
        }
    }
    /// Idle pill frame, centered in the panel. On left/right edges the bar is
    /// vertical, so width/height swap; the active pill stays horizontal (it holds text).
    private func idlePillFrame(for edge: DockEdge) -> NSRect {
        let vertical = edge == .left || edge == .right
        let w = vertical ? idleBarSize.height : idleBarSize.width
        let h = vertical ? idleBarSize.width : idleBarSize.height
        return NSRect(x: (panel.frame.width - w) / 2, y: (panel.frame.height - h) / 2,
                      width: w, height: h)
    }

    /// Square app-icon chip shown while dragging the idle bar; scales with the
    /// size preset (small/medium/large → 40/48/56).
    private var chipSide: CGFloat { 40 + (idleBarSize.height - 10) * 2 }
    private func chipFrame() -> NSRect {
        NSRect(x: (panel.frame.width - chipSide) / 2, y: (panel.frame.height - chipSide) / 2,
               width: chipSide, height: chipSide)
    }

    /// Map the settings preset to a bar size; unknown strings fall back to small.
    static func idleSize(_ preset: String) -> NSSize {
        switch preset {
        case "large": return NSSize(width: 88, height: 18)
        case "medium": return NSSize(width: 64, height: 14)
        default: return NSSize(width: 44, height: 10)
        }
    }

    /// Whether Witty draws dictation states in the notch instead of this pill.
    /// Tests replace both hooks.
    var wittyDraws: () -> Bool = {
        Thread.isMainThread && MainActor.assumeIsolated { WittyLink.shared.drawsParlaStates }
    }
    var sendToWitty: (ParlaLinkOutgoing) -> Void = { m in onMainActor { WittyLink.shared.send(m) } }
    /// An in-progress state Witty drew in place of the pill; it comes back here
    /// at once if Witty stops drawing mid-dictation.
    private var wittyHeldState: State?
    /// The last state the pill itself drew.
    private var pillState: State?

    /// Witty started drawing the notch: hand it the idle bar or the in-progress state.
    /// A finishing toast or the canceled-capture Undo UI stays on the pill.
    func wittyTookNotch() {
        guard panel.isVisible, canceledCaptureView == .empty else { return }
        if isIdle { panel.orderOut(nil) }
        else if let state = pillState, Self.inProgress(state) { show(state) }
    }

    /// Dictation still running: Witty holds these until the next state.
    private static func inProgress(_ state: State) -> Bool {
        switch state {
        case .listening, .handsFree, .preview, .speculativePreview, .transcribing, .polishing, .progress: return true
        default: return false
        }
    }

    /// Witty quit or said `notch: false`: bring the pill back now.
    func wittyReleasedNotch() {
        if let state = wittyHeldState { show(state) }
        else if showAlways, !panel.isVisible { showIdle() }
    }

    /// Keep the pill floating as a mini idle capsule whenever not dictating.
    var showAlways = false {
        didSet {
            guard showAlways != oldValue else { return }
            if showAlways {
                if !panel.isVisible, !wittyDraws() { showIdle() }
            } else if isIdle {
                panel.orderOut(nil)
            }
        }
    }

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         secure: @escaping () -> Bool = { OriginalCopyController.currentSecurity() == .secure },
         copy: @escaping (String) -> Void = HubModel.writeExplicitCopy) {
        self.now = now; self.secure = secure; self.copy = copy
        // Panel leaves a margin around the active pill; its clear pixels pass clicks through.
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 284, height: 68),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // flat: the ring is the pill's only edge
        // Borderless + clear background: macOS routes clicks straight through
        // fully transparent window pixels, so only the opaque pill (alpha 0.97)
        // catches them — the panel accepts events without stealing clicks nearby.
        // Leave ignoresMouseEvents unset: that alpha pass-through only applies
        // while it was never assigned. Setting it to false (or true) makes the
        // whole 284×68 panel catch (or drop) every click regardless of alpha.
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // Flow-bar look (docs/plan.md §Flow Bar): near-black capsule with a thin
        // purple ring. Static colors in both appearances.
        let container = NSView(frame: panel.contentView!.bounds)
        container.autoresizingMask = [.width, .height]
        pill.autoresizingMask = [.width, .height]
        pill.wantsLayer = true
        pill.layer?.backgroundColor = NSColor(srgbRed: 0.102, green: 0.102, blue: 0.102, alpha: 0.97).cgColor // vast-950
        pill.layer?.cornerRadius = 22
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = NSColor(srgbRed: 0.635, green: 0.431, blue: 0.757, alpha: 0.6).cgColor // brand-700
        container.addSubview(pill)
        panel.contentView = container

        // 34 pt, the website's dictation size, centred in the pill's rounded left end.
        sphere.frame = NSRect(x: 5, y: 5, width: 34, height: 34)

        label.frame = NSRect(x: 48, y: 12, width: 196, height: 20)
        label.textColor = .white
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        label.usesSingleLineMode = true // so lineBreakMode truncates instead of wrapping
        pill.addSubview(label)

        installCanceledCaptureButtons()
        noteButton.bezelStyle = .rounded; noteButton.isHidden = true
        noteButton.frame = NSRect(x: 196, y: 8, width: 58, height: 28)
        pill.addSubview(noteButton)
        canceledPreview.textColor = .white; canceledPreview.font = .systemFont(ofSize: 13)
        canceledPreview.maximumNumberOfLines = 7; canceledPreview.lineBreakMode = .byTruncatingTail
        canceledPreview.isSelectable = false; canceledPreview.isHidden = true
        pill.addSubview(canceledPreview)
        appIcon.image = NSApp.applicationIconImage
        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.isHidden = true
        pill.addSubview(appIcon)

        // Migration: the old free-pin origin is gone — drop its stale pref once.
        UserDefaults.standard.removeObject(forKey: "hudOrigin")
        if let raw = UserDefaults.standard.string(forKey: Self.edgeKey),
           let e = DockEdge(rawValue: raw) { dockEdge = e }
        if UserDefaults.standard.object(forKey: Self.offsetKey) != nil {
            dockOffset = CGFloat(UserDefaults.standard.double(forKey: Self.offsetKey))
        }
        pill.onDragStart = { [weak self] in self?.beginDragChip() }
        pill.onDragEnd = { [weak self] in self?.snapToNearestEdge() }
        pill.onHover = { [weak self] in self?.hover($0) }
        pill.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                           owner: pill, userInfo: nil))
        pill.tools = [polish, scratchpad, grip]
        for (button, title, icon) in [(polish, "Polish selected text", "sparkle"),
                                     (scratchpad, "Open Scratchpad", "square.and.pencil"),
                                     (grip, "Move", "circle.grid.3x3.fill")] {
            button.isBordered = false
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.contentTintColor = button === grip ? .lightGray : .white
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.isHidden = true
            pill.addSubview(button)
        }
        polish.handler = { [weak self] in
            guard let self, panel.isVisible, !polish.isHidden else { return }
            onPolish()
        }
        scratchpad.handler = { [weak self] in
            guard let self, panel.isVisible, !scratchpad.isHidden else { return }
            onScratchpad()
        }

        // Display set changed (external screen plugged/unplugged, resolution
        // switch): the panel's absolute origin is stale in the new coordinate
        // space and macOS clamps it onto whatever screen edge is nearest.
        // Re-dock to the persisted edge/offset instead.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.screensDidChange()
        }
    }

    /// Re-dock the visible panel after a display-configuration change.
    /// currentScreen() keeps it on the screen it lives on; if that screen went
    /// away it falls back to the active screen.
    private func screensDidChange() {
        guard panel.isVisible, let screen = currentScreen() else { return }
        panel.setFrameOrigin(dockOrigin(idle: isIdle, on: screen))
    }

    /// Show the idle capsule (position on the active screen if the panel was off).
    private func showIdle() {
        hideItem?.cancel()
        hideItem = nil
        collapse(animated: false, to: Self.activeScreen())
        panel.orderFrontRegardless()
    }

    /// Collapse to the slim bare idle bar — sphere/label hidden.
    /// Moves the panel to the idle auto-position (or a passed target screen),
    /// animating the panel origin alongside the pill morph.
    private func collapse(animated: Bool, to screen: NSScreen? = nil) {
        hideTools()
        isIdle = true
        pill.setAccessibilityElement(true)
        pill.setAccessibilityRole(.group)
        pill.setAccessibilityLabel("Parla")
        pill.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Polish selected text") { [weak self] in
            guard let self, isIdle, panel.isVisible else { return false }
            onPolish()
            return true
        }])
        showSphere(false)
        label.isHidden = true
        noteButton.isHidden = true
        let target = (screen ?? currentScreen()).map { dockOrigin(idle: true, on: $0) }
        let frame = idlePillFrame(for: dockEdge)
        let radius = min(idleBarSize.width, idleBarSize.height) / 2
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true // so cornerRadius morphs with the frame
                pill.animator().frame = frame
                pill.layer?.cornerRadius = radius
                if let target { panel.animator().setFrame(NSRect(origin: target, size: panel.frame.size), display: true) }
            }
        } else {
            pill.frame = frame
            pill.layer?.cornerRadius = radius
            if let target { panel.setFrameOrigin(target) }
        }
    }

    private func hideTools() {
        guard !polish.isHidden else { return }
        for button in pill.tools { button.isHidden = true }
        panel.setContentSize(NSSize(width: 284, height: 68))
    }

    private func hover(_ inside: Bool) {
        guard isIdle, showAlways, panel.isVisible, appIcon.isHidden, shown == nil,
              inside == polish.isHidden else { return }
        guard inside else { collapse(animated: false); return }
        let screen = currentScreen()
        let side = dockEdge == .left || dockEdge == .right
        if side { panel.setContentSize(NSSize(width: 284, height: 120)) }
        let size = side ? NSSize(width: 36, height: 96) : NSSize(width: 140, height: 34)
        pill.frame = NSRect(x: (panel.frame.width - size.width) / 2, y: (panel.frame.height - size.height) / 2,
                            width: size.width, height: size.height)
        pill.layer?.cornerRadius = min(size.width, size.height) / 2
        polish.attributedTitle = NSAttributedString(string: side ? "" : " Polish",
            attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        polish.imagePosition = side ? .imageOnly : .imageLeading
        grip.frame = side ? NSRect(x: 2, y: 3, width: 32, height: 28) : NSRect(x: 3, y: 1, width: 28, height: 32)
        polish.frame = side ? NSRect(x: 2, y: 63, width: 32, height: 30) : NSRect(x: 31, y: 1, width: 74, height: 32)
        scratchpad.frame = side ? NSRect(x: 2, y: 32, width: 32, height: 31) : NSRect(x: 105, y: 1, width: 32, height: 32)
        for button in pill.tools { button.isHidden = false }
        if let screen { panel.setFrameOrigin(dockOrigin(idle: true, on: screen)) }
    }

    /// Expand to the full active pill. Animates (pill + panel origin) only when
    /// coming from idle. `screen` moves to a specific screen (dictation start);
    /// nil keeps the panel on its current screen.
    private func expand(to screen: NSScreen? = nil) {
        let wasIdle = isIdle
        isIdle = false
        appIcon.isHidden = true // in case fn lands mid-drag
        label.isHidden = false
        let target = (screen ?? currentScreen()).map { dockOrigin(idle: false, on: $0) }
        if wasIdle {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true // so cornerRadius morphs with the frame
                pill.animator().frame = HUD.activePillFrame
                pill.layer?.cornerRadius = 22
                if let target { panel.animator().setFrame(NSRect(origin: target, size: panel.frame.size), display: true) }
            }
        } else {
            pill.frame = HUD.activePillFrame
            pill.layer?.cornerRadius = 22
            if let target { panel.setFrameOrigin(target) }
        }
    }

    /// Settle after a dictation: collapse to idle when always-on, else order out.
    private func settle() {
        shown = nil
        clearActions(notify: true)
        hideItem?.cancel()
        hideItem = nil
        wittyHeldState = nil
        if wittyDraws() { sendToWitty(.state("idle", text: nil)) }
        if wittyDraws() { panel.orderOut(nil) } else if showAlways { collapse(animated: true) } else { panel.orderOut(nil) }
    }

    /// The last state shown since the HUD settled; nil once idle.
    private(set) var shown: State?
    func show(_ state: State, copyText: String? = nil, captureEnd: AudioRecorder.EndReason? = nil) {
        show(state, action: copyText.map(NoticeAction.copy), captureEnd: captureEnd)
    }

    private func show(_ state: State, action: NoticeAction?, captureEnd: AudioRecorder.EndReason? = nil) {
        if let action, secure() {
            switch action {
            case .copy: show(state == .noTextField ? .discardedNoField : state, captureEnd: captureEnd)
            case .spelling: settle()
            }
            return
        }
        let state = state.reportingCaptureEnd(captureEnd)
        shown = state
        clearActions(notify: true)
        hideItem?.cancel()
        hideItem = nil
        wittyHeldState = nil
        if let action {
            // Only the local pill hosts actions. Witty never receives the text.
            if wittyDraws() { sendToWitty(.state("idle", text: nil)) }
            let token = UUID()
            actionNotice = (token, action, now() + action.lifetime)
            resetButtons()
            let buttons: [CanceledCaptureButton]
            switch action {
            case .copy:
                copyButton.setAccessibilityLabel("Copy dictation text")
                copyButton.frame = NSRect(x: 172, y: 7, width: 76, height: 30)
                buttons = [copyButton]
            case .spelling:
                undoButton.title = "Add"; undoButton.setAccessibilityLabel("Add to dictionary")
                discardButton.title = "Dismiss"; discardButton.setAccessibilityLabel("Dismiss spelling suggestion")
                buttons = [undoButton, discardButton]
            }
            for button in buttons {
                button.captureToken = token
                button.target = self
                button.action = #selector(answerNotice(_:))
                button.isHidden = false
            }
        } else if wittyDraws(), let m = linkState(for: state) {
            sendToWitty(.state(m.s, text: m.text))
            // Re-checked: a failed write drops the link, and then the pill draws.
            if wittyDraws() {
                panel.orderOut(nil)
                showSphere(false)
                if Self.inProgress(state) { wittyHeldState = state }
                else { scheduleHide() } // settle() then tells Witty "idle", as the pill's toast would
                return
            }
        }
        pillState = state
        if case .spelling = action, case .notice(let question) = state {
            label.stringValue = question
            showActionPanel(width: max(Self.activePillFrame.width, ceil(label.intrinsicContentSize.width) + 32))
            scheduleHide()
            return
        }
        // .listening moves to the screen the user is dictating into; every other
        // state stays on the panel's current screen.
        switch state {
        case .listening: expand(to: Self.activeScreen())
        // Preview repaints every ~300 ms mid-recording — re-docking the panel on
        // each one would fight a drag in progress. Already expanded: relabel only.
        case .preview where !isIdle: break
        case .speculativePreview where !isIdle: break
        default: expand()
        }
        switch state {
        case .listening, .handsFree, .preview, .speculativePreview:
            // Still recording: the sphere stays left of the label.
            label.frame = NSRect(x: 48, y: 12, width: 196, height: 20)
        case .noteRecording:
            // Sphere left, Stop on the right.
            label.frame = NSRect(x: 48, y: 12, width: 142, height: 20)
        case .noteSaved:
            label.frame = NSRect(x: 16, y: 12, width: 174, height: 20)
        case .noteNotice:
            label.frame = NSRect(x: 16, y: 4, width: 236, height: 36)
        default:
            // No sphere in these states — let longer labels use the full pill.
            label.frame = NSRect(x: 16, y: 12, width: action == nil ? 228 : 152, height: 20)
        }
        // Preview text grows to the right, so show its tail — the newest words.
        if case .preview = state {
            label.lineBreakMode = .byTruncatingHead
        } else {
            label.lineBreakMode = .byTruncatingTail
        }
        switch state {
        case .listening, .handsFree, .transcribing, .polishing, .speculativePreview, .progress, .noteRecording: showingToast = false
        default: showingToast = true
        }
        switch state {
        case .listening(let command):
            showSphere(true)
            sphereModel.level = 0
            label.stringValue = command ? "Command…" : "Listening…"
            panel.orderFrontRegardless()
        case .handsFree:
            // Mid-recording relabel: the sphere keeps turning.
            showSphere(true)
            label.stringValue = "Hands-free…"
            panel.orderFrontRegardless()
        case .speculativePreview(let update):
            showSphere(true)
            switch update {
            case .draft(let text, let englishOnly):
                label.stringValue = text
                label.lineBreakMode = .byTruncatingHead
            case .status(let status): label.stringValue = status.message
            }
            panel.orderFrontRegardless()
        case .preview(let text):
            // Mid-recording, like .handsFree: no scheduleHide.
            showSphere(true)
            label.stringValue = text
            panel.orderFrontRegardless()
        case .transcribing:
            showSphere(false)
            label.stringValue = "Transcribing…"
            panel.orderFrontRegardless()
        case .polishing:
            showSphere(false)
            label.stringValue = "Formatting…"
            panel.orderFrontRegardless() // no scheduleHide — a terminal state follows
        case .done:
            showSphere(false)
            label.stringValue = "✓ Pasted"
            panel.orderFrontRegardless()
            scheduleHide()
        case .savedToHistory:
            showSphere(false)
            label.stringValue = "✓ Saved to history"
            panel.orderFrontRegardless()
            scheduleHide()
        case .cleanedInHistory:
            showSphere(false)
            label.stringValue = "✓ Cleaned up in history"
            panel.orderFrontRegardless()
            scheduleHide()
        case .cancelled:
            showSphere(false)
            label.stringValue = "✕ Cancelled"
            panel.orderFrontRegardless()
            scheduleHide()
        case .rawFallback(let msg), .error(let msg):
            showSphere(false)
            if case .rawFallback = state {
                label.stringValue = "⚠️ Pasted raw text: \(msg)"
            } else {
                label.stringValue = "⚠️ \(msg)"
            }
            if state == .discardedNoField || label.intrinsicContentSize.width > label.frame.width {
                // Keep the reason visible even when the regular pill would truncate it.
                showActionPanel(width: min(ceil(label.intrinsicContentSize.width) + 32, 420), height: Self.activePillFrame.height)
            } else { panel.orderFrontRegardless() }
            scheduleHide()
        case .notice(let msg), .progress(let msg):
            showSphere(false)
            label.stringValue = msg
            panel.orderFrontRegardless()
            if showingToast { scheduleHide() }
        case .noteRecording(let elapsed, let sources):
            // No timer here: the note controls repaint once a second. Dictation is off, so no levels arrive.
            showSphere(true)
            sphereModel.level = 0
            label.stringValue = Self.noteRecordingText(elapsed: elapsed, sources: sources)
            showNoteButton("Stop", accessibility: "Stop and save", action: onNoteStop)
            panel.orderFrontRegardless()
        case .noteNotice(let text):
            showSphere(false)
            // Two lines: the first sentence, then the rest.
            label.usesSingleLineMode = false; label.maximumNumberOfLines = 2
            label.font = .systemFont(ofSize: 11, weight: .medium)
            if let cut = text.range(of: ". "), cut.upperBound < text.endIndex {
                label.stringValue = text[..<cut.lowerBound] + ".\n" + text[cut.upperBound...]
            } else { label.stringValue = text }
            panel.orderFrontRegardless()
            scheduleHide(after: 6)
        case .noteSaved(let title):
            showSphere(false)
            label.stringValue = "Note saved"
            label.setAccessibilityLabel(title.isEmpty ? "Note saved" : "Note saved: \(title)")
            showNoteButton("Open", accessibility: "Open the note", action: onNoteOpen)
            panel.orderFrontRegardless()
            scheduleHide(after: 6)
        }
    }

    /// Shown before capture begins (an earlier note's processing is letting go): no time yet.
    static let noteStarting = "Starting"
    static func noteRecordingText(elapsed: TimeInterval, sources: String) -> String {
        guard sources != noteStarting else { return sources }
        let seconds = max(0, Int(elapsed))
        return String(format: "%d:%02d", seconds / 60, seconds % 60) + "  " + sources
    }

    private func showNoteButton(_ title: String, accessibility: String, action: @escaping () -> Void) {
        noteButton.title = title; noteButton.setAccessibilityLabel(accessibility)
        noteButton.handler = action; noteButton.isHidden = false
    }

    func push(level: Float) { sphereModel.level = ParlaSphereMotion.level(rms: level) }

    func hide() { settle() }

    /// Esc while idle: dismiss a visible toast without disturbing the idle bar
    /// (Esc fires constantly in normal use — this must be a no-op then).
    ///
    /// In-progress states are NOT dismissible. Hiding the pill during
    /// "Transcribing…" or "polishing…" read as a successful cancel, and then the
    /// unwanted transcript typed itself in anyway moments later. Esc between
    /// fn-up and landing has nothing to cancel — so it must not pretend.
    func dismiss() {
        guard panel.isVisible, !isIdle, showingToast else { return }
        settle()
    }

    private func scheduleHide(after delay: TimeInterval? = nil) {
        let item = DispatchWorkItem { [weak self] in self?.settle() }
        hideItem = item
        schedule(delay ?? actionNotice?.action.lifetime ?? 1.2, item)
    }

    /// Panel origin that docks the pill to `dockEdge` at `dockOffset` along it,
    /// its outer edge a margin (10 idle / 16 active) from the screen edge. Anchors
    /// top/bottom off visibleFrame (respects Dock + menu bar) and the along-edge
    /// span off visibleFrame too; left/right x off screen.frame (true screen edge).
    /// The pill center is clamped so the pill stays fully within the span, then the
    /// panel origin is backed out (the pill sits at `pf.origin` inside the panel —
    /// a partly off-screen panel is fine, it's transparent).
    private func dockOrigin(idle: Bool, on screen: NSScreen) -> NSPoint {
        let vis = screen.visibleFrame, f = screen.frame
        let margin: CGFloat = idle ? 10 : 16
        let pf = idle ? (polish.isHidden ? idlePillFrame(for: dockEdge) : pill.frame)
            : NSRect(origin: .zero, size: panel.frame.size).insetBy(dx: 12, dy: 12)
        let px: CGFloat, py: CGFloat
        switch dockEdge {
        case .bottom, .top:
            let cx = clamp(vis.minX + dockOffset * vis.width, vis.minX + pf.width / 2, vis.maxX - pf.width / 2)
            px = cx - pf.width / 2
            py = dockEdge == .bottom ? vis.minY + margin : vis.maxY - margin - pf.height
        case .left, .right:
            let cy = clamp(vis.minY + dockOffset * vis.height, vis.minY + pf.height / 2, vis.maxY - pf.height / 2)
            py = cy - pf.height / 2
            px = dockEdge == .left ? f.minX + margin : f.maxX - margin - pf.width
        }
        return NSPoint(x: px - pf.origin.x, y: py - pf.origin.y)
    }

    /// Drag pickup: the idle bar morphs into a small app-icon chip that travels
    /// with the cursor. Mid-dictation drags keep the full pill (it shows state).
    private func beginDragChip() {
        guard isIdle else { return }
        hideTools()
        let chip = chipFrame()
        appIcon.frame = chip.insetBy(dx: 6, dy: 6).offsetBy(dx: -chip.minX, dy: -chip.minY)
        appIcon.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true // so cornerRadius morphs with the frame
            pill.animator().frame = chip
            pill.layer?.cornerRadius = chipSide * 0.3
        }
    }

    /// Drop-target of a drag: pick the nearest edge, remember it + the offset,
    /// then animate to the snapped spot (re-orienting the idle bar if the edge
    /// flipped horizontal↔vertical; a mid-dictation drag just moves the panel).
    private func snapToNearestEdge() {
        let c = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(c) }) ?? Self.activeScreen() else { return }
        let f = screen.frame, vis = screen.visibleFrame
        let pf = isIdle ? idlePillFrame(for: dockEdge) : pill.frame.width > HUD.activePillFrame.width ? pill.frame : HUD.activePillFrame // a widened error or action pill
        let pc = NSPoint(x: panel.frame.minX + pf.midX, y: panel.frame.minY + pf.midY)
        // left/right off the true screen edge; top/bottom off visibleFrame.
        let dists: [(DockEdge, CGFloat)] = [
            (.left, pc.x - f.minX), (.right, f.maxX - pc.x),
            (.bottom, pc.y - vis.minY), (.top, vis.maxY - pc.y),
        ]
        dockEdge = dists.min { $0.1 < $1.1 }!.0
        switch dockEdge {
        case .bottom, .top: dockOffset = clamp((pc.x - vis.minX) / vis.width, 0.05, 0.95)
        case .left, .right: dockOffset = clamp((pc.y - vis.minY) / vis.height, 0.05, 0.95)
        }
        UserDefaults.standard.set(dockEdge.rawValue, forKey: Self.edgeKey)
        UserDefaults.standard.set(Double(dockOffset), forKey: Self.offsetKey)
        appIcon.isHidden = true // drop the drag chip; the bar re-forms below
        let target = dockOrigin(idle: isIdle, on: screen)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.45
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true // so cornerRadius morphs with the frame
            if isIdle {
                pill.animator().frame = idlePillFrame(for: dockEdge)
                pill.layer?.cornerRadius = min(idleBarSize.width, idleBarSize.height) / 2
            }
            panel.animator().setFrame(NSRect(origin: target, size: panel.frame.size), display: true)
        }
    }

    /// Screen the panel currently occupies (by its center), else the active
    /// screen — used during morphs so the pill doesn't jump screens.
    private func currentScreen() -> NSScreen? {
        let c = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        return NSScreen.screens.first { $0.frame.contains(c) } ?? Self.activeScreen()
    }

    /// Screen to show on, in order: the AX-focused element's screen (where the
    /// user is dictating into), else the screen under the mouse, else main.
    private static func activeScreen() -> NSScreen? {
        if let p = Inserter.focusedElementScreenPoint(),
           let s = NSScreen.screens.first(where: { $0.frame.contains(p) }) {
            return s
        }
        let mouse = NSEvent.mouseLocation
        if let s = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return s
        }
        return NSScreen.main
    }
}

/// The pill view, draggable by the user. Manual drag (not performDrag /
/// isMovableByWindowBackground) so we get a clean end-of-drag hook and never
/// confuse a programmatic panel move with a user drag. Subviews (label, sphere)
/// don't handle mouseDown, so it bubbles up to here.
final class DraggablePill: NSView {
    var tools: [HUDActionButton] = []
    var onHover: ((Bool) -> Void)?
    private weak var pressed: HUDActionButton?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { if dragOffset == nil { onHover?(true) } }
    override func mouseExited(with event: NSEvent) { if !didDrag { onHover?(false) } }
    // Keep the entire gesture on the pill, including a drag starting on a button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return tools.contains { $0 === hit } ? self : hit
    }
    private func tool(at event: NSEvent) -> HUDActionButton? {
        let point = convert(event.locationInWindow, from: nil)
        return tools.first { !$0.isHidden && $0.frame.contains(point) }
    }
    /// Called once when a real drag begins (first mouseDragged of a press).
    var onDragStart: (() -> Void)?
    /// Called after a real drag (not a plain click); the window is at its dropped origin.
    var onDragEnd: (() -> Void)?
    private var dragOffset: NSPoint?  // mouse → window-origin gap at mouseDown
    private var didDrag = false       // plain clicks must not pin the pill

    override func mouseDown(with event: NSEvent) {
        guard window != nil else { return }
        didDrag = false
        pressed = tool(at: event)
        dragOffset = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let win = window, var off = dragOffset else { return }
        let m = win.convertPoint(toScreen: event.locationInWindow)
        if !didDrag {
            didDrag = true
            let fromBar = tools.contains { !$0.isHidden }
            onDragStart?()
            if fromBar {
                // The drag chip replaces the whole bar. Keep it under the pointer.
                off = NSPoint(x: win.frame.width / 2, y: win.frame.height / 2)
                dragOffset = off
            }
        }
        win.setFrameOrigin(NSPoint(x: m.x - off.x, y: m.y - off.y))
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragOffset = nil; didDrag = false; pressed = nil }
        if didDrag { onDragEnd?() }
        else if let pressed, pressed === tool(at: event) { pressed.handler() }
    }
}

private func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { min(hi, max(lo, v)) }

/// A pill button that runs a closure; HUD is not an NSObject, so it can't be the target.
final class HUDActionButton: NSButton {
    var handler: () -> Void = {}
    override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(fire) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } // the pill's panel never becomes key
    @objc private func fire() { handler() }
}

/// Hosts the sphere without catching clicks, so a press on it still drags the pill.
final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
