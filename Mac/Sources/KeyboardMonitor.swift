import Cocoa
import Combine

/// Passive global keyboard listener (CGEventTap in `.listenOnly` mode, so it
/// never delays typing). Publishes recent key events for the Key Log view.
final class KeyboardMonitor: ObservableObject {
    @Published var events: [KeyEvent] = []
    @Published var trusted: Bool = AXIsProcessTrusted()
    @Published var lastError: String?

    /// The contiguous run of text the user is currently typing — the exact
    /// characters the OS produced (e.g. "קסןא getz"), INCLUDING the spaces
    /// between words, so the layout-fix hotkey can convert a whole multi-word
    /// phrase and knows precisely how many characters to delete. Resets on hard
    /// boundaries (Enter/Tab/Esc/arrows), not on Space. Independent of any AX
    /// value, which is why it works in Terminal/consoles.
    private(set) var currentPhrase = "" {
        didSet { if currentPhrase.isEmpty { fixedTokens.removeAll() } }
    }

    /// Indices (space-separated tokens of `currentPhrase`) of words auto-fix already
    /// converted, so the hotkey finishes the rest of the run without undoing them.
    private(set) var fixedTokens = Set<Int>()

    /// Auto-fix replaced `old` with `new` in the field: mirror that in the buffer (instead
    /// of wiping it) and remember those words are done.
    func noteFixed(old: String, new: String) {
        guard let r = currentPhrase.range(of: old, options: .backwards) else { currentPhrase = ""; return }
        let startIdx = currentPhrase[..<r.lowerBound].components(separatedBy: " ").count - 1
        currentPhrase.replaceSubrange(r, with: new)
        for i in 0..<new.components(separatedBy: " ").count { fixedTokens.insert(startIdx + i) }
        let snap = currentPhrase
        DispatchQueue.main.async { self.bufferSnapshot = snap }
    }

    /// Main-thread mirror of `currentPhrase` for the debug Key Log, so the user can
    /// watch the buffer the fix hotkey will convert — the fastest way to spot a
    /// stale "cache" carrying over into a new field/tab. Updated via the main queue.
    @Published private(set) var bufferSnapshot = ""

    /// Call after a fix so the buffer reflects what's now in the field.
    func resetWord(to value: String = "") {
        currentPhrase = value
        fixedTokens.removeAll()
        DispatchQueue.main.async { self.bufferSnapshot = value }
    }

    /// Debug action (Key Log "Clear"): wipe the visible event list AND the typed
    /// buffer/cache, so the user can reset state and re-observe from a clean slate.
    func clearLog() {
        currentPhrase = ""
        events.removeAll()
        bufferSnapshot = ""
    }

    /// Fired (on the tap thread) when a word boundary (space/tab) is typed,
    /// carrying the word just completed — drives Auto-fix mode.
    var onWordCompleted: ((String) -> Void)?

    /// The trailing word of the current phrase (text after the last space).
    private func lastWord() -> String {
        String(currentPhrase.reversed().prefix { !$0.isWhitespace }.reversed())
    }

    /// Blind mode: while true (set by PrivacyMonitor when a password field is
    /// focused), the tap records nothing — no word buffer, no key log. Published
    /// so the Key Log can show a "not listening on a secure field" banner.
    @Published var paused = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retryTimer: Timer?

    private static let maxEvents = 200

    /// Monotonic timestamp (systemUptime) of the last recordable key-down, used by
    /// the idle reset in `updateWordBuffer`.
    private var lastKeyDownTime: TimeInterval = 0
    /// Typing gap after which the buffer starts fresh (a new typing context).
    private static let idleResetSeconds: TimeInterval = 2.0

    func start() {
        if eventTap != nil { return }
        trusted = AXIsProcessTrusted()
        guard trusted else {
            scheduleRetry()
            return
        }
        createTap()
    }

    func requestAccess() {
        let opts = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(opts)
        if trusted { start() }
    }

    // MARK: - Tap

