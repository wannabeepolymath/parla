import AppKit
import SwiftUI
import ParlaCore
import UniformTypeIdentifiers

/// Reachable from Hub → Dictionary; shares its load-error and debounced-save gate.
struct HubVocabularyView: View {
    @ObservedObject var model: HubModel
    @State private var sample = ""
    @State private var confirmReplace = false
    @State private var addingWords = false

    var body: some View {
        VStack(alignment: .leading, spacing: HubLayout.sectionSpacing) {
            HubSection("Replacements", footer: "Swaps exact words or phrases after dictation. Matching is case-sensitive.",
                       accessory: { HubAddButton("Add Replacement") { model.replacements.append(.init()) } }) {
                if model.replacements.isEmpty {
                    EmptyHint(text: model.loadError == nil ? "No replacements yet" : "Replacements can’t be shown",
                              detail: model.loadError == nil ? "Replace a word you say with the text you want, like “k8s” → “Kubernetes”."
                                                             : "They’ll appear once settings.json is fixed.")
                    HubDivider()
                } else {
                    MappingHeader(from: "Replace", to: "With")
                    let problems = model.vocabularyDraft.problems
                    ForEach($model.replacements) { $row in
                        MappingRow(from: $row.source, to: $row.replacement, fromPrompt: "Word or phrase", toPrompt: "Replacement",
                                   problem: problems[row.id],
                                   deleteLabel: "Delete replacement") { model.replacements.removeAll { $0.id == row.id } }
                        HubDivider()
                    }
                }
                HubRow("Try it", detail: sample.isEmpty ? "Type a sentence to preview replacements" : LiteralReplacement.apply(model.vocabularyDraft.replacements, to: sample)) {
                    TextField("Try a sentence", text: $sample, prompt: Text("Type a sentence")).hubField().hubControl()
                }
            }

            HubSection("Import and export", footer: model.transferMessage) {
                HubRow("Dictionary words", detail: "Paste a list or choose a text file") {
                    Button("Add several…") { addingWords = true }.buttonStyle(HubButtonStyle())
                }
                HubDivider()
                HubRow("Words, snippets and replacements", detail: "Share them as a file or bring in someone else’s") {
                    HStack(spacing: 8) {
                        Button("Import…") { model.chooseVocabularyImport() }
                        Button("Export…") { model.exportVocabulary() }
                    }.buttonStyle(HubButtonStyle())
                }
                if let preview = model.importPreview {
                    HubDivider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(preview.incoming.words.count) words · \(preview.incoming.snippets.count) snippets · \(preview.incoming.replacements.count) replacements")
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                        Text("\(preview.conflicts) already exist · \(preview.duplicateWords) duplicates skipped")
                            .font(.system(size: 12)).foregroundStyle(Theme.muted)
                        if !preview.conflictKeys.isEmpty {
                            ScrollView {
                                Text(preview.conflictKeys.joined(separator: "\n"))
                                    .font(.system(size: 12))
                                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            }.frame(maxHeight: 100)
                        }
                        HStack(spacing: 8) {
                            Button("Replace Mine…") { confirmReplace = true }
                                .buttonStyle(HubButtonStyle(kind: .danger))
                                .disabled(preview.incoming.isEmpty)
                            Spacer()
                            Button("Cancel") { model.importPreview = nil }.buttonStyle(HubButtonStyle())
                            Button("Add to Mine") { model.applyVocabulary(.merge) }.buttonStyle(HubButtonStyle(kind: .primary))
                        }
                    }
                    .hubInset()
                }
            }
        }
        .sheet(isPresented: $addingWords) { AddDictionaryWordsSheet(model: model) }
        .alert("Replace your words, snippets and replacements?", isPresented: $confirmReplace) {
            Button("Cancel", role: .cancel) {}
            Button("Replace", role: .destructive) { model.applyVocabulary(.replace) }
        } message: {
            Text("Parla saves a backup first. Other settings aren’t changed.")
        }
    }
}

struct AddDictionaryWordsSheet: View {
    @ObservedObject var model: HubModel
    @Environment(\.dismiss) private var dismiss
    @State var text = ""
    @State private var message: String?

    var body: some View {
        HubSheet(title: "Add words to your Dictionary") {
            VStack(alignment: .leading, spacing: 8) {
                Text("One word or phrase per line").font(.system(size: 13)).foregroundStyle(Theme.text)
                TextEditor(text: $text).hubEditor().frame(height: 160)
                    .accessibilityLabel("One word or phrase per line")
                if let message {
                    Text(message).font(.system(size: 12)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } actions: {
            Button("Choose File…", action: chooseFile).buttonStyle(HubButtonStyle())
            Spacer()
            Button("Close") { dismiss() }.buttonStyle(HubButtonStyle()).keyboardShortcut(.cancelAction)
            Button("Add") {
                let result = model.addDictionaryWords(text)
                text = result.remaining
                message = result.message
            }
            .buttonStyle(HubButtonStyle(kind: .primary))
            .disabled(text.allSatisfy(\.isWhitespace))
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let list = try VocabularyDocument.wordListText(from: url)
            text = text.isEmpty ? list : text + "\n" + list
            message = nil
        } catch let error as VocabularyTransferError {
            message = error.localizedDescription
        } catch {
            message = "Couldn’t open the file. Choose another text file."
        }
    }
}
