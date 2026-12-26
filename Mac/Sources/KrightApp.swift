import SwiftUI
import AppKit
import Combine
import Sparkle

/// Shared routing state so the right-click "Settings" item can switch the panel
/// to the Settings tab.
final class PanelState: ObservableObject {
    @Published var tab: AppTab = .settings
}

/// Always-on watcher that flips Kright into "blind mode" while a password (secure)
/// field is focused: the menu-bar icon becomes a slashed eye and keystroke
/// capture is paused, so it's visibly clear Kright isn't reading the password.
final class PrivacyMonitor {
    private(set) var sensitive = false

    /// Called on the main thread whenever `sensitive` flips.
    var onChange: ((Bool) -> Void)?

    /// Called on the main thread when focus moves to a different field or app —
    /// the cue to clear the typed-keystroke buffer so a fix can't replay text
    /// from the field the user just left.
    var onFocusChange: (() -> Void)?

    private var timer: Timer?
    private let ownPid = getpid()
    private var lastFocusSignature = ""

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func tick() {
        guard AXIsProcessTrusted() else { return }
        let field = AXInspector.focusedFieldLight(ignoring: ownPid)

        // Focus moved to a different field/app → reset the typed buffer. A nil
        // field means focus is on Kright's own panel (or nothing): leave the
        // signature untouched so returning to the same field is not a "change".
        if let field {
            let sig = field.focusSignature
            if sig != lastFocusSignature {
                lastFocusSignature = sig
                onFocusChange?()
            }
        }

        // A focused secure field reports the "Password" guess (AXSecureTextField).
        let s = field?.guess.label == "Password"
        if s != sensitive {
            sensitive = s
            onChange?(s)
        }
    }
}

