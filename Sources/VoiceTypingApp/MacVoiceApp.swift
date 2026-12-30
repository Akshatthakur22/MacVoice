import AppKit
import Carbon
import CoreGraphics
import ServiceManagement
import Speech
import TypingCore
import VoiceTypingCore

@MainActor
private final class ShortcutCaptureButton: NSButton {
    var onCaptured: ((UInt32, UInt32, String) -> Void)?
    var onCancelled: (() -> Void)?
    var isCapturingShortcut = false

    override func keyDown(with event: NSEvent) {
        guard isCapturingShortcut else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == UInt16(kVK_Escape) {
            onCancelled?()
            return
        }
        guard let characters = event.charactersIgnoringModifiers, !characters.isEmpty else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var carbonModifiers: UInt32 = 0
        if flags.contains(.control) { carbonModifiers |= UInt32(controlKey) }
        if flags.contains(.option) { carbonModifiers |= UInt32(optionKey) }
        if flags.contains(.command) { carbonModifiers |= UInt32(cmdKey) }
        if flags.contains(.shift) { carbonModifiers |= UInt32(shiftKey) }
        guard carbonModifiers & UInt32(controlKey | optionKey | cmdKey) != 0 else {
            NSSound.beep()
            return
        }
        onCaptured?(UInt32(event.keyCode), carbonModifiers, characters)
    }
}

@main
@MainActor
enum VoiceTypingAppMain {
    static func main() {
        guard #available(macOS 26.0, *) else {
            fputs("MacVoice requires macOS 26 or later.\n", stderr)
            return
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = VoiceTypingAppDelegate()
        application.delegate = delegate
        application.run()
    }
}

