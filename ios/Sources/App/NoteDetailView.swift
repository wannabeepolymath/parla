import SwiftUI
import UIKit
import ParlaCore

/// The value the home list pushes to open a recorded note.
struct RecordedNote: Hashable { let id: UUID }

/// A finished note (lane 11, third phone of `parla-notes-mobile.html`): title, facts, kind menu, Notes and Transcript.
/// Tapping a line opens its proof under it, one at a time, and plays the moment from the chunk's WAV.
struct NoteDetailView: View {
    @EnvironmentObject private var coordinator: DictationCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var model: NoteDetailModel
    @ObservedObject private var processor = DictationCoordinator.shared.processor
    @State private var deleting = false
    @State private var renaming = false
    @State private var draftTitle = ""
    @State private var confirmingRemove = false
    @ScaledMetric(relativeTo: .caption) private var playSize: CGFloat = 28
    @ScaledMetric(relativeTo: .caption) private var clockWidth: CGFloat = 40
    static let soft = Color(red: 0.365, green: 0.365, blue: 0.353)
    static let line = Color.ink.opacity(0.12)
    static let warn = Color(red: 0.910, green: 0.702, blue: 0.294)

    init(id: UUID) {
        let coordinator = DictationCoordinator.shared, settings = coordinator.settings
        _model = StateObject(wrappedValue: NoteDetailModel(id: id, root: coordinator.library.root, recorder: coordinator.notes,
                                                           processor: coordinator.processor, settings: { settings.current },
                                                           dictating: { coordinator.recording || coordinator.isStarting }))
    }

    var body: some View {
        Group {
            if !model.loaded { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let record = model.record { page(record) }
            else { Text("This note was deleted.").foregroundStyle(Self.soft).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .background(Color.paper.ignoresSafeArea()).foregroundStyle(Color.ink)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                ShareLink(item: model.shareText ?? "") { Text("Share") }.disabled(!model.canShare)
                actions
            }
        }
        // Waiting notes refresh while a worker moves through their chunks.
        .task(id: "\(processor.active?.uuidString ?? "") \(processor.pending.count)") {
            await model.load()
            while model.waiting && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                await model.load()
            }
        }
        .onDisappear { model.stopPlayback() }
        .onChange(of: coordinator.busy) { _, busy in if busy { model.stopPlayback(release: false) } } // dictation takes the audio session
        .confirmationDialog("Delete this note and its recording? This can't be undone.", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task { do { try await model.delete(); dismiss() } catch { model.message = "Couldn't delete the note. Try again." } }
            }
        }
        .confirmationDialog(NoteDetailModel.removeNowText, isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { model.setKeepAudio(false) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename note", isPresented: $renaming) {
            TextField("Title", text: $draftTitle)
            Button("Save") { model.rename(draftTitle) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Parla", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") { model.message = nil }
        } message: { Text(model.message ?? "") }
    }

    /// Keep audio, Restore previous, Delete; plus the details the Mac keeps in the same menu.
    private var actions: some View {
        Menu {
            if let record = model.record {
                Toggle("Keep audio", isOn: Binding(get: { record.audioKept }, set: { keep in
                    // Past its 7-day date the audio would go at once, so ask first.
                    if !keep && model.keepOffRemovesNow { confirmingRemove = true } else { model.setKeepAudio(keep) }
                })).disabled(!model.canKeep)
                Text(model.audioText)
                if let processed = model.processed, model.document != nil { Text(processed) }
                if let dropped = model.document?.dropped, dropped > 0 { Text("\(dropped) \(dropped == 1 ? "line" : "lines") left out because they had no source.") }
                Button("Copy notes", systemImage: "doc.on.doc") { if let text = model.copyText { UIPasteboard.general.string = text } }.disabled(!model.canShare)
                if model.hasPrevious { Button("Restore previous", systemImage: "arrow.uturn.backward") { Task { await model.restorePrevious() } }.disabled(!model.canRestore) }
                Button("Delete note…", systemImage: "trash", role: .destructive) { deleting = true }.disabled(!model.canDelete)
            }
        } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Details and actions")
    }

