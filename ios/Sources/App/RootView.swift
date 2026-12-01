import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject private var coordinator: DictationCoordinator
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var settings: AppSettings
    @State private var menu = false
    @State private var setup = false
    enum Screen { case notes, history, dictionary, snippets, models, settings, account }
    static let destinations = [("Notes", "note.text"), ("History", "clock.arrow.circlepath"), ("Dictionary", "character.book.closed"), ("Snippets", "text.quote"), ("Models", "cpu"), ("Settings", "gearshape"), ("Local account", "person.crop.circle")]
    /// "Home" (the default) and "Scratchpad" (older shortcuts and intents) both open Notes; so does an unknown route.
    static func screen(_ route: String) -> Screen {
        switch route {
        case "History": .history
        case "Dictionary": .dictionary
        case "Snippets": .snippets
        case "Models": .models
        case "Settings": .settings
        case "Local account": .account
        default: .notes
        }
    }
    var body: some View {
        let screen = Self.screen(coordinator.route)
        NavigationStack {
            VStack(spacing: 0) {
                if ["Dictionary", "Snippets", "Models"].contains(coordinator.route) {
                    HStack {
                        Button { coordinator.route = "Notes" } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }.accessibilityLabel("Back to Notes")
                        Spacer(); Text(coordinator.route).fontWeight(.semibold); Spacer(); Color.clear.frame(width: 44, height: 44)
                    }.padding(.horizontal, 16).padding(.bottom, 8)
                } else {
                HStack {
                    Button { menu = true } label: { Image(systemName: "line.3.horizontal").font(.title3).frame(width: 44, height: 44) }.accessibilityLabel("Open menu")
                    Spacer(); ParlaMark(size: 25); Spacer()
                    // The large button is the only record control on Notes.
                    if screen == .notes { Color.clear.frame(width: 44, height: 44) } else {
                    Button {
                        if coordinator.recording { coordinator.stop() }
                        else if coordinator.busy { coordinator.cancel() }
                        else { coordinator.start(pending: coordinator.session?.phase == .requested ? coordinator.session : nil) }
                    } label: {
                        Image(systemName: coordinator.recording ? "stop.fill" : "mic.fill").frame(width: 44, height: 44)
                            .background(coordinator.recording ? Color.lavender : Color("neutral100")).clipShape(Circle())
                    }.accessibilityLabel(coordinator.recording ? "Stop recording" : coordinator.busy ? "Cancel dictation" : "Start dictation")
                    }
                }.padding(.horizontal, 16).padding(.bottom, 8)
                }
                // Notes shows its own timer while recording a note; the banner returns for transcribing.
                if (coordinator.busy || coordinator.session?.phase == .requested) && !(screen == .notes && coordinator.recording && coordinator.session?.destination == .note) { SessionBanner() }
                Group {
                    switch screen {
                    case .notes: NotesHomeView()
                    case .history: HistoryView()
                    case .dictionary: DictionaryView()
                    case .snippets: PairsView(kind: .snippets)
                    case .models: ModelsView()
                    case .settings: SettingsView()
                    case .account: LocalAccountView()
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.background(Color.paper).foregroundStyle(Color.ink)
                .font(.custom("Figtree-Light", size: 17))
                .toolbar(.hidden, for: .navigationBar)
                .sheet(isPresented: $menu) {
                    NavigationStack {
                        List {
                            Section { ParlaMark(size: 35).padding(.vertical, 20).listRowBackground(Color.clear) }
                            Section {
                                ForEach(Self.destinations, id: \.0) { name, symbol in
                                    Button { coordinator.route = name; menu = false } label: { Label(name, systemImage: symbol).foregroundStyle(Color.ink).padding(.vertical, 6) }
                                }
                            }
                            Section { Button("Keyboard setup & practice") { menu = false; setup = true } }
                            Section { Text("On-device speech · Local data").font(.footnote).foregroundStyle(.secondary) }
                        }.scrollContentBackground(.hidden).background(Color.paper)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { menu = false } } }
                    }.presentationDetents([.large])
                }
                .fullScreenCover(isPresented: Binding(get: { !store.library.preferences.onboarded || setup }, set: { setup = $0 })) { OnboardingView() }
                .alert("Parla", isPresented: Binding(get: { coordinator.message != nil || store.error != nil || settings.error != nil }, set: { if !$0 { dismissAlert() } })) {
                    Button("OK") { dismissAlert() }
                } message: { Text(ConsumerCopy.message(coordinator.message ?? store.error ?? settings.error ?? "")) }
        }
    }
    func dismissAlert() { coordinator.message = nil; store.error = nil; settings.error = nil }
}
struct SessionBanner: View {
    @EnvironmentObject private var coordinator: DictationCoordinator
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: coordinator.recording ? "mic.fill" : "waveform")
                Text(title).fontWeight(.semibold)
                Spacer()
                Button("Cancel", role: .cancel) { coordinator.cancel() }
            }
            if coordinator.session?.phase == .requested && !coordinator.isStarting {
                Text("Start here, then return to your app. Up to 5 minutes.").font(.footnote)
                Button("Start microphone") { coordinator.start(pending: coordinator.session) }.buttonStyle(ParlaButtonStyle())
            } else if coordinator.recording {
                HStack { Waveform(active: true); Spacer(); Button("Stop & transcribe") { coordinator.stop() }.fontWeight(.semibold) }
                Text("\(coordinator.inputName) · Return to your keyboard to stop and review.").font(.caption).foregroundStyle(.secondary)
            } else { ProgressView().frame(maxWidth: .infinity) }
        }.padding(18).background(Color.lavender).clipShape(RoundedRectangle(cornerRadius: 20)).padding(.horizontal, 20).padding(.bottom, 12)
    }
    var title: String {
        if coordinator.isStarting { return "Starting microphone…" }
        switch coordinator.session?.phase {
        case .recording: return "Listening"
        case .processing: return "Transcribing…"
        default: return "Keyboard dictation requested"
        }
    }
}
