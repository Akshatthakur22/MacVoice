import AppKit

/// Once a day, asks GitHub for the latest release number (nothing else is
/// sent) and offers to install a newer one with Homebrew.
@MainActor
final class UpdateChecker {
    static let enabledKey = "checkForUpdates"
    private static let lastCheckKey = "lastUpdateCheck"
    private static let latestRelease = URL(string: "https://api.github.com/repos/Akshatthakur22/MacVoice/releases/latest")!
    private static let downloadPage = URL(string: "https://github.com/Akshatthakur22/MacVoice/releases/latest")!
    private static let upgradeCommand = "brew upgrade --cask akshatthakur22/tap/mac-voice"

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// Never interrupt a dictation with an alert.
    var isBusy: () -> Bool = { false }
    var onStatus: (String) -> Void = { _ in }
    private var timer: Timer?

    private var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
        checkIfDue()
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        guard Self.isEnabled, !isBusy(), Date().timeIntervalSince1970 - last > 86_400 else { return }
        Task { await check(userInitiated: false) }
    }

    func check(userInitiated: Bool) async {
        guard let latest = await Self.latestVersion() else {
            if userInitiated { show("Couldn't check for updates", "Check your internet connection and try again.") }
            return
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
        guard latest.compare(currentVersion, options: .numeric) == .orderedDescending else {
            if userInitiated { show("MacVoice is up to date", "Version \(currentVersion) is the latest.") }
            return
        }
        // Asked again at the next check if the user is dictating right now.
        guard userInitiated || !isBusy() else { UserDefaults.standard.removeObject(forKey: Self.lastCheckKey); return }
        let alert = NSAlert()
        alert.messageText = "MacVoice \(latest) is available"
        alert.informativeText = "You have version \(currentVersion). Updating takes under a minute, then MacVoice restarts."
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Later")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { install() }
    }

    private static func latestVersion() async -> String? {
        var request = URLRequest(url: latestRelease, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return nil }
        return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    private func install() {
        guard let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: FileManager.default.isExecutableFile) else {
            NSWorkspace.shared.open(Self.downloadPage)
            return
        }
        onStatus("Updating MacVoice…")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: brew)
        process.arguments = ["upgrade", "--cask", "akshatthakur22/tap/mac-voice"]
        // Apps don't inherit the shell's PATH; brew needs git and curl from these.
        process.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                               "HOME": NSHomeDirectory()]
        // No terminal to answer a password prompt: fail instead of hanging.
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { finished in
            Task { @MainActor in
                if finished.terminationStatus == 0 { Self.relaunch() } else { self.installFailed() }
            }
        }
        do { try process.run() } catch { installFailed() }
    }

    private func installFailed() {
        onStatus("Update didn't finish")
        let alert = NSAlert()
        alert.messageText = "MacVoice couldn't update itself"
        alert.informativeText = "Run this in Terminal:\n\(Self.upgradeCommand)\n\nOr download the new version from GitHub."
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Open Download Page")
        alert.addButton(withTitle: "Close")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.upgradeCommand, forType: .string)
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(Self.downloadPage)
        default:
            break
        }
    }

    /// Homebrew replaced the app on disk; start the new copy once this one has quit.
    private static func relaunch() {
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? reopen.run()
        NSApp.terminate(nil)
    }

    private func show(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate()
        alert.runModal()
    }
}
