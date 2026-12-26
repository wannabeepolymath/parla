import ParlaCore
import SwiftUI

/// One Keychain slot per provider Witty uses. Status only: a saved key is never read back or shown.
struct HubKeysView: View {
    @ObservedObject var model: HubModel
    @ObservedObject private var sync = WittyKeySync.shared
    @State private var statuses: [LinkProvider: CredentialStatus] = [:]
    @State private var message: String?
    /// A v1 Witty is connected. ponytail: the link has no change signal; polled like the Witty card.
    @State private var linked = false
    private let linkTick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: HubLayout.sectionSpacing) {
            if linked {
                HubSection("Witty") {
                    HubToggleRow("Share keys with Witty", detail: "While both apps are open, keys saved or removed in either app are saved or removed in the other.",
                                 isOn: Binding(get: { sync.sharing }, set: { sync.setSharing($0) }))
                }
                ForEach(sync.conflicts, id: \.self) { provider in
                    HubSection(nil) {
                        HubRow("Witty and Parla have different \(provider.name) keys", detail: "Nothing is copied until you choose one.") {
                            HStack(spacing: 8) {
                                Button("Use Witty’s") { sync.resolve(provider, useParla: false) }.buttonStyle(HubButtonStyle())
                                Button("Use Parla’s") { sync.resolve(provider, useParla: true) }.buttonStyle(HubButtonStyle())
                            }
                        }
                    }
                }
            }
            HubSection("Providers", footer: "Groq, local servers and other addresses stay under AI Cleanup → Base URL and aren’t shared.") {
                ForEach(Array(LinkProvider.allCases.enumerated()), id: \.element) { index, provider in
                    if index > 0 { HubDivider() }
                    KeyRow(provider: provider, status: statuses[provider] ?? .missing, shared: linked && sync.sharing,
                           save: { change(provider, $0) }, remove: { _ = change(provider, nil) })
                }
            }
            if let message { HubNote(message, warning: true) }
        }
        .onAppear { refresh(); refreshLink() }
        .onReceive(linkTick) { _ in refreshLink() }
        .onChange(of: sync.receivedSaves) { _ in refresh() }
    }

    private func refreshLink() {
        let link = WittyLink.shared
        let now = link.isConnected && link.peerVersion == ParlaLinkOutgoing.version
        if now != linked { linked = now }
    }

    private func refresh() {
        let store = model.store.credentials
        statuses = Dictionary(uniqueKeysWithValues: LinkProvider.allCases.map { ($0, store.status($0.scope)) })
    }

    /// False when the save failed, so the row keeps what was typed.
    @discardableResult private func change(_ provider: LinkProvider, _ key: String?) -> Bool {
        defer { refresh() }
        do { message = try model.changeCredential(scope: provider.scope, replacement: key); return true }
        catch { message = (error as? CredentialFailure)?.description ?? "Couldn’t update the key. Try again."; return false }
    }
}

private struct KeyRow: View {
    let provider: LinkProvider
    let status: CredentialStatus
    /// Sharing is on with a linked Witty.
    let shared: Bool
    /// Returns false when the save failed.
    let save: (String) -> Bool
    let remove: () -> Void
    @State private var draft = ""
    @State private var replacing = false

    /// Status is an attributes-only lookup; anything but "missing" means an item exists.
    private var saved: Bool { status != .missing }

    var body: some View {
        HubRow(name, detail: detail) {
            HStack(spacing: 8) {
                if saved && !replacing {
                    StatusChip(text: shared ? "Shared with Witty" : "Saved")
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
        guard save(draft) else { return } // keep the typed key to retry
        draft = ""; replacing = false
    }

    private var name: String { provider.name }

    private var detail: String {
        switch provider {
        case .anthropic: return "Cleanup with Claude models"
        case .openai: return "Cleanup with GPT models"
        case .openrouter: return "Cleanup with many models through one key"
        case .deepinfra: return "Cleanup with fast open models"
        case .google: return "Cleanup with Gemini models"
        case .deepgram: return "Saved only to share with Witty. Parla never uses this key itself."
        }
    }
}

extension LinkProvider {
    var name: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .openrouter: return "OpenRouter"
        case .deepinfra: return "DeepInfra"
        case .google: return "Google AI Studio"
        case .deepgram: return "Deepgram"
        }
    }
}
