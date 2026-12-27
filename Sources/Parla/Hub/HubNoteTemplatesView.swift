import ParlaCore
import SwiftUI

/// The person's own note templates: the list, and in its place the editor of the one being changed. A sheet, opened from
/// the Notes page's kind menu and from General.
struct HubNoteTemplatesView: View {
    @ObservedObject var model: HubModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: NoteKind?
    @State private var deleting: NoteKind?
    @State private var error: String?

    private var templates: [NoteKind] { model.settings.noteTemplates }

    var body: some View {
        if let draft { NoteTemplateEditor(model: model, template: draft) { self.draft = nil } } else { list }
    }

    private var list: some View {
        HubSheet(title: "Note Templates") {
            ScrollView {
                HubSection("Your templates", footer: "Choose one from the kind menu of a note. You can keep up to \(NoteKind.templateLimit).", accessory: {
                    HubAddButton("New Template") { error = nil; draft = .newTemplate() }.disabled(templates.count >= NoteKind.templateLimit)
                }) {
                    if templates.isEmpty {
                        EmptyHint(text: "No templates yet", detail: "A template is your own headings and instructions for a note.")
                    }
                    ForEach(templates, id: \.id) { template in
                        if template.id != templates.first?.id { HubDivider() }
                        HubRow(template.name, detail: template.sections.map(\.heading).joined(separator: ", ")) {
                            HStack(spacing: 4) {
                                Button("Edit") { error = nil; draft = template }.buttonStyle(HubButtonStyle())
                                    .accessibilityLabel("Edit template: \(template.name)")
                                HubIconButton("trash", label: "Delete template: \(template.name)") { deleting = template }
                            }
                        }
                    }
                }
            }
            .frame(height: 360)
            if let error { HubBanner(text: error) }
        } actions: {
            Button("Done") { dismiss() }.buttonStyle(HubButtonStyle(kind: .primary)).keyboardShortcut(.defaultAction)
        }
        .alert("Delete this template?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { template in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { error = model.deleteNoteTemplate(template.id) }
        } message: { _ in Text("Notes already written with it stay as they are.") }
    }
}

private struct NoteTemplateEditor: View {
    private struct Heading: Identifiable { let id = UUID(); var text: String, type: String }
    @ObservedObject var model: HubModel
    let template: NoteKind, close: () -> Void
    @State private var name: String
    @State private var instructions: String
    @State private var headings: [Heading]
    @State private var error: String?

    init(model: HubModel, template: NoteKind, close: @escaping () -> Void) {
        self.model = model; self.template = template; self.close = close
        _name = State(initialValue: template.name); _instructions = State(initialValue: template.guidance)
        _headings = State(initialValue: template.sections.map { Heading(text: $0.heading, type: $0.type) })
    }

    private static func label(_ type: String) -> String {
        ["prose": "Paragraph", "point": "Bullets", "task": "Tasks", "quote": "Quotes", "question": "Questions"][type] ?? type
    }

    var body: some View {
        HubSheet(title: model.settings.noteTemplates.contains { $0.id == template.id } ? "Edit Template" : "New Template") {
            ScrollView {
                VStack(alignment: .leading, spacing: HubLayout.sectionSpacing) {
                    HubSection(nil) {
                        HubRow("Name") {
                            TextField("Name", text: $name, prompt: Text("Project update")).hubField().hubControl(260).accessibilityLabel("Name")
                        }
                        HubDivider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Instructions").font(.system(size: 13)).foregroundStyle(Theme.text)
                            TextEditor(text: $instructions).hubEditor().frame(height: 110).accessibilityLabel("Instructions")
                            Text("If your AI provider writes your notes, this template's name, headings and instructions are sent with the transcript.")
                                .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .hubInset()
                    }
                    HubSection("Headings", accessory: {
                        HubAddButton("Add Heading") { headings.append(Heading(text: "", type: "point")) }.disabled(headings.count >= NoteKind.headingLimit)
                    }) {
                        ForEach($headings) { $heading in
                            HStack(spacing: 8) {
                                TextField("Heading", text: $heading.text).hubField().labelsHidden().accessibilityLabel("Heading")
                                Picker("Type", selection: $heading.type) {
                                    ForEach(NoteKind.itemTypes, id: \.self) { Text(Self.label($0)).tag($0) }
                                }
                                .hubControl(120).accessibilityLabel("Type of heading: \(heading.text)")
                                HubIconButton("trash", label: "Remove heading: \(heading.text)") { headings.removeAll { $0.id == heading.id } }
                            }
                            .padding(.horizontal, HubLayout.rowInset).padding(.vertical, 6)
                        }
                    }
                }
            }
            .frame(height: 430)
        } actions: {
            if let error { HubNote(error, warning: true).frame(maxWidth: .infinity, alignment: .leading) }
            Button("Cancel", action: close).buttonStyle(HubButtonStyle()).keyboardShortcut(.cancelAction)
            Button("Save Template") {
                error = model.saveNoteTemplate(NoteKind(id: template.id, name: name, guidance: instructions, sections: headings.map {
                    .init(id: $0.text, heading: $0.text, type: $0.type, showsHeading: true)
                }))
                if error == nil { close() }
            }
            .buttonStyle(HubButtonStyle(kind: .primary)).keyboardShortcut(.defaultAction)
        }
    }
}
