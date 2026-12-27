import AppKit
import ParlaCore
import SwiftUI
import UniformTypeIdentifiers

/// Lane 07, `docs/design/parla-notes-desktop.html` (second section) and `parla-notes-kinds.html`:
/// the library on the left, the selected note on the right. Hub components and `Theme` only.
struct HubNotesView: View {
    @ObservedObject var hub: HubModel
    @ObservedObject var controller: MeetingHubController
    @StateObject private var notes: HubNotesModel
    let openSettings: () -> Void
    @State private var renaming = false
    @State private var draftTitle = ""
    @State private var confirmDelete = false
    @State private var editingTemplates = false
    @FocusState private var editing: String?

    init(hub: HubModel, controller: MeetingHubController, openSettings: @escaping () -> Void) {
        self.hub = hub; self.controller = controller; self.openSettings = openSettings
        _notes = StateObject(wrappedValue:HubNotesModel(controller:controller,savedSource:{ hub.settings.notesSource },
            saveSource:{ hub.settings.notesSource = $0 },settings:{ hub.settings },
            startRecording:{ controller.noteRecordAction() },stopRecording:{ controller.noteStopAction() }))
    }

    var body: some View {
        HStack(spacing:0) {
            library.frame(width:240)
                .background(Theme.sidebar)
                .overlay(alignment:.trailing) { Rectangle().fill(Theme.border).frame(width:1) }
            VStack(alignment:.leading,spacing:0) {
                toolbar.padding(.horizontal,26).padding(.top,14).padding(.bottom,10)
                if let note = notes.note { page(note) } else { empty }
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        }
        .background(Theme.bg).tint(Theme.accent)
        .onAppear { notes.reload(); notes.refreshApplications() }
        .onDisappear { notes.leave() }
        .onChange(of:notes.recording) { recording in
            // Announced once per change, never per second.
            NSAccessibility.post(element:NSApp as Any,notification:.announcementRequested,
                                 userInfo:[.announcement:recording ? "Recording a note" : "Recording stopped. Saved.",.priority:NSAccessibilityPriorityLevel.high.rawValue])
        }
        .alert("Delete this note and its recording? This can't be undone.",isPresented:$confirmDelete) {
            Button("Cancel",role:.cancel) {}
            Button("Delete",role:.destructive) { notes.delete() }
        }
        // Constant: each button answers, and the answer closes the alert.
        .alert(notes.rewriteConfirmation ?? "",isPresented:.constant(notes.rewriteConfirmation != nil)) {
            Button("Cancel",role:.cancel) { notes.confirmRewrite(false) }
            Button("Write again") { notes.confirmRewrite(true) }
        }
        .sheet(isPresented:$editingTemplates) { HubNoteTemplatesView(model:hub) }
    }

    // MARK: Library

    private var library: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:6) {
                Image(systemName:"magnifyingglass").foregroundStyle(Theme.muted)
                TextField("Search notes",text:$notes.search).textFieldStyle(.plain)
            }
            .font(.system(size:12.5)).padding(.horizontal,8).padding(.vertical,6)
            .background(RoundedRectangle(cornerRadius:7).fill(Theme.field))
            .padding(.horizontal,10).padding(.top,48)
            List(selection:$notes.selected) {
                ForEach(notes.groups,id:\.title) { group in
                    Section(group.title) {
                        ForEach(group.rows) { row in rowView(row).tag(row.id) }
                    }
                }
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden)
            if notes.unreadable > 0 {
                Text("\(notes.unreadable) \(notes.unreadable == 1 ? "note" : "notes") couldn't be read.")
                    .font(.system(size:11)).foregroundStyle(Theme.muted).padding(.horizontal,14).padding(.bottom,10)
            }
        }
    }

    private func rowView(_ row: HubNotesModel.Row) -> some View {
        VStack(alignment:.leading,spacing:1) {
            Text(row.title).font(.system(size:13,weight:.medium)).lineLimit(1).truncationMode(.tail)
            HStack(spacing:6) {
                if let status = row.status {
                    if row.recording { Circle().fill(Theme.danger).frame(width:7,height:7).accessibilityHidden(true) }
                    Text(status).lineLimit(1)
                } else { Text(row.time); Text(row.length) }
            }
            .font(.system(size:11.5)).foregroundStyle(Theme.muted)
        }
        .padding(.leading,row.part == nil ? 0 : 14).padding(.vertical,2)
        .accessibilityElement(children:.combine)
    }

    private var empty: some View {
        VStack(spacing:14) {
            Text(notes.notes.isEmpty ? "No notes yet. Press ⌃⌘R to record one." : "Choose a note.")
                .font(.system(size:13)).foregroundStyle(Theme.muted)
            if notes.notes.isEmpty { recordButton }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:8) { status; Spacer(minLength:8); noteActions; sourceMenu; recordButton }
            VStack(spacing:6) { // a small window, or a long message
                HStack(spacing:8) { Spacer(minLength:0); sourceMenu; recordButton }
                HStack(spacing:8) { status; Spacer(minLength:8); noteActions }
            }
        }
        .font(.system(size:12.5))
    }

    @ViewBuilder private var status: some View {
        if let message = (notes.draft == nil ? nil : notes.message) ?? controller.model.message ?? notes.message { // a failed save outranks older status
            Text(message).font(.system(size:12)).foregroundStyle(Theme.muted).lineLimit(2)
        }
    }

    @ViewBuilder private var noteActions: some View {
        if notes.note != nil {
            HStack(spacing:8) {
                if notes.draft != nil {
                    Button("Cancel",action:notes.cancelEdits).buttonStyle(.plain).foregroundStyle(Theme.muted).accessibilityHint("Discards your edits.")
                    Button("Done",action:notes.saveEdits).buttonStyle(HubButtonStyle()).accessibilityHint("Saves your edits.")
                } else {
                    Button("Edit",action:notes.beginEditing).buttonStyle(.plain).foregroundStyle(Theme.muted).disabled(!notes.canEdit)
                }
                Button("Copy",action:notes.copy).buttonStyle(.plain).foregroundStyle(Theme.muted).disabled(!notes.canExport).help(notes.editWait ?? "")
                Button("Export",action:export).buttonStyle(.plain).foregroundStyle(Theme.muted).disabled(!notes.canExport).help(notes.editWait ?? "")
            }
            .fixedSize()
        }
    }

    private var sourceMenu: some View {
        Menu {
            ForEach(notes.sourceOptions) { option in
                Button { notes.chooseSource(option.id) } label: {
                    if option.label == notes.sourceLabel { Label(option.label,systemImage:"checkmark") } else { Text(option.label) }
                }
            }
            Divider()
            Button("Refresh apps",action:notes.refreshApplications)
            Button("App audio access settings",action:controller.openApplicationPrivacy)
            Button("Microphone access settings",action:controller.openMicrophoneSettings)
        } label: { Text(notes.sourceLabel) }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("Record from: \(notes.sourceLabel)")
    }

    @ViewBuilder private var recordButton: some View {
        if notes.recording {
            Button { notes.stopRecording() } label: { Label("Stop",systemImage:"stop.fill") }
                .buttonStyle(HubButtonStyle(kind:.danger)).accessibilityHint("Stops and saves the note.")
        } else {
            Button { notes.startRecording() } label: { Label("Record a note",systemImage:"waveform") }
                .buttonStyle(HubButtonStyle(kind:.primary)).disabled(!controller.model.captureAvailable)
        }
    }

    // MARK: The note

    private func page(_ note: NoteRecord) -> some View {
        ScrollView {
            VStack(alignment:.leading,spacing:0) {
                title(note)
                facts(note).padding(.top,4).padding(.bottom,14)
                Picker("",selection:$notes.tab) {
                    Text("Notes").tag(HubNotesModel.Tab.notes)
                    Text("Transcript").tag(HubNotesModel.Tab.transcript)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                if notes.tab == .notes { notesTab(note) } else { transcriptTab }
            }
            .padding(.horizontal,26).padding(.bottom,24)
            .frame(maxWidth:760,alignment:.leading)
        }
    }

    @ViewBuilder private func title(_ note: NoteRecord) -> some View {
        if renaming {
            TextField("Title",text:$draftTitle,onCommit:{ notes.rename(draftTitle); renaming = false })
                .textFieldStyle(.plain).font(.system(size:22,weight:.semibold))
                .onExitCommand { renaming = false }
        } else {
            Text(note.title.isEmpty ? (HubNotesModel.status(note) ?? "New note") : note.title)
                .font(.system(size:22,weight:.semibold)).foregroundStyle(Theme.text)
                .onTapGesture { draftTitle = note.title; renaming = true }
                .accessibilityAddTraits(.isButton).accessibilityHint("Click to rename")
        }
    }

    private func facts(_ note: NoteRecord) -> some View {
        // One row where it fits, else two, else three: at the window's usual size one row is too wide.
        ViewThatFits(in:.horizontal) {
            HStack(spacing:14) { recorded; kindMenu(note); processed; details(note) }
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:14) { recorded; details(note) }
                HStack(spacing:14) { kindMenu(note); processed }
            }
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:14) { recorded; details(note) }
                kindMenu(note)
                processed
            }
        }
        .font(.system(size:12.5)).foregroundStyle(Theme.muted).lineLimit(1)
    }
    private var recorded: some View { ForEach(Array(notes.facts.enumerated()),id:\.offset) { Text($0.element) } }
    @ViewBuilder private var processed: some View {
        if let processed = notes.processed {
            Label(processed,systemImage:notes.document?.route == "provider" ? "network" : "lock.fill").foregroundStyle(Theme.text)
        }
    }

    private func kindMenu(_ note: NoteRecord) -> some View {
        HStack(spacing:6) {
            Menu {
                Button("Auto") { notes.switchKind(nil) }
                Divider()
                ForEach(NoteKind.all,id:\.id) { kind in Button(kind.name) { notes.switchKind(kind.id) } }
                Divider()
                if !hub.settings.noteTemplates.isEmpty {
                    ForEach(hub.settings.noteTemplates,id:\.id) { template in Button(template.name) { notes.switchKind(template.id) } }
                    Divider()
                }
                Button("Edit templates…") { editingTemplates = true }
            } label: {
                Text(notes.switchingKind ? "Writing notes…" : notes.kindLabel.count > 30 ? notes.kindLabel.prefix(29) + "…" : notes.kindLabel)
            }
            .menuStyle(.borderlessButton).fixedSize().disabled(!notes.canSwitchKind).help(notes.editWait ?? "")
            .accessibilityLabel("Kind of note: \(notes.kindName ?? "none")")
            if note.kindChosen == nil,notes.document != nil { Text("picked automatically").font(.system(size:12)) }
        }
    }

    private func details(_ note: NoteRecord) -> some View {
        Menu {
            Toggle("Keep audio",isOn:Binding(get:{ note.audioKept },set:{ notes.setKeepAudio($0) })).disabled(!notes.canKeep)
            Text(audioText(note))
            if let wait = notes.storeWait { Text(wait) }
            ForEach(notes.writtenBy,id:\.self) { Text($0) }
            // Engine used: not shown. transcript.json and note.json do not record the speech engine.
            if let document = notes.document {
                if document.dropped > 0 { Text("\(document.dropped) \(document.dropped == 1 ? "line" : "lines") left out because they had no source.") }
            }
            if notes.hasPrevious {
                Button("Restore previous",action:notes.restorePrevious).disabled(notes.editWait != nil)
                if let wait = notes.editWait { Text(wait) }
            }
            Divider()
            Button("Delete note…",role:.destructive) { confirmDelete = true }.disabled(!notes.canDelete)
        } label: { Image(systemName:"ellipsis.circle") }
        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Details and actions")
    }

    private func audioText(_ note: NoteRecord) -> String {
        if notes.audioGone { return "Audio is no longer kept" }
        if note.audioKept { return "Audio kept until you delete the note" }
        return note.audioExpires.map { "Audio expires " + NoteExport.date($0) } ?? "Audio kept until you delete the note"
    }

    // MARK: Notes tab

    private func notesTab(_ note: NoteRecord) -> some View {
        VStack(alignment:.leading,spacing:0) {
            ForEach(Array(notes.banners.enumerated()),id:\.offset) { _,banner in
                HubBanner(text:banner.detail.map { "\(banner.title) \($0)" } ?? banner.title,
                          actionTitle:banner.retry ? "Retry" : nil,action:notes.retry)
                    .disabled(notes.editWait != nil).help(notes.editWait ?? "").padding(.top,12)
            }
            if note.status != .ready,note.status != .failed,let status = HubNotesModel.status(note) {
                Text(status).font(.system(size:13)).foregroundStyle(Theme.muted).padding(.top,20)
            }
            if let draft = notes.draft { ForEach(draft.sections) { editSection($0) } }
            ForEach(notes.draft == nil ? notes.sections : [],id:\.id) { section in
                if let heading = section.heading {
                    Text(heading).font(.system(size:12.5,weight:.semibold)).foregroundStyle(Theme.muted).padding(.top,20).padding(.bottom,2)
                } else { Spacer().frame(height:12) }
                let type = notes.sectionType(section.id)
                ForEach(section.items,id:\.id) { item in itemView(item,type:type) }
            }
        }
    }

    private func editSection(_ section: HubNotesModel.DraftSection) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Text(section.heading).font(.system(size:12.5,weight:.semibold)).foregroundStyle(Theme.muted)
            ForEach(section.lines) { line in
                HStack(alignment:.top,spacing:8) {
                    VStack(alignment:.leading,spacing:4) {
                        TextField("Line",text:Binding(get:{ line.text },set:{ notes.editLine(line.id,text:$0) }),axis:.vertical)
                            .hubField().labelsHidden().focused($editing,equals:line.id).accessibilityLabel("Line in \(section.heading)")
                        if line.type == "task" {
                            HStack(spacing:8) {
                                TextField("Owner",text:Binding(get:{ line.owner },set:{ notes.editLine(line.id,text:notes.draftText(line.id) ?? line.text,owner:$0) })).hubField()
                                TextField("Due",text:Binding(get:{ line.due },set:{ notes.editLine(line.id,text:notes.draftText(line.id) ?? line.text,due:$0) })).hubField()
                            }
                        }
                    }
                    HubIconButton("trash",label:"Delete line: \(line.text)") { notes.deleteLine(line.id) }
                }
            }
            Button("Add a line") {
                notes.addLine(to:section.id,text:"")
                let added = notes.draft?.sections.first { $0.id == section.id }?.lines.last?.id
                DispatchQueue.main.async { editing = added } // once its field exists
            }
            .buttonStyle(.plain).font(.system(size:12.5)).foregroundStyle(Theme.accent).accessibilityLabel("Add a line to \(section.heading)")
        }
        .padding(.top,20)
    }

    private func itemView(_ item: NoteDocument.Item, type: String) -> some View {
        let open = notes.openProof == item.id, start = NoteExport.start(item,notes.starts)
        return VStack(alignment:.leading,spacing:0) {
            HStack(alignment:.firstTextBaseline,spacing:10) {
                if type == "task" {
                    Toggle("",isOn:Binding(get:{ notes.isChecked(item) },set:{ _ in notes.toggle(item) }))
                        .toggleStyle(.checkbox).labelsHidden().accessibilityLabel(notes.isChecked(item) ? "Done" : "Not done")
                } else if type != "prose",type != "quote" {
                    Circle().fill(Theme.text).frame(width:5,height:5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                }
                if let start {
                    Button { notes.openProof = open ? nil : item.id } label: {
                        HStack(alignment:.firstTextBaseline,spacing:12) {
                            itemText(item,type:type).frame(maxWidth:.infinity,alignment:.leading)
                            Label(NoteExport.clock(start),systemImage:"play.fill")
                                .font(.system(size:11.5).monospacedDigit()).labelStyle(.titleAndIcon)
                                .foregroundStyle(open ? Theme.onAccent : Theme.muted)
                                .padding(.horizontal,8).padding(.vertical,2)
                                .background(Capsule().fill(open ? Theme.accent : Color.clear))
                                .overlay(Capsule().stroke(open ? Color.clear : Theme.border))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(ItemKeys(open:{ notes.openProof = notes.openProof == item.id ? nil : item.id },play:{
                        guard let proof = notes.proof(item) else { return }
                        notes.openProof = item.id; notes.play(proof,key:item.id)
                    }))
                    .accessibilityLabel("\(item.text), at \(spoken(start)), has source")
                    .accessibilityHint(open ? "Closes the words it came from" : "Opens the words it came from")
                } else { // a line the person added: nothing to play or open
                    itemText(item,type:type).frame(maxWidth:.infinity,alignment:.leading)
                }
            }
            .padding(.vertical,type == "prose" ? 6 : 9)
            if open,let proof = notes.proof(item) { proofView(proof,key:item.id).padding(.bottom,12) }
            if type != "prose" { Divider().overlay(Theme.border) }
        }
    }

    @ViewBuilder private func itemText(_ item: NoteDocument.Item, type: String) -> some View {
        let checked = type == "task" && notes.isChecked(item)
        VStack(alignment:.leading,spacing:2) {
            switch type {
            case "quote":
                if let line = notes.proof(item)?.lines.first,let speaker = notes.speaker(line) {
                    Text(speaker).font(.system(size:11.5,weight:.semibold)).foregroundStyle(Theme.muted)
                }
                Text("“\(item.text)”").font(.system(size:15.5,design:.serif))
            case "question" where item.text.hasSuffix("Not said."):
                Text(String(item.text.dropLast("Not said.".count))) + Text("Not said.").foregroundColor(Theme.muted)
            default:
                Text(item.text).font(.system(size:type == "prose" ? 15.5 : 14.5)).strikethrough(checked).foregroundStyle(checked ? Theme.muted : Theme.text)
            }
            let who = [item.owner,item.due].compactMap { $0 }.joined(separator:", ")
            if type == "task",!who.isEmpty { Text(who).font(.system(size:12)).foregroundStyle(Theme.muted) }
        }
        .font(.system(size:14.5)).foregroundStyle(Theme.text).fixedSize(horizontal:false,vertical:true)
    }

    private func proofView(_ proof: HubNotesModel.Proof, key: String) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Grid(alignment:.leadingFirstTextBaseline,horizontalSpacing:10,verticalSpacing:6) {
                ForEach(proof.lines,id:\.id) { line in
                    GridRow {
                        Text(notes.speaker(line) ?? "").font(.system(size:11.5,weight:.semibold))
                        Text(notes.time(line.start,proof:true)).font(.system(size:11.5).monospacedDigit()).foregroundStyle(Theme.muted)
                        Text(line.text).font(.system(size:15,design:.serif)).fixedSize(horizontal:false,vertical:true)
                            .textSelection(.enabled).gridColumnAlignment(.leading)
                    }
                }
            }
            if notes.audioGone {
                EmptyView()
            } else {
                HStack(spacing:10) {
                    Button { notes.play(proof,key:key) } label: {
                        Image(systemName:notes.playing == key ? "stop.fill" : "play.fill").font(.system(size:9))
                            .foregroundStyle(Theme.onAccent).frame(width:26,height:26).background(Circle().fill(Theme.accent))
                    }
                    .buttonStyle(.plain).disabled(!notes.canPlay)
                    .accessibilityLabel(notes.playing == key ? "Stop" : "Play from \(spoken(proof.lines.first?.start ?? 0))")
                    strip(proof.position)
                    Text(notes.canPlay ? "\(max(1,(proof.to - proof.from) / 1000)) sec" : HubNotesModel.waitText)
                        .font(.system(size:11.5).monospacedDigit()).foregroundStyle(Theme.muted)
                }
            }
        }
        .padding(.horizontal,14).padding(.vertical,12)
        .background(RoundedRectangle(cornerRadius:10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius:10).stroke(Theme.border))
    }

    /// The whole recording as bars, with the cited moment in the accent colour.
    private func strip(_ position: ClosedRange<Double>) -> some View {
        HStack(alignment:.center,spacing:2) {
            ForEach(0..<72,id:\.self) { i in
                let at = Double(i) / 71, on = at >= position.lowerBound - 1.0 / 144 && at <= position.upperBound + 1.0 / 144
                RoundedRectangle(cornerRadius:1).fill(on ? Theme.accent : Theme.border)
                    .frame(height:22 * min(1,0.25 + abs(sin(Double(i) * 1.7) * 0.45 + sin(Double(i) * 0.37) * 0.3)))
            }
        }
        .frame(height:22).accessibilityHidden(true)
    }

    // MARK: Transcript tab

    @ViewBuilder private var transcriptTab: some View {
        if let transcript = notes.transcript {
            VStack(alignment:.leading,spacing:0) {
                if transcript.lines.isEmpty { Text("Nothing was heard in this recording.").foregroundStyle(Theme.muted).padding(.top,20) }
                ForEach(transcript.lines,id:\.id) { line in
                    Button { notes.play(line) } label: {
                        HStack(alignment:.firstTextBaseline,spacing:10) {
                            Text(NoteExport.clock(line.start)).font(.system(size:11.5).monospacedDigit()).foregroundStyle(Theme.muted).frame(width:44,alignment:.leading)
                            if let speaker = notes.speaker(line) { Text(speaker).font(.system(size:11.5,weight:.semibold)).frame(width:48,alignment:.leading) }
                            Text(line.text).font(.system(size:14)).frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)
                            if notes.playing == "line-\(line.id)" { Image(systemName:"speaker.wave.2.fill").foregroundStyle(Theme.accent) }
                        }
                        .padding(.vertical,6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!notes.canPlay)
                    .accessibilityLabel("\(notes.speaker(line).map { "\($0), " } ?? "")\(line.text), at \(spoken(line.start))")
                    .accessibilityHint(notes.canPlay ? "Plays from this line" : HubNotesModel.waitText)
                }
                if !notes.canPlay,!notes.audioGone,!transcript.lines.isEmpty {
                    Text(HubNotesModel.waitText).font(.system(size:12)).foregroundStyle(Theme.muted).padding(.top,8)
                }
            }
            .padding(.top,14)
        } else {
            Text(notes.note.flatMap(HubNotesModel.status) ?? "No transcript yet.").foregroundStyle(Theme.muted).padding(.top,20)
        }
    }

    // MARK: Actions

    private func export() {
        guard let markdown = notes.markdown,let note = notes.note else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension:"md") ?? .plainText]
        panel.nameFieldStringValue = (note.title.isEmpty ? "Note" : note.title).replacingOccurrences(of:"/",with:"-") + ".md"
        guard panel.runModal() == .OK,let url = panel.url else { return }
        // Never write inside a note's recording store.
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard !controller.exportProtectedRoots.contains(where:{ path.hasPrefix($0.standardizedFileURL.resolvingSymlinksInPath().path + "/") }) else {
            notes.message = "Choose a folder outside Parla's notes."; return
        }
        do { try Data(markdown.utf8).write(to:url,options:.atomic) } catch { notes.message = "Couldn't save the file." }
    }

    enum ItemKey: Equatable { case open, play }
    /// macOS 13's key decision for a focused note item: Return (or Enter) opens, Space plays; never while a text field
    /// types or with a modifier held.
    static func itemKey(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, typing: Bool) -> ItemKey? {
        guard !typing,modifiers.intersection([.command,.control,.option,.shift]).isEmpty else { return nil }
        switch keyCode {
        case 36,76: return .open
        case 49: return .play
        default: return nil
        }
    }

    /// Return opens or closes the focused item's proof; Space plays or stops it. Only the focused item gets these keys,
    /// so Search and Rename keep typing; the list keeps its own Up and Down. macOS 13 has no `onKeyPress`: a local key
    /// monitor lives only while this item has focus, and steps aside for a text field.
    private struct ItemKeys: ViewModifier {
        let open: () -> Void, play: () -> Void
        @FocusState private var focused: Bool
        @State private var monitor: Any?
        func body(content: Content) -> some View {
            if #available(macOS 14.0, *) {
                content.focusable().onKeyPress(.return) { open(); return .handled }.onKeyPress(.space) { play(); return .handled }
            } else {
                content.focused($focused)
                    .onChange(of:focused) { on in
                        stop()
                        guard on,let window = NSApp.keyWindow else { return }
                        monitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [open,play,weak window] event in
                            guard event.window === window else { return event } // another window's keys are its own
                            switch HubNotesView.itemKey(event.keyCode,event.modifierFlags,typing:event.window?.firstResponder is NSText) {
                            case .open?: open(); return nil
                            case .play?: play(); return nil
                            case nil: return event
                            }
                        }
                    }
                    .onDisappear(perform:stop)
            }
        }
        private func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }

    /// "12 minutes 4 seconds" for VoiceOver.
    private func spoken(_ ms: Int64) -> String {
        let seconds = Int(max(0,ms) / 1000), minutes = seconds / 60, rest = seconds % 60
        return [minutes > 0 ? "\(minutes) \(minutes == 1 ? "minute" : "minutes")" : nil,"\(rest) \(rest == 1 ? "second" : "seconds")"]
            .compactMap { $0 }.joined(separator:" ")
    }
}