    private func scheduleRetry() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if AXIsProcessTrusted() {
                self.trusted = true
                self.retryTimer?.invalidate()
                self.retryTimer = nil
                self.createTap()
            }
        }
    }

    private func createTap() {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            // Mouse clicks reset the typed buffer (the caret/field just moved).
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,           // passive — never gates input delivery
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                if let refcon = refcon {
                    let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(refcon).takeUnretainedValue()
                    monitor.handle(event: event, type: type)
                }
                return nil // ignored for listen-only taps
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            lastError = "Failed to create keyboard tap. Grant Accessibility access."
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        lastError = nil
    }

    private func handle(event: CGEvent, type: CGEventType) {
        // Blind mode: a password field is focused — record nothing at all.
        if paused { return }
        // Ignore Kright's own synthetic keystrokes (the Terminal/iTerm replacer).
        if event.getIntegerValueField(.eventSourceUserData) == KeystrokeReplacer.marker { return }

        // A mouse click moves the caret or changes the focused field — the current
        // run of typing is over. Reset so a later fix can't replay it into the new
        // spot. (Not logged as a key event.)
        if type == .leftMouseDown || type == .rightMouseDown {
            resetWord()
            return
        }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        if type == .keyDown { updateWordBuffer(event: event, keyCode: keyCode, flags: flags) }

        let isDown: Bool
        switch type {
        case .keyDown: isDown = true
        case .keyUp: isDown = false
        case .flagsChanged: isDown = modifierIsDown(keyCode: keyCode, flags: flags)
        default: return
        }

        let ev = KeyEvent(
            keyCode: keyCode,
            isDown: isDown,
            shift: flags.contains(.maskShift),
            ctrl: flags.contains(.maskControl),
            alt: flags.contains(.maskAlternate),
            meta: flags.contains(.maskCommand),
            timestamp: Date())

        let phraseSnapshot = currentPhrase   // captured on the tap thread
        DispatchQueue.main.async {
            self.events.insert(ev, at: 0)
            if self.events.count > Self.maxEvents { self.events.removeLast() }
            self.bufferSnapshot = phraseSnapshot
        }
    }

    /// Maintains `currentPhrase` from real keystrokes.
    private func updateWordBuffer(event: CGEvent, keyCode: Int, flags: CGEventFlags) {
        // The fix hotkey itself is never typing — and with a hotkey like ⌥K or F5 it
        // would otherwise be appended to the buffer or trip the idle reset.
        if HotkeyManager.shared.isHotkeyKeyDown(keyCode: keyCode, flags: flags) { return }

        // Shortcuts (incl. our ⌃⌥K hotkey) aren't typing — don't record them. We do
        // NOT clear on ⌘ (that wiped the buffer on ⌘⇧-screenshots, ⌘C, ⌘Tab, …).
        if flags.contains(.maskCommand) || flags.contains(.maskControl) { return }

        // Idle reset: a long gap with no typing means the user moved on to a new
        // context we can't otherwise see — notably opening a new Safari tab (⌘T) and
        // then typing, where the address bar is a single shared element so no focus
        // change fires. Start the buffer fresh instead of appending to stale text.
        // Monotonic clock, so wall-clock/timezone changes can't affect it. The fix
        // hotkey (⌃⌥K) is Control-modified and returns above, so pausing to think and
        // then firing the hotkey never trips this — only resuming *typing* does.
        let now = ProcessInfo.processInfo.systemUptime
        if !currentPhrase.isEmpty, now - lastKeyDownTime > Self.idleResetSeconds {
            currentPhrase = ""
        }
        lastKeyDownTime = now

        switch keyCode {
        case 51:                                   // delete/backspace
            if !currentPhrase.isEmpty { currentPhrase.removeLast() }
            return
        case 49:                                   // space — word boundary; keep it so words stay joined
            let done = lastWord()
            appendSpace()
            if !done.isEmpty { onWordCompleted?(done) }
            return
        case 48:                                   // tab — word boundary, then reset
            let done = lastWord()
            currentPhrase = ""
            if !done.isEmpty { onWordCompleted?(done) }
            return
        case 36, 76, 53,                           // return, enter, esc
             123, 124, 125, 126,                   // arrows (cursor moved)
             115, 119, 116, 121:                   // home/end/page up/down
            currentPhrase = ""
            return
        default:
            break
        }

        // Translate the keycode with OUR OWN cached layout map. Crucially we do
        // NOT call keyboardGetUnicodeString on the live event — doing that inside
        // a tap corrupts the OS translation state and makes the user's actual
        // typed characters come out wrong (garbage/<ffff>).
        let sourceID = KeyboardLanguage.currentSourceID()
        guard let ch = KeyboardLayoutMap.forwardMap(sourceID)[UInt16(keyCode)],
              var c = ch.first else { return }
        // Letters keep their case: Shift XOR Caps Lock selects the upper-case layer.
        // Without this "Ghbdtn" was buffered as "ghbdtn", never matched the field's
        // text, and capitalised words were silently skipped (or beeped on the hotkey).
        if c.isLetter, flags.contains(.maskShift) != flags.contains(.maskAlphaShift),
           let sc = KeyboardLayoutMap.shiftedForwardMap(sourceID)[UInt16(keyCode)]?.first,
           sc.isLetter { c = sc }
        if c.isWhitespace { appendSpace() }
        else if c.isLetter { currentPhrase += String(c) }  // letters build up the phrase
        else if isLayoutDependentKey(keyCode: keyCode, current: c) {
            // The key prints punctuation here but a DIFFERENT character in the other
            // layout, so it's part of a token the layout-fix converts — e.g. typing
            // "/deep" in Hebrew yields ".גקקפ" ("/" key → "."), and "ac," → "שבת"
            // (Hebrew "," is ת). Keep it. Genuine layout-independent punctuation
            // (digits, "-", "=") is the same in both layouts and ends the word.
            currentPhrase += String(c)
        } else if flags.contains(.maskShift), !currentPhrase.isEmpty {
            // Shift was held (e.g. !, @, #) and we're mid-phrase. The shifted
            // character is layout-independent so it doesn't NEED converting, but
            // we must include it so replaceLastWord has the correct deletion count
            // and the conversion can pass it through unchanged. Look up the actual
            // shifted character from the pre-computed shifted layout map.
            let shifted = KeyboardLayoutMap.shiftedForwardMap(sourceID)
            if let sc = shifted[UInt16(keyCode)]?.first, !sc.isWhitespace {
                currentPhrase += String(sc)
            }
            // If lookup fails the buffer stays as-is (don't reset mid-phrase).
        } else {
            currentPhrase = ""
        }
    }

    /// Whether `keyCode` produces a different character in the English or the
    /// non-English layout than it does now — i.e. it's a remapped, convertible key
    /// (a letter, or punctuation like "/" ↔ "." that a layout mistake swaps).
    private func isLayoutDependentKey(keyCode: Int, current c: Character) -> Bool {
        for id in [KeyboardLanguage.firstEnglish()?.id, KeyboardLanguage.firstNonEnglish()?.id] {
            if let id, let other = KeyboardLayoutMap.forwardMap(id)[UInt16(keyCode)]?.first, other != c {
                return true
            }
        }
        return false
    }

    /// Append a single space between words, never leading or doubled — keeps the
    /// phrase a clean run of "word word word".
    private func appendSpace() {
        if !currentPhrase.isEmpty, currentPhrase.last != " " { currentPhrase += " " }
    }

    private func modifierIsDown(keyCode: Int, flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 56, 60: return flags.contains(.maskShift)
        case 55, 54: return flags.contains(.maskCommand)
        case 58, 61: return flags.contains(.maskAlternate)
        case 59, 62: return flags.contains(.maskControl)
        case 57:     return flags.contains(.maskAlphaShift)
        case 63:     return flags.contains(.maskSecondaryFn)
        default:     return false
        }
    }
}
