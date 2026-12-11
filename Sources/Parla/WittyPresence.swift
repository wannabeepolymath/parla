import AppKit

enum WittyCard: Equatable { case notInstalled, installedNotRunning, linked, linkedNoNotch }

/// Is Witty installed / linked, for the Hub's Witty section. Parla only opens
/// Witty when the user clicks Open Witty.
enum WittyPresence {
    static let bundleID = SignedPeerVerifier.wittyBundleID
    static let downloadURL = URL(string: "https://github.com/wannabeepolymath/myApps/releases/tag/witty")!
    /// Witty needs macOS 15; Parla runs on 13.3+.
    static var supported: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15 }

    /// `running` never counts as installed: a Witty run from the DMG still offers Download.
    /// It stays in the signature because the brief's interface names it.
    static func card(installed: Bool, running: Bool, linked: Bool, notch: Bool) -> WittyCard {
        if linked { return notch ? .linked : .linkedNoNotch }
        return installed ? .installedNotRunning : .notInstalled
    }

    /// A copy in the Trash or on a read-only volume (the mounted DMG) doesn't count.
    static func usableCopy(_ urls: [URL], isReadOnly: (URL) -> Bool = volumeIsReadOnly) -> URL? {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
            .standardizedFileURL.path + "/"
        return urls.first { !$0.standardizedFileURL.path.hasPrefix(trash) && !isReadOnly($0) }
    }

    static func isInstalled(_ urls: [URL], isReadOnly: (URL) -> Bool = volumeIsReadOnly) -> Bool {
        usableCopy(urls, isReadOnly: isReadOnly) != nil
    }

    private static var copies: [URL] { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID) }

    @MainActor static func current() -> WittyCard {
        let link = WittyLink.shared
        return card(installed: isInstalled(copies),
                    running: !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty,
                    linked: link.isConnected, notch: link.drawsParlaStates)
    }

    /// User clicked Open Witty.
    static func open() {
        guard let url = usableCopy(copies) else { return NSLog("Parla: no usable Witty copy to open") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error { NSLog("Parla: opening Witty failed: %@", error.localizedDescription) }
        }
    }

    private static func volumeIsReadOnly(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    }
}
