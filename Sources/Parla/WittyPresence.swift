import AppKit

enum WittyCard: Equatable { case notInstalled, installedNotRunning, linked, linkedNoNotch }

/// Is Witty installed / linked, for the Hub's Witty section. Parla only opens
/// Witty when the user clicks Open Witty.
enum WittyPresence {
    static let bundleID = SignedPeerVerifier.wittyBundleID
    static let downloadURL = URL(string: "https://github.com/wannabeepolymath/myApps/releases/tag/witty")!
    /// Witty needs macOS 15; Parla runs on 13.3+.
    static var supported: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15 }

    /// `running` doesn't change the card: a running but unlinked Witty still wants Open Witty.
    static func card(installed: Bool, running: Bool, linked: Bool, notch: Bool) -> WittyCard {
        if linked { return notch ? .linked : .linkedNoNotch }
        return installed || running ? .installedNotRunning : .notInstalled
    }

    /// A copy in the Trash or on a read-only volume (the mounted DMG) doesn't count.
    static func isInstalled(_ urls: [URL], isReadOnly: (URL) -> Bool = volumeIsReadOnly) -> Bool {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
            .standardizedFileURL.path + "/"
        return urls.contains { !$0.standardizedFileURL.path.hasPrefix(trash) && !isReadOnly($0) }
    }

    @MainActor static func current() -> WittyCard {
        let link = WittyLink.shared
        return card(installed: isInstalled(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)),
                    running: !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty,
                    linked: link.isConnected, notch: link.drawsParlaStates)
    }

    /// User clicked Open Witty.
    static func open() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    private static func volumeIsReadOnly(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    }
}