/// Owns the status-bar item, the floating panel, and the long-lived managers.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let keyboard = KeyboardMonitor()
    static let inspector = FieldInspector()
    static let panel = PanelState()
    static let enforcer = FocusLanguageEnforcer()
    static let privacy = PrivacyMonitor()
    static let appRuleStore = AppLanguageRuleStore()
    static let appEnforcer = AppLanguageEnforcer(store: appRuleStore)
    static let contactRuleStore = ContactLanguageRuleStore()
    static let contactEnforcer = ContactLanguageEnforcer(store: contactRuleStore)

    /// Master on/off switch (right-click menu). While disabled, the fix hotkey is
    /// inert and the auto-language enforcer is paused — handy for A/B demos.
    static var isDisabled = UserDefaults.standard.bool(forKey: "kright_disabled")

    private var statusItem: NSStatusItem!
    private var settingsPopover: NSPopover?
    private var settingsWindow: NSWindow?

    /// Whether the menu-bar icon is shown (Settings → "Show icon in menu bar").
    static var menuBarIconVisible: Bool {
        UserDefaults.standard.object(forKey: "show_menu_bar_icon") as? Bool ?? true
    }
    private var onboardingWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    /// Sparkle auto-updater. Created in `applicationDidFinishLaunching` (after the
    /// XCTest guard) with `startingUpdater: true` so it does scheduled background
    /// checks (feed URL + public key live in Info.plist); the "Check for Updates…"
    /// menu item triggers a manual, user-initiated check.
    private var updaterController: SPUStandardUpdaterController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Under unit tests the app is only a host for pure-logic tests — don't
        // start the event tap, timers, status item, or onboarding.
        if NSClassFromString("XCTestCase") != nil { return }

        // Start Sparkle's updater (scheduled background update checks).
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

        Self.keyboard.start()
        if !Self.isDisabled {
            Self.enforcer.startIfEnabled()
            Self.appEnforcer.startIfEnabled()
            Self.contactEnforcer.startIfEnabled()
        }
        HotkeyManager.shared.onTrigger = { Self.fixFocusedLayout() }
        // Auto-fix mode: when a word boundary is typed, convert it if it's
        // wrong-layout (gated by the detector). Off unless enabled in Settings.
        Self.keyboard.onWordCompleted = { word in
            DispatchQueue.main.async { Self.autoFixWord(word) }
        }
        // Pay the one-time costs now, not on the first word the user fixes: the layout
        // maps (~0.4 s), the English bigram model (~0.8 s, off-thread) and the spell
        // checker. Main thread, because the layout/language caches aren't thread-safe.
        DispatchQueue.main.async {
            _ = GibberishDetector.shared
            _ = LayoutConverter.suggest("ghbdtn")
            _ = WordValidator.isValid("hello", lang: "en")
            _ = WordValidator.isValid("привет", lang: "ru")
        }
        setupStatusItem()
        // Apply the "Show icon in menu bar" setting live, whichever view flipped it.
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applyMenuBarIconVisibility(userInitiated: true) }

        // Blind mode: pause capture and show a slashed-eye icon on password fields.
        Self.privacy.onChange = { [weak self] sensitive in
            Self.keyboard.paused = sensitive
            if sensitive { Self.keyboard.resetWord() }
            self?.refreshStatusIcon()
        }
        // Clear the typed buffer whenever focus moves to a different field/app, so
        // the next fix can't replay characters typed in the field the user left.
        Self.privacy.onFocusChange = { Self.keyboard.resetWord() }
        Self.privacy.start()

        // First run: until Accessibility is granted, show an onboarding panel
        // that explains why and opens the settings pane in one click.
        showOnboardingIfNeeded()
    }

    /// Shows the first-run Accessibility panel when not yet trusted, and closes
    /// it automatically once the user grants access.
    private func showOnboardingIfNeeded() {
        guard !Self.keyboard.trusted else { return }

        let hosting = NSHostingView(rootView: OnboardingView(onGrant: {
            // The system prompt registers the app AND has its own "Open System
            // Settings" button — so we show only this (don't also open the pane,
            // which produced two overlapping windows).
            Self.keyboard.requestAccess()
        }))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 380),
                           styleMask: [.titled, .closable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        // Normal level (not floating) so it tucks behind System Settings when the
        // user opens the Accessibility list — it still auto-closes once granted.
        win.level = .normal
        win.contentView = hosting
        win.center()
        onboardingWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)

        // Auto-dismiss the moment access is granted.
        Self.keyboard.$trusted
            .receive(on: RunLoop.main)
            .sink { [weak self] trusted in
                if trusted { self?.onboardingWindow?.close(); self?.onboardingWindow = nil }
            }
            .store(in: &cancellables)
    }

    /// Convert the focused field's just-typed phrase from the wrong layout and
    /// replace it in place — triggered by the global hotkey, no panel needed.
    /// Handles a whole multi-word run ("nrhu dktexh"), not only the last word.
    static func fixFocusedLayout() {
        // Master switch off → do nothing (for recording the before/after).
        if isDisabled { NSSound.beep(); return }
        // Blind mode: never read or touch a password field.
        if privacy.sensitive { NSSound.beep(); return }

        // Single-token fields (email / URL / username): the keystroke buffer
        // breaks on '@' and '.', so it can't represent the whole value — that's
        // why an email only converted the part after '@'. Convert the field's
        // actual value instead. The layout map round-trips the real characters,
        // so '@' and '.' stay correct. Skipped for fields with spaces (handled by
        // the phrase path below) and long buffers (suggestPhrase caps length).
        if let (element, value) = AXInspector.focusedValue() {
            let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty, !token.contains(where: { $0.isWhitespace }),
               let s = LayoutConverter.suggestPhrase(token), s.isMeaningful,
               AXInspector.replace(token, with: s.converted, in: value, on: element) {
                keyboard.resetWord(to: s.converted)
                switchKeyboard(to: s)
                return
            }
        }

        // Use the exact characters the user just typed (tracked by the keyboard
        // monitor), NOT the field's AX value — terminals expose their whole
        // buffer as the value, which made us delete far too much.
        let typed = keyboard.currentPhrase
        guard let s = LayoutConverter.suggestRun(typed, fixedTokens: keyboard.fixedTokens), s.isMeaningful else {
            NSSound.beep()
            return
        }

        if let (element, value) = AXInspector.focusedValue() {
            if value.contains(typed) {
                // Buffer matches the field — swap just that run inside the value,
                // keeping the caret where it was (no jump to the field's start).
                if AXInspector.replace(typed, with: s.converted, in: value, on: element) {
                    keyboard.resetWord(to: s.converted)
                    switchKeyboard(to: s)
                    return
                }
                // Editable field that rejects AX writes (rare) → keystroke path below.
            } else if !value.isEmpty {
                // The field holds text that does NOT contain our typed buffer, so the
                // buffer is stale: focus moved to another field/app/tab without a key
                // event we could see — e.g. a new Safari tab, which reuses the single
                // address-bar element, so no focus-change fires. Blind-deleting here
                // would corrupt this field (the "old conversion bleeds into the new
                // tab" bug). Resync the buffer to what's actually in the field and
                // bail; pressing the hotkey again converts the field cleanly.
                keyboard.resetWord(to: value)
                NSSound.beep()
                return
            }
            // value is empty → a read-only field exposing no AX value (terminal /
            // console): fall through to the keystroke replacer, the only way in.
        }

        // Read-only AX (Terminal / iTerm / consoles) → simulate keystrokes.
        // We know the exact length to delete from the typed buffer.
        let deleteCount = typed.count
        let replacement = s.converted
        DispatchQueue.global(qos: .userInitiated).async {
            KeystrokeReplacer.replaceLastWord(originalLength: deleteCount, replacement: replacement)
        }
        keyboard.resetWord(to: s.converted)
        switchKeyboard(to: s)
    }

    /// After a fix, switch the keyboard to the corrected text's language so the
    /// user keeps typing in the right layout instead of producing more gibberish.
    private static func switchKeyboard(to s: LayoutSuggestion) {
        guard let id = s.toLayoutID else { return }
        KeyboardLanguage.select(id: id)
    }

    /// Auto-fix mode: a word boundary (space/tab) was just typed. If `word` looks
    /// like wrong-layout gibberish (the on-device bigram detector confirms the
    /// typed form isn't a real word in its script but the converted form is a real
    /// word in the other), convert it in place — the trailing space stays — and
    /// switch the keyboard so the next word is typed correctly. Opt-in, off by
    /// default. The hotkey path is unchanged.
    static func autoFixWord(_ word: String) {
        guard UserDefaults.standard.bool(forKey: "auto_fix") else { return }
        // ≥3 letters (the converter's own minimum). Short real words like "еще"
        // or "был" are vetoed by the spell checker inside the detector.
        guard !isDisabled, !privacy.sensitive,
              word.filter({ $0.isLetter }).count >= 3 else { return }
        guard let s = LayoutConverter.suggest(word), s.isMeaningful else { return }
        guard GibberishDetector.shared.looksWrongLayout(
                typed: word, converted: s.converted, fromLang: s.fromLang, toLang: s.toLang).wrong
        else { return }

        // The run was typed on one wrong layout, so short words before this one ("d" in
        // "d j,jb[ …") were mistyped too — but auto-fix can't judge a 1–3 letter word on
        // its own. Take them along when each is not a word as typed and is one converted.
        let (oldRun, newRun) = retroactiveRun(before: word, converted: s)

        // Editable field: swap the just-typed word in the value, keeping the space.
        // The app may not have inserted that space yet (we run on the key-down, and
        // Chromium/Electron apply input late); writing before it lands would
        // overwrite it. So wait briefly for "word␠" to appear in the value.
        if let (element, value) = AXInspector.focusedValue(), !value.isEmpty {
            applyAutoFix(old: oldRun, new: newRun, s: s, element: element, value: value, attempt: 0)
            return
        }
        keystrokeAutoFix(old: oldRun, new: newRun, s: s)
    }

    /// Earlier short Latin(-or-other) words of the current typed run that belong to the
    /// same mistake. Returns the text to replace and its replacement (just `word` and
    /// its conversion when there is nothing to take along).
    private static func retroactiveRun(before word: String, converted s: LayoutSuggestion) -> (String, String) {
        let phrase = keyboard.currentPhrase
        guard let r = phrase.range(of: word + " ", options: .backwards) else { return (word, s.converted) }
        let before = phrase[..<r.lowerBound].split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let typedIsLatin = word.contains { LayoutConverter.isLatin($0) }
        var take: [(typed: String, conv: String)] = []
        for tok in before.reversed().prefix(3) {
            let letters = tok.filter { $0.isLetter }
            guard !letters.isEmpty, letters.count <= 3,
                  letters.allSatisfy({ LayoutConverter.isLatin($0) == typedIsLatin }),
                  let t = LayoutConverter.suggestToken(tok), t.isMeaningful
            else { break }
            let langs = [s.toLang] + GibberishDetector.siblingLanguages(of: s.toLang)
            let isReal: Bool
            if letters.count == 1 {
                // The spell checker calls every single letter a word, so judge by the few
                // real one-letter Russian words ("в", "к", "с", "и", "о", "у", "я", "а")
                // and never touch English "a"/"I".
                isReal = langs.contains { $0.hasPrefix("ru") || $0.hasPrefix("uk") }
                    && "авикосуя".contains(t.converted.lowercased().filter { $0.isLetter })
                    && !["a", "i"].contains(letters.lowercased())
            } else {
                isReal = WordValidator.isValid(tok, lang: s.fromLang) != true
                    && langs.contains { WordValidator.isValid(t.converted, lang: $0) == true }
            }
            guard isReal else { break }         // stop at the first word that isn't clearly part of it
            take.insert((tok, t.converted), at: 0)
        }
        guard !take.isEmpty else { return (word, s.converted) }
        let old = (take.map { $0.typed } + [word]).joined(separator: " ")
        let new = (take.map { $0.conv } + [s.converted]).joined(separator: " ")
        return (old, new)
    }

    /// Read-only field (terminal/console), or one that rejected the AX write: delete
    /// the word + its trailing space and retype the conversion, then switch layout.
    private static func keystrokeAutoFix(old: String, new: String, s: LayoutSuggestion) {
        let replacement = new + " "
        let deleteCount = old.count + 1
        DispatchQueue.global(qos: .userInitiated).async {
            KeystrokeReplacer.replaceLastWord(originalLength: deleteCount, replacement: replacement)
        }
        keyboard.noteFixed(old: old, new: new); switchKeyboard(to: s)
    }

    private static let autoFixMaxAttempts = 20          // × 6 ms ≈ 120 ms

    /// Polls (without blocking the main run loop or the event tap) until the space the
    /// user just typed shows up after `word`, then replaces the word. If it never does,
    /// appends the space ourselves so the field ends up as if nothing went wrong.
    private static func applyAutoFix(old: String, new: String, s: LayoutSuggestion, element: AXUIElement,
                                     value: String, attempt: Int) {
        if !AXInspector.spaceFollows(word: old, in: value), attempt < autoFixMaxAttempts {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(6)) {
                // Re-read; if focus moved to another field meanwhile, give up quietly.
                guard let (el, v) = AXInspector.focusedValue(), CFEqual(el, element) else {
                    keyboard.resetWord(); return
                }
                applyAutoFix(old: old, new: new, s: s, element: el, value: v, attempt: attempt + 1)
            }
            return
        }
        guard value.contains(old) else {
            // The word isn't in the field → the buffer is stale (focus moved
            // unseen). Don't blind-delete into an unrelated field; just resync.
            keyboard.resetWord(); return
        }
        // The space never arrived and the word ends the field → add it for the user.
        let addSpace = !AXInspector.spaceFollows(word: old, in: value) && value.hasSuffix(old)
        let replacement = addSpace ? new + " " : new
        if AXInspector.replace(old, with: replacement, in: value, on: element) {
            keyboard.noteFixed(old: old, new: new); switchKeyboard(to: s)
        } else {
            keystrokeAutoFix(old: old, new: new, s: s)      // editable but rejects AX writes
        }
    }

    // MARK: - Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem.isVisible = Self.menuBarIconVisible
        lastAppliedIconVisible = Self.menuBarIconVisible
        refreshStatusIcon()
    }

    private var lastAppliedIconVisible = true

    /// Shows/hides the status item. Hiding it takes the Settings popover's anchor
    /// away, so move Settings into a regular window — that is also how the user
    /// gets back in (open Kright again from Spotlight/Applications → reopen).
    private func applyMenuBarIconVisibility(userInitiated: Bool) {
        let visible = Self.menuBarIconVisible
        guard visible != lastAppliedIconVisible, statusItem != nil else { return }
        lastAppliedIconVisible = visible
        statusItem.isVisible = visible
        if !visible, userInitiated {
            settingsPopover?.performClose(nil)
            DispatchQueue.main.async { [weak self] in self?.showSettingsWindow() }
        }
    }

    /// Launching Kright again while it runs (Spotlight, Finder, Dock) lands here —
    /// the way back to Settings when the menu-bar icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    /// Picks the menu-bar glyph from the current state: disabled (paused), blind
    /// mode (password field), or normal.
    private func refreshStatusIcon() {
        guard let button = statusItem?.button else { return }
        let name: String, tip: String
        if Self.isDisabled {
            name = "pause.circle"; tip = "Kright is disabled — click to enable"
        } else if Self.privacy.sensitive {
            name = "eye.slash"; tip = "Blind mode — Kright isn't reading this password field"
        } else {
            name = "keyboard"; tip = "Kright"
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: tip)
        image?.isTemplate = true
        button.image = image
        button.toolTip = tip
    }

    /// Either mouse button opens the menu; "Settings" then shows the panel.
    @objc private func handleClick() {
        showMenu()
    }

    private func showMenu() {
        let menu = NSMenu()
        let toggle = NSMenuItem(title: Self.isDisabled ? "Enable Kright" : "Disable Kright",
                                action: #selector(toggleActive), keyEquivalent: "")
        toggle.target = self
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        // Sparkle drives this item: target/action on the updater controller, which
        // also enables/disables it (e.g. greys out while a check is in progress).
        let updates = NSMenuItem(title: "Check for Updates…",
                                 action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                                 keyEquivalent: "")
        updates.target = updaterController
        let quit = NSMenuItem(title: "Quit Kright", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(toggle)
        menu.addItem(.separator())
        menu.addItem(settings)
        menu.addItem(updates)
        menu.addItem(.separator())
        menu.addItem(quit)

        // Temporarily attach the menu so the click pops it, then detach so a
        // later click still routes through handleClick.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func toggleActive() {
        Self.isDisabled.toggle()
        UserDefaults.standard.set(Self.isDisabled, forKey: "kright_disabled")
        if Self.isDisabled {
            Self.enforcer.stop()
            Self.appEnforcer.stop()
            Self.contactEnforcer.stop()
            Self.keyboard.resetWord()
        } else {
            Self.enforcer.startIfEnabled()
            Self.appEnforcer.startIfEnabled()
            Self.contactEnforcer.startIfEnabled()
        }
        refreshStatusIcon()
    }

    @objc private func openSettings() {
        Self.panel.tab = .settings
        if Self.menuBarIconVisible, statusItem?.button?.window != nil {
            showSettingsPopover()
        } else {
            showSettingsWindow()
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Settings popover

    /// Compact size for the Settings-only popover, and the larger size used when
    /// Debug mode adds the Key Log tab.
    private static let settingsSize = NSSize(width: 360, height: 670)
    private static let debugSize = NSSize(width: 460, height: 680)

    private func makeSettingsHost(size: NSSize) -> NSHostingController<some View> {
        let host = NSHostingController(
            rootView: ContentView()
                .environmentObject(Self.keyboard)
                .environmentObject(Self.inspector)
                .environmentObject(Self.panel)
                .environmentObject(Self.enforcer)
                .environmentObject(Self.appEnforcer)
                .environmentObject(Self.appRuleStore)
                .environmentObject(Self.contactEnforcer)
                .environmentObject(Self.contactRuleStore)
                .environmentObject(HotkeyManager.shared)
                .frame(width: size.width, height: size.height))
        host.preferredContentSize = size
        return host
    }

    /// Settings in an ordinary window — used when there is no menu-bar icon to
    /// anchor the popover to.
    private func showSettingsWindow() {
        let debug = UserDefaults.standard.bool(forKey: "debug_mode")
        let size = debug ? Self.debugSize : Self.settingsSize
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(contentViewController: makeSettingsHost(size: size))
        win.title = "Kright"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.center()
        settingsWindow = win
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self] _ in self?.settingsWindow = nil }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    /// Shows Settings as a popover anchored to the menu-bar icon (with an arrow
    /// pointing at it). It sticks to the menu and dismisses when you click away —
    /// not a draggable floating window.
    private func showSettingsPopover() {
        guard let button = statusItem.button else { return }
        let debug = UserDefaults.standard.bool(forKey: "debug_mode")
        let size = debug ? Self.debugSize : Self.settingsSize

        settingsPopover?.performClose(nil)
        let host = makeSettingsHost(size: size)

        let pop = NSPopover()
        pop.contentViewController = host
        pop.behavior = .transient        // dismiss on outside click
        pop.animates = true
        settingsPopover = pop

        NSApp.activate(ignoringOtherApps: true)
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
}

@main
struct KrightApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        // No visible scene — the UI lives in the status-item panel above.
        Settings { EmptyView() }
    }
}