@MainActor
@available(macOS 26.0, *)
private final class VoiceTypingAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var shortcut: GlobalShortcut?
    private var session: VoiceTypingSession?
    private var currentConfiguredLocale: Locale?
    /// System locale identifier the current session was prepared for. The
    /// configured speech locale may differ (e.g. en_IN system using an installed
    /// en_US model), so compare against this to decide whether to rebuild.
    private var preparedForSystemLocaleID: String?
    private let sessionStartCoordinator = SessionStartCoordinator()
    private let updater = UpdateChecker()
    private var recognizer: AppleSpeechAnalyzerRecognizer?
    private var previousState: VoiceTypingState = .idle
    private var accessibilityPollTimer: Timer?
    private var appleIntelligencePollTimer: Timer?
    private var launchAtLoginCheckbox: NSButton!
    private var soundFeedbackCheckbox: NSButton!
    private var compatibilityTypingCheckbox: NSButton!
    private var accessibilityStatusLabel: NSTextField!
    private var statusLine: NSMenuItem!
    private var toggleMenuItem: NSMenuItem!
    private var controlWindow: NSWindow!
    private var windowStatus: NSTextField!
    private var modeExplanation: NSTextField!
    private var startButton: NSButton!
    private var modePicker: NSPopUpButton!
    private var polisherStatus: NSTextField!
    private var polisherSection: NSStackView!
    private var appleIntelligenceCTAButton: NSButton!
    private var statusSymbol: NSImageView!
    private var shortcutCaptureButton: ShortcutCaptureButton!
    private var shortcutSummary: NSTextField!
    private var shortcutHomeButton: NSButton!
    private var shortcutDisplay = "⌥Space"
    private var customWordsTextView: NSTextView!
    private var replacementsTextView: NSTextView!
    private var vocabularyStatus: NSTextField!
    /// Settings changed while dictating; rebuild the session once it is idle.
    private var needsSessionRebuild = false
    /// Menu bar recording indicator: pulse and elapsed time while listening.
    private var menuBarPulseTimer: Timer?
    private var listeningStartedAt: Date?
    private var menuBarPulseDimmed = false

    /// Replaces the old "typeOneCharacterAtATime" key so everyone gets the
    /// letter-by-letter typing animation back by default.
    private static let animatedTypingKey = "animatedTyping"
    private static var animatedTyping: Bool {
        UserDefaults.standard.object(forKey: animatedTypingKey) as? Bool ?? true
    }
    private static let vocabularyWordsKey = "vocabularyWords"
    private static let vocabularyReplacementsKey = "vocabularyReplacements"
    private static let defaultWordsText = "# One word or phrase per line. Examples:\nAPI\nMacVoice"
    private static let defaultReplacementsText = "# What you say => what to type. Example:\nmac voice => MacVoice"

    /// Three-way Settings choice. Superseded "typingMode" (verbatim/polished
    /// only); migrated once in `migrateTextTierPreferenceIfNeeded()`.
    private enum TextTier: String, CaseIterable {
        case basic, polished, ai
        var polishingMode: PolishingMode { self == .basic ? .verbatim : .polished }
        var displayName: String {
            switch self {
            case .basic: return "Basic"
            case .polished: return "Polished"
            case .ai: return "AI"
            }
        }
    }
    private static let textTierKey = "textTier"
    private static let legacyTypingModeKey = "typingMode"

    /// Runs once at launch, before the first `configureSession()`, so an
    /// existing user's choice survives the move to three tiers.
    private func migrateTextTierPreferenceIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.textTierKey) == nil else { return }
        guard let legacy = defaults.string(forKey: Self.legacyTypingModeKey),
              let mode = PolishingMode(rawValue: legacy) else { return }
        defaults.set((mode == .polished ? TextTier.polished : TextTier.basic).rawValue, forKey: Self.textTierKey)
    }

    /// The active tier: the user's stored choice, or — on first run, with no
    /// stored choice at all — AI if it's available on this Mac, else Polished.
    /// That first-run pick is itself persisted, so it only happens once.
    private func resolvedTextTier() -> TextTier {
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: Self.textTierKey), let tier = TextTier(rawValue: stored) {
            return tier
        }
        let tier: TextTier = Self.appleIntelligenceAvailability() == .available ? .ai : .polished
        defaults.set(tier.rawValue, forKey: Self.textTierKey)
        return tier
    }

    private static func appleIntelligenceAvailability(for locale: Locale = .current) -> AppleIntelligenceAvailability {
        AppleIntelligence.availability(for: locale)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        preserveLegacyShortcutDefaultForExistingUsers()
        let savedShortcut = UserDefaults.standard.dictionary(forKey: "shortcut")
        if let savedShortcut {
            shortcutDisplay = savedShortcut["display"] as? String ?? "⌥Space"
        }
        migrateTextTierPreferenceIfNeeded()
        buildMenu()
        buildControlWindow()
        registerSleepWakeNotifications()
        showControlWindowOnFirstLaunch()
        updater.isBusy = { [weak self] in self.map { $0.previousState != .idle && !$0.isFailedState } ?? false }
        updater.onStatus = { [weak self] in self?.setStatus($0) }
        updater.start()
        Task { @MainActor in
            await self.configureSession()
            // Proactively warm up and verify speech assets in background so dictation is instant
            try? await self.prepareSpeechAssetsAndSession()
        }

        let shortcutKeyCode = (savedShortcut?["keyCode"] as? NSNumber)?.uint32Value ?? GlobalShortcut.defaultKeyCode
        let shortcutModifiers = (savedShortcut?["modifiers"] as? NSNumber)?.uint32Value ?? GlobalShortcut.defaultModifiers
        let onShortcut: () -> Void = { [weak self] in
            Task { @MainActor in
                self?.setStatus("Shortcut detected · starting dictation…")
                self?.toggleListening()
            }
        }
        let shortcut = GlobalShortcut(keyCode: shortcutKeyCode, modifiers: shortcutModifiers)
        do {
            try shortcut.start(onPress: onShortcut)
            self.shortcut = shortcut
            setStatus("Ready · press \(shortcutDisplay) to dictate")
        } catch {
            guard savedShortcut != nil else {
                setStatus("Shortcut unavailable: \(error.localizedDescription)")
                return
            }
            let fallback = GlobalShortcut()
            do {
                try fallback.start(onPress: onShortcut)
                self.shortcut = fallback
                UserDefaults.standard.removeObject(forKey: "shortcut")
                shortcutDisplay = "⌥Space"
                updateShortcutUI()
                setStatus("Saved shortcut was unavailable, so MacVoice restored the default · \(shortcutDisplay)")
            } catch {
                setStatus("The saved and default shortcuts are unavailable. Open Shortcut settings after resolving the conflict.")
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showControlWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityPollTimer?.invalidate()
        appleIntelligencePollTimer?.invalidate()
        shortcut?.stop()
        let currentSession = session
        let startCoordinator = sessionStartCoordinator
        Task { @MainActor in
            await startCoordinator.cancelAndWait()
            await currentSession?.stop()
        }
    }

    private func registerSleepWakeNotifications() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    @objc private func systemWillSleep(_ notification: Notification) {
        guard let session = self.session else { return }
        Task { @MainActor in
            let state = await session.state
            if state == .listening || state == .starting {
                await self.sessionStartCoordinator.cancelAndWait()
                await session.stop()
                self.setStatus("Dictation paused for system sleep")
            }
        }
    }

    @objc private func systemDidWake(_ notification: Notification) {
        // Re-arm the session on wake to refresh stale speech-daemon connections,
        // but never replace a session that is still running (it would keep the
        // microphone open with no way to stop it).
        rebuildSessionWhenIdle()
        Task { @MainActor in
            if await self.session?.state == .idle {
                self.setStatus("Ready · press \(shortcutDisplay) to dictate")
            }
        }
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // Icon only, like system menu bar items; the elapsed time appears
            // next to it while listening.
            button.image = MenuBarIcon.image(for: .idle)
            button.imagePosition = .imageLeading
            button.title = ""
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
            button.toolTip = "MacVoice"
        }

        let menu = NSMenu()
        statusLine = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        toggleMenuItem = NSMenuItem(title: "Start Dictation (\(shortcutDisplay))", action: #selector(toggleFromMenu), keyEquivalent: "")
        toggleMenuItem.target = self
        toggleMenuItem.image = Self.menuSymbol("mic")
        menu.addItem(toggleMenuItem)

        let settings = NSMenuItem(title: "MacVoice Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        settings.image = Self.menuSymbol("gearshape")
        menu.addItem(settings)

        let permission = NSMenuItem(title: "Microphone Access…", action: #selector(requestMicrophoneAccess), keyEquivalent: "")
        permission.target = self
        permission.image = Self.menuSymbol("lock.shield")
        menu.addItem(permission)

        let update = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        update.image = Self.menuSymbol("arrow.down.circle")
        menu.addItem(update)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit MacVoice", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
    }

    private func buildControlWindow() {
        // The bundle's .icns already contains every size; no separate PNG needed.
        let iconImage = NSApplication.shared.applicationIconImage
            ?? NSImage(systemSymbolName: "mic.circle.fill", accessibilityDescription: "MacVoice")!
        let icon = NSImageView(image: iconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityLabel("MacVoice app icon")
        icon.widthAnchor.constraint(equalToConstant: 32).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let title = Self.label("MacVoice", .title)
        let subtitle = Self.label("Speak, and the text appears in your active app", .body)
        let heading = Self.row([icon, title, subtitle])

        statusSymbol = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Dictation status")!)
        statusSymbol.symbolConfiguration = .init(pointSize: 8, weight: .regular)
        statusSymbol.contentTintColor = .tertiaryLabelColor
        windowStatus = Self.label("Idle", .body)
        windowStatus.textColor = .labelColor
        windowStatus.maximumNumberOfLines = 3
        let statusRow = Self.row([statusSymbol, windowStatus])

        startButton = NSButton(title: "Start Dictation", target: self, action: #selector(toggleFromMenu))
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"
        startButton.controlSize = .large

        let modeSummary = Self.label("", .body)
        self.modeSummary = modeSummary

        shortcutHomeButton = NSButton(title: "Shortcut: \(shortcutDisplay)  ·  Change…", target: self, action: #selector(showShortcutTab))
        shortcutHomeButton.bezelStyle = .inline
        shortcutHomeButton.setAccessibilityLabel("Current dictation shortcut \(shortcutDisplay). Open shortcut settings.")
        let dictateHelp = Self.label("Click any text field in any app, press your shortcut, and speak.", .body)

        let testSandboxLabel = Self.label("Try it here", .title)
        let testSandbox = NSTextField()
        testSandbox.placeholderString = "Click here, press \(shortcutDisplay), and speak"
        testSandbox.font = .systemFont(ofSize: 13)

        let dictatePage = makePage([statusRow, startButton, modeSummary, shortcutHomeButton, dictateHelp, testSandboxLabel, testSandbox])

        let modeTitle = Self.label("How MacVoice handles what you say", .title)
        modePicker = NSPopUpButton()
        modePicker.addItems(withTitles: ["Basic", "Polished", "AI"])
        modePicker.selectItem(at: TextTier.allCases.firstIndex(of: resolvedTextTier()) ?? 1)
        modePicker.target = self
        modePicker.action = #selector(modeChanged)
        modeExplanation = Self.label("", .body)
        polisherStatus = Self.label("", .help)
        appleIntelligenceCTAButton = NSButton(
            title: "Turn On Apple Intelligence…", target: self, action: #selector(requestAppleIntelligenceAccess))
        appleIntelligenceCTAButton.bezelStyle = .rounded
        appleIntelligenceCTAButton.isHidden = true
        polisherSection = NSStackView(views: [polisherStatus, appleIntelligenceCTAButton])
        polisherSection.orientation = .vertical
        polisherSection.alignment = .leading
        polisherSection.spacing = 8
        let modesPage = makePage([modeTitle, modePicker, modeExplanation, polisherSection])
        polisherStatus.widthAnchor.constraint(equalTo: polisherSection.widthAnchor).isActive = true
        polisherSection.widthAnchor.constraint(equalTo: modeExplanation.widthAnchor).isActive = true

        let wordsTitle = Self.label("Custom words", .title)
        let wordsHelp = Self.label("One per line: names, product terms, jargon. MacVoice corrects near-misses to these spellings in every mode; multi-word terms work best in Polished and AI.", .help)
        let (wordsEditor, wordsTextView) = makeTextEditor(
            UserDefaults.standard.string(forKey: Self.vocabularyWordsKey) ?? Self.defaultWordsText)
        customWordsTextView = wordsTextView
        let replacementsTitle = Self.label("Replacements", .title)
        let replacementsHelp = Self.label("One per line: what you say => what to type. Whole words, any capitalization, in Polished and AI. Use \\n for a line break.", .help)
        let (replacementsEditor, replacementsView) = makeTextEditor(
            UserDefaults.standard.string(forKey: Self.vocabularyReplacementsKey) ?? Self.defaultReplacementsText)
        replacementsTextView = replacementsView
        let saveWords = NSButton(title: "Save Words", target: self, action: #selector(saveVocabulary))
        saveWords.bezelStyle = .rounded
        vocabularyStatus = Self.label("", .help)
        let wordsPage = makePage([wordsTitle, wordsHelp, wordsEditor, replacementsTitle, replacementsHelp, replacementsEditor,
                                  Self.row([saveWords, vocabularyStatus])])

        let shortcutTitle = Self.label("Dictation shortcut", .title)
        shortcutSummary = Self.label("", .body)
        shortcutCaptureButton = ShortcutCaptureButton(title: shortcutDisplay, target: self, action: #selector(beginShortcutRecording))
        shortcutCaptureButton.bezelStyle = .rounded
        shortcutCaptureButton.controlSize = .large
        shortcutCaptureButton.setAccessibilityLabel("Dictation shortcut: \(shortcutDisplay). Press to change.")
        shortcutCaptureButton.onCaptured = { [weak self] keyCode, modifiers, keyName in
            self?.finishShortcutRecording(keyCode: keyCode, modifiers: modifiers, keyName: keyName)
        }
        shortcutCaptureButton.onCancelled = { [weak self] in self?.cancelShortcutRecording() }
        let resetShortcut = NSButton(title: "Restore Default", target: self, action: #selector(resetShortcut))
        resetShortcut.bezelStyle = .rounded
        let shortcutTip = Self.label("Use a combination with Control, Option, or Command. If another app already uses it, MacVoice keeps your current shortcut. Press Escape while recording to cancel.", .help)
        let shortcutPage = makePage([shortcutTitle, shortcutSummary, Self.row([shortcutCaptureButton, resetShortcut]), shortcutTip])
        updateShortcutUI()

        let appearanceLabel = Self.label("Appearance", .title)
        let appearancePicker = NSPopUpButton()
        appearancePicker.addItems(withTitles: ["System", "Light", "Dark"])
        let savedAppearance = UserDefaults.standard.string(forKey: "appearance") ?? "system"
        appearancePicker.selectItem(at: ["system", "light", "dark"].firstIndex(of: savedAppearance) ?? 0)
        appearancePicker.target = self
        appearancePicker.action = #selector(appearanceChanged(_:))

        let optionsTitle = Self.label("Options", .title)
        launchAtLoginCheckbox = NSButton(checkboxWithTitle: "Open MacVoice at login", target: self, action: #selector(toggleLaunchAtLogin(_:)))
        launchAtLoginCheckbox.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        soundFeedbackCheckbox = NSButton(checkboxWithTitle: "Play a sound when dictation starts and stops", target: self, action: #selector(toggleSoundFeedback(_:)))
        soundFeedbackCheckbox.state = Self.soundFeedbackEnabled ? .on : .off
        compatibilityTypingCheckbox = NSButton(checkboxWithTitle: "Type letter by letter (off: insert text instantly)", target: self, action: #selector(toggleCompatibilityTyping(_:)))
        compatibilityTypingCheckbox.state = Self.animatedTyping ? .on : .off
        let updatesCheckbox = NSButton(checkboxWithTitle: "Check for updates once a day", target: self, action: #selector(toggleUpdateChecks(_:)))
        updatesCheckbox.state = UpdateChecker.isEnabled ? .on : .off

        let permissionsTitle = Self.label("Permissions", .title)
        let accessHelp = Self.label("MacVoice needs the microphone to hear you, and Accessibility to type into other apps.", .help)
        accessibilityStatusLabel = Self.label("", .body)
        updateAccessibilityStatusUI()
        let generalPage = makePage([
            appearanceLabel, appearancePicker,
            optionsTitle, launchAtLoginCheckbox, soundFeedbackCheckbox, compatibilityTypingCheckbox, updatesCheckbox,
            permissionsTitle, accessHelp, accessibilityStatusLabel,
            Self.row([NSButton(title: "Microphone Access…", target: self, action: #selector(requestMicrophoneAccess)),
                      NSButton(title: "Accessibility Settings…", target: self, action: #selector(requestTypingAccess))])
        ])

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Development build"
        let aboutPage = makePage([
            Self.label("About MacVoice", .title),
            Self.label("MacVoice is a local-first voice typing utility. Audio is processed on this Mac, in memory, during dictation. Basic types recognized words as you speak, Polished cleans them up as you speak, and AI rewrites the dictation with Apple Intelligence on this Mac when you release the shortcut.\n\nMacVoice never sends your audio or text anywhere and never stores transcripts. Its only network request is the daily update check, which asks GitHub for the latest version number.\n\nRequires macOS 26 or later.", .body),
            Self.label("Version \(version) · Speech language \(Locale.current.identifier)", .help)
        ])

        let tabs = NSTabView(frame: .zero)
        tabs.tabViewType = .topTabsBezelBorder
        for (identifier, label, view) in [
            ("dictate", "Dictate", dictatePage),
            ("modes", "Modes", modesPage),
            ("words", "Words", wordsPage),
            ("shortcut", "Shortcut", shortcutPage),
            ("settings", "General", generalPage),
            ("about", "About", aboutPage)
        ] {
            let item = NSTabViewItem(identifier: identifier)
            item.label = label
            item.view = view
            tabs.addTabViewItem(item)
        }
        self.tabView = tabs

        let root = NSStackView(views: [heading, tabs])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 16
        root.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 620))
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            tabs.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])

        controlWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        controlWindow.title = "MacVoice"
        controlWindow.contentView = content
        controlWindow.isReleasedWhenClosed = false
        controlWindow.minSize = NSSize(width: 540, height: 600)
        controlWindow.defaultButtonCell = startButton.cell as? NSButtonCell
        updateModeUI()
        applyAppearance(savedAppearance)
        controlWindow.center()
    }

    private enum TextRole { case title, body, help }

    /// The window's three text styles: section titles, body copy, and help notes.
    private static func label(_ text: String, _ role: TextRole) -> NSTextField {
        let field = role == .title ? NSTextField(labelWithString: text) : NSTextField(wrappingLabelWithString: text)
        switch role {
        case .title:
            field.font = .systemFont(ofSize: 15, weight: .semibold)
            field.identifier = NSUserInterfaceItemIdentifier("title")
        case .body:
            field.font = .systemFont(ofSize: 13)
            field.textColor = .secondaryLabelColor
        case .help:
            field.font = .systemFont(ofSize: 11)
            field.textColor = .secondaryLabelColor
        }
        return field
    }

    private static func row(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private static var soundFeedbackEnabled: Bool {
        UserDefaults.standard.object(forKey: "soundFeedbackEnabled") as? Bool ?? true
    }

    private var modeSummary: NSTextField!
    private var tabView: NSTabView!

    /// A tab's content: views stacked at full width, with more room before
    /// each section title than between the items inside a section.
    private func makePage(_ views: [NSView]) -> NSView {
        let page = NSView(frame: NSRect(x: 0, y: 0, width: 490, height: 440))
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: page.topAnchor, constant: 16)
        ])
        for (index, view) in views.enumerated() {
            if view.identifier?.rawValue == "title", index > 0 { stack.setCustomSpacing(20, after: views[index - 1]) }
            let fills = view is NSScrollView || view === startButton
                || (view as? NSTextField).map { $0.isEditable || $0.cell?.wraps == true } == true
            if fills { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        }
        return page
    }

    private func makeTextEditor(_ text: String) -> (NSScrollView, NSTextView) {
        let scroll = NSTextView.scrollableTextView()
        let textView = scroll.documentView as! NSTextView
        textView.string = text
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 4)
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 88).isActive = true
        return (scroll, textView)
    }

    private func storedVocabulary() -> Vocabulary {
        Vocabulary(
            wordsText: UserDefaults.standard.string(forKey: Self.vocabularyWordsKey) ?? "",
            replacementsText: UserDefaults.standard.string(forKey: Self.vocabularyReplacementsKey) ?? ""
        )
    }

    @objc private func saveVocabulary() {
        let wordsText = customWordsTextView.string
        let replacementsText = replacementsTextView.string
        UserDefaults.standard.set(wordsText, forKey: Self.vocabularyWordsKey)
        UserDefaults.standard.set(replacementsText, forKey: Self.vocabularyReplacementsKey)
        let vocabulary = Vocabulary(wordsText: wordsText, replacementsText: replacementsText)
        var message = "Saved \(vocabulary.words.count) word\(vocabulary.words.count == 1 ? "" : "s") and \(vocabulary.replacements.count) replacement\(vocabulary.replacements.count == 1 ? "" : "s")."
        if let bad = vocabulary.invalidLines.first {
            message += " Skipped \"\(bad)\" (use =>)."
        }
        vocabularyStatus.stringValue = message
        vocabularyStatus.textColor = vocabulary.invalidLines.isEmpty ? .secondaryLabelColor : .systemOrange
        rebuildSessionWhenIdle()
    }

    /// Applies new settings now if idle, otherwise right after this dictation.
    private func rebuildSessionWhenIdle() {
        Task { @MainActor in
            let state = await self.session?.state
            switch state {
            case .listening?, .starting?, .stopping?:
                self.needsSessionRebuild = true
            default:
                await self.configureSession(locale: self.currentConfiguredLocale ?? Locale.current)
            }
        }
    }

    @objc private func showShortcutTab() {
        tabView.selectTabViewItem(withIdentifier: "shortcut")
    }

    @objc private func appearanceChanged(_ sender: NSPopUpButton) {
        let preference = ["system", "light", "dark"][max(0, sender.indexOfSelectedItem)]
        UserDefaults.standard.set(preference, forKey: "appearance")
        applyAppearance(preference)
    }

    private func applyAppearance(_ preference: String) {
        switch preference {
        case "light": NSApplication.shared.appearance = NSAppearance(named: .aqua)
        case "dark": NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        default: NSApplication.shared.appearance = nil
        }
    }

    private func showControlWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        controlWindow?.makeKeyAndOrderFront(nil)
    }

    /// MacVoice is `LSUIElement` (menu-bar only, no Dock icon): on every
    /// launch after the first, that's deliberate - a silent background
    /// utility. But on the very first-ever launch, that silence means a
    /// brand-new user sees literally nothing happen except one more small
    /// icon appearing among however many others are already in their menu
    /// bar - easy to miss entirely, and nothing tells them the shortcut,
    /// walks them through permissions, or confirms the install worked. So
    /// this one case gets an explicit window, exactly once.
    private static let hasLaunchedBeforeKey = "hasLaunchedBefore"

    /// The global shortcut default changed from Control+Option+Space to
    /// Option+Space. A brand-new install should just get the new default -
    /// but anyone who already ran a prior build and never customized their
    /// shortcut has no "shortcut" key in UserDefaults either, which looks
    /// identical to a fresh install. Without this, their muscle-memory
    /// shortcut would silently stop working on update and a different one
    /// would silently start, with no indication why. Checked and pinned
    /// *before* `showControlWindowOnFirstLaunch()` flips `hasLaunchedBefore`
    /// to true, so this only ever fires once, for existing users only.
    private func preserveLegacyShortcutDefaultForExistingUsers() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.hasLaunchedBeforeKey),
              defaults.dictionary(forKey: "shortcut") == nil else { return }
        defaults.set(
            ["keyCode": Int(kVK_Space), "modifiers": Int(controlKey | optionKey), "display": "⌃⌥Space"],
            forKey: "shortcut"
        )
    }

    private func showControlWindowOnFirstLaunch() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.hasLaunchedBeforeKey) else { return }
        defaults.set(true, forKey: Self.hasLaunchedBeforeKey)
        showControlWindow()
    }

    @objc private func beginShortcutRecording() {
        guard let shortcut else {
            setStatus("The global shortcut could not be registered. Restart MacVoice before changing it.")
            return
        }
        guard let session else { return }
        Task {
            let state = await session.state
            let canEdit: Bool
            if case .idle = state { canEdit = true }
            else if case .failed = state { canEdit = true }
            else { canEdit = false }
            guard canEdit else {
                setStatus("Stop dictation before changing the shortcut")
                return
            }
            shortcut.suspend()
            shortcutCaptureButton.isCapturingShortcut = true
            shortcutCaptureButton.title = "Press a shortcut…  (Esc to cancel)"
            shortcutCaptureButton.setAccessibilityLabel("Press the new dictation shortcut. Press Escape to cancel.")
            controlWindow.makeFirstResponder(shortcutCaptureButton)
            setStatus("Choose a shortcut with Control, Option, or Command")
        }
    }

    private func finishShortcutRecording(keyCode: UInt32, modifiers: UInt32, keyName: String) {
        guard let shortcut else {
            stopShortcutRecording()
            setStatus("The global shortcut is unavailable. Restart MacVoice and try again.")
            return
        }
        let display = Self.formatShortcut(modifiers: modifiers, keyName: keyName)
        do {
            try shortcut.update(keyCode: keyCode, modifiers: modifiers)
            UserDefaults.standard.set(["keyCode": Int(keyCode), "modifiers": Int(modifiers), "display": display], forKey: "shortcut")
            shortcutDisplay = display
            stopShortcutRecording()
            updateShortcutUI()
            setStatus("Shortcut changed to \(display)")
        } catch {
            stopShortcutRecording()
            updateShortcutUI()
            setStatus("That shortcut is already in use. Your previous shortcut is still active.")
        }
    }

    private func cancelShortcutRecording() {
        do { try shortcut?.resume() }
        catch { setStatus("Could not restore shortcut: \(error.localizedDescription)") }
        stopShortcutRecording()
        updateShortcutUI()
        setStatus("Shortcut unchanged · \(shortcutDisplay)")
    }

    private func stopShortcutRecording() {
        shortcutCaptureButton.isCapturingShortcut = false
        shortcutCaptureButton.title = shortcutDisplay
        shortcutCaptureButton.setAccessibilityLabel("Dictation shortcut: \(shortcutDisplay). Press to change.")
    }

    @objc private func resetShortcut() {
        guard let shortcut else {
            setStatus("The global shortcut is unavailable. Restart MacVoice and try again.")
            return
        }
        do {
            try shortcut.update(keyCode: GlobalShortcut.defaultKeyCode, modifiers: GlobalShortcut.defaultModifiers)
            stopShortcutRecording()
            UserDefaults.standard.removeObject(forKey: "shortcut")
            shortcutDisplay = "⌥Space"
            updateShortcutUI()
            setStatus("Default shortcut restored · \(shortcutDisplay)")
        } catch {
            setStatus("Could not restore the default shortcut: \(error.localizedDescription)")
        }
    }

    private func updateShortcutUI() {
        shortcutCaptureButton?.title = shortcutDisplay
        shortcutCaptureButton?.setAccessibilityLabel("Dictation shortcut: \(shortcutDisplay). Press to change.")
        shortcutHomeButton?.title = "Shortcut: \(shortcutDisplay)  ·  Change…"
        shortcutHomeButton?.setAccessibilityLabel("Current dictation shortcut \(shortcutDisplay). Open shortcut settings.")
        shortcutSummary?.stringValue = "Press it in any app to start or stop dictation. Default: Option + Space"
        toggleMenuItem?.title = "Start Dictation (\(shortcutDisplay))"
    }

    private static func formatShortcut(modifiers: UInt32, keyName: String) -> String {
        var result = ""
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }
        let normalized: String
        switch keyName {
        case " ": normalized = "Space"
        case "\r", "\n": normalized = "Return"
        case "\t": normalized = "Tab"
        default: normalized = keyName.uppercased()
        }
        return result + normalized
    }

    @objc private func toggleFromMenu() {
        toggleListening()
    }

    @objc private func openSettings() {
        showControlWindow()
    }

    private func toggleListening() {
        sessionStartCoordinator.begin(operation: { [weak self] in
            guard let self else { return }
            try await self.performToggle()
        }, onFailure: { [weak self] error in
            self?.setStatus(error.localizedDescription)
        })
    }

    private func performToggle() async throws {
        try Task.checkCancellation()
        var currentState: VoiceTypingState = .idle
        var wasFailed = false
        if let currentSession = self.session {
            currentState = await currentSession.state
            try Task.checkCancellation()
            if currentState == .listening || currentState == .starting || currentState == .stopping {
                await currentSession.stop()
                return
            }
            if case .failed = currentState {
                await currentSession.resetFailure()
                wasFailed = true
                currentState = .idle
            }
        }
        guard currentState == .idle else { return }
        let hasMicrophonePermission = await AudioCapture.requestPermission()
        try Task.checkCancellation()
        guard hasMicrophonePermission else {
            setStatus("Microphone access denied")
            return
        }
        guard CGPreflightPostEventAccess() else {
            setStatus("Enable MacVoice under Privacy & Security → Accessibility, then reopen the app")
            requestTypingAccess()
            return
        }
        if IsSecureEventInputEnabled() {
            setStatus("Secure input active — cannot type into password or secure fields")
            return
        }

        // If previously failed (e.g. Try Again clicked), or session is nil, or locale changed:
        // thoroughly prepare speech assets and build a clean, fresh session.
        if wasFailed || self.session == nil || self.preparedForSystemLocaleID != Locale.current.identifier {
            setStatus("Preparing on-device speech for \(Locale.current.identifier)…")
            try await prepareSpeechAssetsAndSession()
        }
        try Task.checkCancellation()
        guard let activeSession = self.session else {
            throw SpeechRecognizerError.modelLoadFailed("Could not initialize voice typing session.")
        }
        do {
            try await activeSession.start()
        } catch VoiceTypingSessionError.invalidState {
            // Hotkey toggled rapidly while session was in transition; safely ignore without destroying handles
            return
        } catch {
            // Re-arm session on genuine failure so subsequent attempts create fresh recognizer handles
            self.session = nil
            self.recognizer = nil
            throw error
        }
    }

    /// Finds and prepares an Apple-supported locale for the Mac's language.
    /// Already-installed same-language assets win, avoiding an unnecessary
    /// download when a compatible regional model is already on the device.
    private func prepareSpeechAssetsAndSession() async throws {
        try Task.checkCancellation()
        let systemLocale = Locale.current
        let systemLanguage = systemLocale.language.languageCode?.identifier
        let targetID = Self.normalizedLocaleID(systemLocale.identifier)

        let installedLocales = await SpeechTranscriber.installedLocales
        try Task.checkCancellation()

        // 1. If an exact match is already installed on disk (e.g. en_IN), use it immediately!
        if let exactInstalled = installedLocales.first(where: { Self.normalizedLocaleID($0.identifier) == targetID }) {
            await configureSession(locale: exactInstalled)
            preparedForSystemLocaleID = systemLocale.identifier
            return
        }

        // 2. If another regional match of the same language is already installed (e.g. en_US or en_GB), use it!
        let installedSameLanguage = installedLocales.filter {
            $0.language.languageCode?.identifier == systemLanguage
        }
        if let preferred = installedSameLanguage.first {
            await configureSession(locale: preferred)
            preparedForSystemLocaleID = systemLocale.identifier
            return
        }

        // 3. Not installed on disk at all: attempt download for the system locale once
        setStatus("Checking Apple speech model · \(systemLocale.identifier)… First setup may download it.")
        let candidateRecognizer = AppleSpeechAnalyzerRecognizer(locale: systemLocale)
        try await candidateRecognizer.installAssets()
        await configureSession(locale: systemLocale)
        preparedForSystemLocaleID = systemLocale.identifier
    }

    private static func normalizedLocaleID(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "-", with: "_").lowercased()
    }

    @objc private func requestMicrophoneAccess() {
        Task {
            let allowed = await AudioCapture.requestPermission()
            setStatus(allowed ? "Microphone access granted" : "Microphone access denied")
        }
    }

    @objc private func requestTypingAccess() {
        if CGPreflightPostEventAccess() {
            setStatus("Keyboard typing access is already granted")
            updateAccessibilityStatusUI()
            return
        }
        let granted = CGRequestPostEventAccess()
        if granted {
            setStatus("Keyboard typing access granted")
            updateAccessibilityStatusUI()
            return
        }

        setStatus("Opening System Settings… Toggle MacVoice ON under Accessibility")
        if let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(settingsURL)
        }
        startAccessibilityPolling()
    }

    private func startAccessibilityPolling() {
        accessibilityPollTimer?.invalidate()
        let deadline = Date().addingTimeInterval(120)
        accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else {
                    timer.invalidate()
                    return
                }
                if Date() > deadline {
                    timer.invalidate()
                    self.accessibilityPollTimer = nil
                    self.updateAccessibilityStatusUI()
                    return
                }
                if CGPreflightPostEventAccess() {
                    timer.invalidate()
                    self.accessibilityPollTimer = nil
                    self.setStatus("Keyboard typing access granted! Ready to dictate.")
                    self.updateAccessibilityStatusUI()
                    let soundEnabled = UserDefaults.standard.object(forKey: "soundFeedbackEnabled") == nil || UserDefaults.standard.bool(forKey: "soundFeedbackEnabled")
                    if soundEnabled {
                        NSSound(named: "Glass")?.play()
                    }
                }
            }
        }
    }

    private func updateAccessibilityStatusUI() {
        guard accessibilityStatusLabel != nil else { return }
        let hasAccess = CGPreflightPostEventAccess()
        accessibilityStatusLabel.stringValue = hasAccess
            ? "Accessibility is on: MacVoice can type into other apps"
            : "Accessibility is off: turn on MacVoice in System Settings"
        accessibilityStatusLabel.textColor = hasAccess ? .systemGreen : .systemOrange
    }

    /// Shows the CTA only when AI is the chosen tier and only Apple
    /// Intelligence being off is actually fixable from System Settings —
    /// ineligible hardware or an unsupported language has no settings toggle
    /// to open, so no button is shown for those.
    private func updateAppleIntelligenceCTA(for tier: TextTier) {
        guard appleIntelligenceCTAButton != nil else { return }
        let showCTA = tier == .ai && Self.appleIntelligenceAvailability() == .notEnabled
        appleIntelligenceCTAButton.isHidden = !showCTA
        if !showCTA {
            appleIntelligencePollTimer?.invalidate()
            appleIntelligencePollTimer = nil
        }
    }

    @objc private func requestAppleIntelligenceAccess() {
        setStatus("Opening System Settings… Turn Apple Intelligence ON, then come back")
        if let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Settings.AppleIntelligence-Siri") {
            NSWorkspace.shared.open(settingsURL)
        }
        startAppleIntelligencePolling()
    }

    /// There's no "await the grant" API for Apple Intelligence, so this
    /// polls current availability the same way `startAccessibilityPolling()`
    /// does for the Accessibility permission.
    private func startAppleIntelligencePolling() {
        appleIntelligencePollTimer?.invalidate()
        let deadline = Date().addingTimeInterval(120)
        appleIntelligencePollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else {
                    timer.invalidate()
                    return
                }
                if Date() > deadline {
                    timer.invalidate()
                    self.appleIntelligencePollTimer = nil
                    return
                }
                if Self.appleIntelligenceAvailability() == .available {
                    timer.invalidate()
                    self.appleIntelligencePollTimer = nil
                    self.setStatus("Apple Intelligence is on! AI mode is now active.")
                    self.updateModeUI()
                    self.rebuildSessionWhenIdle()
                    let soundEnabled = UserDefaults.standard.object(forKey: "soundFeedbackEnabled") == nil || UserDefaults.standard.bool(forKey: "soundFeedbackEnabled")
                    if soundEnabled { NSSound(named: "Glass")?.play() }
                }
            }
        }
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSButton) {
        do {
            if sender.state == .on {
                try SMAppService.mainApp.register()
                setStatus("Launch at login enabled")
            } else {
                try SMAppService.mainApp.unregister()
                setStatus("Launch at login disabled")
            }
        } catch {
            setStatus("Could not update launch at login: \(error.localizedDescription)")
            sender.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        }
    }

    @objc private func toggleCompatibilityTyping(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: Self.animatedTypingKey)
        setStatus(sender.state == .on ? "Animated typing enabled" : "Instant typing enabled")
        rebuildSessionWhenIdle()
    }

    @objc private func checkForUpdates() {
        Task { await updater.check(userInitiated: true) }
    }

    @objc private func toggleUpdateChecks(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: UpdateChecker.enabledKey)
    }

    private var isFailedState: Bool {
        if case .failed = previousState { return true }
        return false
    }

    @objc private func toggleSoundFeedback(_ sender: NSButton) {
        let enabled = sender.state == .on
        UserDefaults.standard.set(enabled, forKey: "soundFeedbackEnabled")
        setStatus(enabled ? "Sound cues enabled" : "Sound cues disabled")
    }

    @objc private func modeChanged() {
        let tier = TextTier.allCases[modePicker.indexOfSelectedItem]
        UserDefaults.standard.set(tier.rawValue, forKey: Self.textTierKey)
        updateModeUI()
        Task { @MainActor in
            await self.configureSession(locale: self.currentConfiguredLocale ?? Locale.current)
            self.setStatus("\(tier.displayName) mode selected")
        }
    }

    private func configureSession(locale: Locale = Locale.current) async {
        let tier = resolvedTextTier()
        let mode = tier.polishingMode
        let vocabulary = storedVocabulary()
        let recognizer = AppleSpeechAnalyzerRecognizer(
            locale: locale,
            streamsVolatileWords: mode == .verbatim,
            contextualStrings: vocabulary.contextualStrings
        )
        let engine = TypingEngine(
            interCharacterDelay: 0.005, newlineBehavior: .paste, smartLeadingSpace: true,
            // Letter by letter shows text being typed and works in every app;
            // instant mode sends up to 20 characters per key event.
            charactersPerEvent: Self.animatedTyping ? 1 : 20
        )
        let nativePolisher = NativeSwiftTranscriptPolisher(
            locale: locale, replacements: vocabulary.replacements, vocabulary: vocabulary.words)
        // AI only when actually chosen AND currently available; otherwise this
        // dictation just runs Polished, silently and without the user doing
        // anything — the whole reason a fallback tier exists.
        let useAI = tier == .ai && Self.appleIntelligenceAvailability(for: locale) == .available
        let polisher: any TranscriptPolisher = useAI
            ? AppleIntelligenceTranscriptPolisher(native: nativePolisher, locale: locale)
            : nativePolisher
        let session = VoiceTypingSession(
            audioCapture: AudioCapture(), recognizer: recognizer, typingEngine: engine,
            polisher: polisher, polishingMode: mode,
            // AI mode listens, then types everything at once on release.
            typesOnFinish: useAI,
            vocabularyCorrector: VocabularyCorrector(words: vocabulary.words, locale: locale)
        )
        self.recognizer = recognizer
        self.session = session
        self.currentConfiguredLocale = locale
        self.needsSessionRebuild = false
        updateModeUI()
        await session.setStateChangeHandler { [weak self] state in
            Task { @MainActor in self?.render(state) }
        }
        await session.setWarningHandler { [weak self] message in
            Task { @MainActor in self?.setStatus(message) }
        }
    }

    private func updatePolisherStatus() {
        guard polisherStatus != nil else { return }
        let tier = resolvedTextTier()
        guard tier == .ai else {
            polisherStatus.stringValue = "Polished mode is built in. Cleanup runs on your Mac in under a millisecond, with no AI model and no network."
            return
        }
        switch Self.appleIntelligenceAvailability() {
        case .available:
            polisherStatus.stringValue = "AI mode is on. Apple Intelligence rewrites each dictation on your Mac when you release the shortcut — entirely on-device, no network, no third-party model."
        case .deviceNotEligible:
            polisherStatus.stringValue = "Apple Intelligence isn't available on this Mac, so AI mode is running as Polished for now."
        case .notEnabled:
            polisherStatus.stringValue = "Apple Intelligence is off, so AI mode is running as Polished until you turn it on."
        case .modelNotReady:
            polisherStatus.stringValue = "Apple Intelligence's on-device model is still downloading, so AI mode is running as Polished until it's ready."
        case .unsupportedLanguage:
            polisherStatus.stringValue = "Apple Intelligence doesn't support this language yet, so AI mode is running as Polished for now."
        }
    }

    private func updateModeUI() {
        guard modePicker != nil else { return }
        let tier = resolvedTextTier()
        switch tier {
        case .basic:
            modeSummary?.stringValue = "Selected: Basic · sends recognized words directly with minimal changes."
            modeExplanation.stringValue = "Types recognized words live, as you speak, with no changes."
        case .polished:
            modeSummary?.stringValue = "Selected: Polished · removes fillers, fixes capitalization, and follows spoken commands."
            modeExplanation.stringValue = "Removes fillers (um, uh), collapses stutters (\"the the\"), adds missing apostrophes, and capitalizes sentences. Say \"new line\", \"new paragraph\", \"bullet point\", \"comma\", \"question mark\", or end with \"period\". Say \"scratch that\" to remove the last sentence. In Terminal, only fillers are removed. Text is typed one sentence at a time."
        case .ai:
            modeSummary?.stringValue = "Selected: AI · listens, then types a clean, corrected version when you release the shortcut."
            modeExplanation.stringValue = "Nothing is typed while you speak. When you release the shortcut, Apple Intelligence rewrites the whole dictation on this Mac and types it at once: grammar fixed, and corrections like \"at 4, sorry, 3 PM\" resolved. Everything Polished does still works."
        }
        polisherSection.isHidden = tier == .basic
        polisherSection.setAccessibilityElement(true)
        polisherSection.setAccessibilityLabel("\(tier.displayName) mode cleanup settings")
        updatePolisherStatus()
        updateAppleIntelligenceCTA(for: tier)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func playSoundFeedback(for state: VoiceTypingState) {
        guard Self.soundFeedbackEnabled else { return }

        switch (previousState, state) {
        case (.idle, .listening), (.starting, .listening):
            NSSound(named: "Tink")?.play()
        case (.listening, .stopping), (.listening, .idle), (.listening, .failed):
            NSSound(named: "Pop")?.play()
        default:
            break
        }
    }

    private func render(_ state: VoiceTypingState) {
        playSoundFeedback(for: state)
        previousState = state

        switch state {
        case .idle:
            if needsSessionRebuild {
                needsSessionRebuild = false
                Task { @MainActor in await self.configureSession(locale: self.currentConfiguredLocale ?? Locale.current) }
            }
            setStatus("Idle")
            statusSymbol.contentTintColor = .tertiaryLabelColor
            startButton?.title = "Start Dictation"
            startButton?.isEnabled = true
            toggleMenuItem?.title = "Start Dictation (\(shortcutDisplay))"
            modePicker?.isEnabled = true
        case .starting:
            setStatus("Starting dictation…")
            statusSymbol.contentTintColor = .controlAccentColor
            startButton?.title = "Starting…"
            startButton?.isEnabled = false
            toggleMenuItem?.title = "Starting…"
            modePicker?.isEnabled = false
        case .listening:
            setStatus("Listening · \(shortcutDisplay) to stop")
            statusSymbol.contentTintColor = .systemRed
            startButton?.title = "Stop Dictation"
            startButton?.isEnabled = true
            toggleMenuItem?.title = "Stop Dictation (\(shortcutDisplay))"
            modePicker?.isEnabled = false
        case .stopping:
            setStatus("Finishing dictation…")
            statusSymbol.contentTintColor = .controlAccentColor
            startButton?.title = "Finishing…"
            startButton?.isEnabled = false
            toggleMenuItem?.title = "Finishing…"
            modePicker?.isEnabled = false
        case .failed(let message):
            setStatus("Dictation failed: \(message)")
            statusSymbol.contentTintColor = .systemOrange
            startButton?.title = "Try Again"
            startButton?.isEnabled = true
            toggleMenuItem?.title = "Try Dictation Again"
            modePicker?.isEnabled = true
        }
    }

    private func setStatus(_ text: String) {
        statusLine?.title = text
        windowStatus?.stringValue = text
        let normalized = text.lowercased()
        let statusTitle: String
        if normalized.contains("listen") { statusTitle = "Listening" }
        else if normalized.contains("start") { statusTitle = "Starting" }
        else if normalized.contains("finish") || normalized.contains("stopp") { statusTitle = "Finishing" }
        else if normalized.contains("fail") || normalized.contains("denied") || normalized.contains("unavailable") || normalized.contains("enable macvoice") || normalized.contains("could not") { statusTitle = "Attention" }
        else { statusTitle = "Ready" }
        updateMenuBarItem(statusTitle: statusTitle, detail: text)
        statusSymbol?.contentTintColor = statusTitle == "Attention" ? .systemOrange : (statusTitle == "Listening" ? .systemRed : .tertiaryLabelColor)
        statusItem?.button?.setAccessibilityLabel("MacVoice, \(statusTitle)")
        statusLine?.setAccessibilityLabel("MacVoice status: \(text)")
    }

    // MARK: Menu bar indicator

    private static func menuSymbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    private func updateMenuBarItem(statusTitle: String, detail: String) {
        guard let button = statusItem?.button else { return }
        button.toolTip = "MacVoice · \(detail)"
        toggleMenuItem?.image = Self.menuSymbol(statusTitle == "Listening" ? "stop.circle" : "mic")
        if statusTitle == "Listening" {
            if listeningStartedAt == nil { startListeningIndicator() }
            return
        }
        stopListeningIndicator()
        let state: MenuBarIcon.State
        switch statusTitle {
        case "Attention": state = .attention
        case "Starting", "Finishing": state = .busy
        default: state = .idle
        }
        button.image = MenuBarIcon.image(for: state)
        button.title = ""
    }

    private func startListeningIndicator() {
        listeningStartedAt = Date()
        menuBarPulseDimmed = false
        renderListeningIndicator()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self, self.listeningStartedAt != nil else { timer.invalidate(); return }
                self.menuBarPulseDimmed.toggle()
                self.renderListeningIndicator()
            }
        }
        // .common keeps the pulse running while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
        menuBarPulseTimer = timer
    }

    private func stopListeningIndicator() {
        menuBarPulseTimer?.invalidate()
        menuBarPulseTimer = nil
        listeningStartedAt = nil
    }

    private func renderListeningIndicator() {
        guard let button = statusItem?.button, let start = listeningStartedAt else { return }
        let seconds = Int(Date().timeIntervalSince(start))
        button.image = MenuBarIcon.image(for: .listening(dimmed: menuBarPulseDimmed))
        button.title = String(format: " %d:%02d", seconds / 60, seconds % 60)
    }
}
