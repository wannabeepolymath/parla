import ParlaCore
import SwiftUI

/// One Keychain slot per provider Witty uses. Status only: a saved key is never read back or shown.
struct HubKeysView: View {
    @ObservedObject var model: HubModel
    @State private var statuses: [LinkProvider: CredentialStatus] = [:]
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: HubLayout.sectionSpacing) {
            HubSection("Providers", footer: "Groq, local servers and other addresses stay under AI Cleanup → Base URL and aren’t shared.") {
                ForEach(Array(LinkProvider.allCases.enumerated()), id: \.element) { index, provider in
                    if index > 0 { HubDivider() }
                    KeyRow(provider: provider, status: statuses[provider] ?? .missing,
                           save: { change(provider, $0) }, remove: { change(provider, nil) })
                }
            }
            if let message { HubNote(message, warning: true) }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        let store = model.store.credentials
        statuses = Dictionary(uniqueKeysWithValues: LinkProvider.allCases.map { ($0, store.status($0.scope)) })
    }

    private func change(_ provider: LinkProvider, _ key: String?) {
        do {
            if let key { try model.store.credentials.replace(key, scope: provider.scope) }
            else { try model.store.credentials.remove(provider.scope) }
            message = nil
        } catch { message = (error as? CredentialFailure)?.description ?? "Couldn’t update the key. Try again." }
        refresh()
        model.refreshCredentialStatus() // AI Cleanup may use the same slot
    }
}

private struct KeyRow: View {
    let provider: LinkProvider
    let status: CredentialStatus
    let save: (String) -> Void
    let remove: () -> Void
    @State private var draft = ""
    @State private var replacing = false

    /// Status is an attributes-only lookup; anything but "missing" means an item exists.
    private var saved: Bool { status != .missing }

    var body: some View {
        HubRow(name, detail: detail) {
            HStack(spacing: 8) {
                if saved && !replacing {
                    StatusChip(text: "Saved")
                    Button("Replace…") { replacing = true }.buttonStyle(HubButtonStyle())
                } else {
                    if !saved { StatusChip(text: "Not set", color: Theme.muted) }
                    SecureField("\(name) API key", text: $draft,
                                prompt: Text(saved ? "Paste a replacement key" : "Paste a key"))
                        .hubField().hubControl(160)
                        .onSubmit(commit)
                    if replacing {
                        Button("Cancel") { replacing = false; draft = "" }.buttonStyle(HubButtonStyle())
                    }
                    Button("Save", action: commit).buttonStyle(HubButtonStyle()).disabled(draft.isEmpty)
                }
                HubMoreMenu(label: "\(name) key actions") {
                    Button("Remove Saved Key", role: .destructive, action: remove).disabled(!saved)
                }
            }
        }
    }

    private func commit() {
        guard !draft.isEmpty else { return }
        save(draft); draft = ""; replacing = false
    }

    private var name: String {
        switch provider {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .openrouter: return "OpenRouter"
        case .deepinfra: return "DeepInfra"
        case .google: return "Google AI Studio"
        case .deepgram: return "Deepgram"
        }
    }

    private var detail: String {
        switch provider {
        case .anthropic: return "Cleanup with Claude models"
        case .openai: return "Cleanup with GPT models"
        case .openrouter: return "Cleanup with many models through one key"
        case .deepinfra: return "Cleanup with fast open models"
        case .google: return "Cleanup with Gemini models"
        case .deepgram: return "Saved for Witty. Parla’s own transcription stays on this Mac."
        }
    }
}