    private func page(_ record: NoteRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(model.title).font(.title2.bold()).tracking(-0.46).padding(.top, 10).padding(.bottom, 4)
                    .onTapGesture { if model.canRename { draftTitle = record.title; renaming = true } }
                    .accessibilityAddTraits(model.canRename ? .isButton : []).accessibilityHint(model.canRename ? "Double-tap to rename" : "")
                facts.padding(.bottom, 10)
                if model.parts.count > 1 { parts }
                kindRow(record).padding(.bottom, 10)
                Picker("View", selection: $model.tab) {
                    Text("Notes").tag(NoteDetailModel.Tab.notes)
                    Text("Transcript").tag(NoteDetailModel.Tab.transcript)
                }.pickerStyle(.segmented).labelsHidden()
                ForEach(Array(model.banners.enumerated()), id: \.offset) { banner($0.element) }
                if model.tab == .notes { notes } else { transcriptTab }
            }.padding(.horizontal, 22).padding(.bottom, 30)
        }
    }

    private var facts: some View {
        let soft = Text(model.facts.joined(separator: "   ")).foregroundStyle(Self.soft)
        let icon = Text(Image(systemName: model.document?.route == "provider" ? "network" : "lock.fill")).font(.caption2)
        let processed = model.processed.map { Text("   \(icon) \($0)") } ?? Text("")
        return Text("\(soft)\(processed)").font(.footnote).fixedSize(horizontal: false, vertical: true)
    }

    /// S4: the parts of one long recording, together.
    private var parts: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(model.parts.enumerated()), id: \.element) { index, part in
                    let current = part == model.id
                    NavigationLink(value: RecordedNote(id: part)) {
                        Text("Part \(index + 1)").font(.footnote.weight(current ? .semibold : .regular))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .foregroundStyle(current ? Color.white : Color.ink)
                            .background(Capsule().fill(current ? Color.ink : Color.ink.opacity(0.07)))
                    }.buttonStyle(.plain).disabled(current).accessibilityAddTraits(current ? .isSelected : [])
                }
            }
        }.padding(.bottom, 10)
    }

    private func kindRow(_ record: NoteRecord) -> some View {
        HStack(spacing: 8) {
            Menu {
                Button("Auto") { Task { await model.switchKind(nil) } }
                Divider()
                ForEach(NoteKind.all, id: \.id) { kind in Button(kind.name) { Task { await model.switchKind(kind.id) } } }
            } label: {
                Text(model.switchingKind ? "Writing notes…" : "\(NoteKind.named(record.kind)?.name ?? "Kind") ▾")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 3).background(Capsule().fill(Color.ink))
            }
            .disabled(!model.canSwitchKind).opacity(model.canSwitchKind || model.switchingKind ? 1 : 0.5)
            .accessibilityLabel("Kind of note: \(NoteKind.named(record.kind)?.name ?? "none")")
            if record.kindChosen == nil, model.document != nil { Text("picked automatically").font(.caption).foregroundStyle(Self.soft) }
        }
    }

    private func banner(_ banner: NoteDetailModel.Banner) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(Self.warn).frame(width: 8, height: 8)
            Text("\(Text(banner.title).bold())\(banner.detail.map { " " + $0 } ?? "")").frame(maxWidth: .infinity, alignment: .leading)
            if banner.retry {
                Button("Retry") { Task { if banner.regenerate { await model.retrySwitch() } else { await model.retry() } } }
                    .font(.footnote.weight(.semibold)).disabled(!(banner.regenerate ? model.canRetrySwitch : model.canRetry))
            }
        }
        .font(.footnote).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 11).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Self.warn.opacity(0.22)))
        .padding(.top, 12)
    }

    // MARK: Notes tab

    private var notes: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.sections, id: \.id) { section in
                if let heading = section.heading {
                    Text(heading).font(.footnote.weight(.semibold)).foregroundStyle(Self.soft).padding(.top, 16)
                } else { Spacer().frame(height: 10) }
                let type = model.sectionType(section.id)
                ForEach(section.items, id: \.id) { item($0, type: type) }
            }
        }
    }

    private func item(_ item: NoteDocument.Item, type: String) -> some View {
        let open = model.openProof == item.id, start = NoteExport.start(item, model.starts) ?? 0
        // At accessibility sizes the time chip moves under the line.
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if type == "task" {
                    Button { model.toggle(item) } label: {
                        Image(systemName: model.isChecked(item) ? "checkmark.square.fill" : "square").font(.body)
                    }.buttonStyle(.plain).accessibilityLabel(model.isChecked(item) ? "Done" : "Not done").accessibilityValue(item.text)
                } else if type == "point" || type == "question" {
                    Circle().fill(Color.ink).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                }
                Button { withAnimation(.easeOut(duration: 0.18)) { model.openProof = open ? nil : item.id } } label: {
                    layout {
                        text(item, type: type).frame(maxWidth: .infinity, alignment: .leading)
                        chip(start, open: open)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(item.text), at \(Self.spoken(start)), has source")
                .accessibilityHint(open ? "Closes the words it came from" : "Opens the words it came from")
            }
            .padding(.vertical, type == "prose" ? 6 : 8)
            if open, let proof = model.proof(item) { proofView(proof, key: item.id).padding(.bottom, 10) }
            if type != "prose" { Rectangle().fill(Self.line).frame(height: 1) }
        }
    }

    @ViewBuilder private func text(_ item: NoteDocument.Item, type: String) -> some View {
        let checked = type == "task" && model.isChecked(item)
        VStack(alignment: .leading, spacing: 2) {
            switch type {
            case "quote": Text("“\(item.text)”").font(.system(.callout, design: .serif))
            case "question" where item.text.hasSuffix("Not said."):
                Text("\(String(item.text.dropLast("Not said.".count)))\(Text("Not said.").foregroundStyle(Self.soft))")
            default:
                Text(item.text).font(type == "prose" ? .callout : .subheadline).strikethrough(checked).foregroundStyle(checked ? Self.soft : Color.ink)
            }
            let who = [item.owner, item.due].compactMap { $0 }.joined(separator: ", ")
            if type == "task", !who.isEmpty { Text(who).font(.caption).foregroundStyle(Self.soft) }
        }
        .font(.subheadline).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }

    private func chip(_ start: Int64, open: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "play.fill").imageScale(.small)
            Text(NoteExport.clock(start))
        }
        .font(.caption.monospacedDigit()).foregroundStyle(open ? Color.white : Self.soft)
        .padding(.leading, 7).padding(.trailing, 8).padding(.vertical, 2)
        .background(Capsule().fill(open ? Color.ink : Color.clear))
        .overlay(Capsule().stroke(open ? Color.ink : Self.line))
        .fixedSize()
    }

    private func proofView(_ proof: NoteDetailModel.Proof, key: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(proof.lines, id: \.id) { line in
                Text(line.text).font(.system(.callout, design: .serif)).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .accessibilityLabel("At \(Self.spoken(line.start)): \(line.text)")
            }
            if !model.audioGone {
                HStack(spacing: 9) {
                    Button { model.play(proof, key: key) } label: {
                        Image(systemName: model.playing == key ? "stop.fill" : "play.fill").font(.caption).foregroundStyle(.white)
                            .frame(width: playSize, height: playSize).background(Circle().fill(Color.ink))
                    }
                    .buttonStyle(.plain).disabled(!model.canPlay(proof.audio)).frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel(model.playing == key ? "Stop" : "Play from \(Self.spoken(proof.lines.first?.start ?? 0))")
                    strip(proof.position)
                    Text(model.playWait ?? "\(max(1, (proof.to - proof.from) / 1000)) sec").font(.caption.monospacedDigit()).foregroundStyle(Self.soft)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white))
    }

    /// The whole recording as bars, with the cited moment in ink.
    private func strip(_ position: ClosedRange<Double>) -> some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<44, id: \.self) { i in
                let at = Double(i) / 43, on = at >= position.lowerBound - 1.0 / 88 && at <= position.upperBound + 1.0 / 88
                RoundedRectangle(cornerRadius: 1).fill(on ? Color.ink : Color.ink.opacity(0.16))
                    .frame(height: 20 * min(1, 0.25 + abs(sin(Double(i) * 1.7) * 0.45 + sin(Double(i) * 0.37) * 0.3)))
            }
        }.frame(height: 20).accessibilityHidden(true)
    }

    // MARK: Transcript tab

    @ViewBuilder private var transcriptTab: some View {
        if let transcript = model.transcript {
            let pauses = model.pausesBeforeLine
            VStack(alignment: .leading, spacing: 0) {
                ForEach(transcript.lines, id: \.id) { line in
                    ForEach(Array((pauses[line.id] ?? []).enumerated()), id: \.offset) { pause in
                        Text(pause.element).font(.caption).foregroundStyle(Self.soft).frame(maxWidth: .infinity).padding(.vertical, 7)
                        Rectangle().fill(Self.line).frame(height: 1)
                    }
                    Button { model.play(line) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(NoteExport.clock(line.start)).font(.caption.monospacedDigit()).foregroundStyle(Self.soft).frame(minWidth: clockWidth, alignment: .leading)
                            Text(line.text).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                            if model.playing == "line-\(line.id)" { Image(systemName: "speaker.wave.2.fill").font(.caption) }
                        }.padding(.vertical, 7).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!model.canPlay(line.audio))
                    .accessibilityLabel("\(line.text), at \(Self.spoken(line.start))")
                    .accessibilityHint(model.canPlay(line.audio) ? "Plays from this line" : model.playWait ?? "")
                    Rectangle().fill(Self.line).frame(height: 1)
                }
                if let wait = model.playWait, !transcript.lines.isEmpty { Text(wait).font(.caption).foregroundStyle(Self.soft).padding(.top, 8) }
            }.padding(.top, 10)
        } else {
            Text("No transcript yet.").foregroundStyle(Self.soft).padding(.top, 20)
        }
    }

    /// "12 minutes 4 seconds" for VoiceOver.
    static func spoken(_ ms: Int64) -> String {
        let seconds = Int(max(0, ms) / 1000), minutes = seconds / 60, rest = seconds % 60
        return [minutes > 0 ? "\(minutes) \(minutes == 1 ? "minute" : "minutes")" : nil, "\(rest) \(rest == 1 ? "second" : "seconds")"]
            .compactMap { $0 }.joined(separator: " ")
    }
}
