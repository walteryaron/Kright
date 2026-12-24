import Carbon
import AppKit
import Combine
import IOKit
import IOKit.hid

/// The global "fix layout" hotkey. Three shapes, routed by the stored values:
///  - modifiers + key (⌃⌥K): Carbon `RegisterEventHotKey` — the OS owns it and the
///    keypress never reaches the foreground app;
///  - a lone key with no modifiers (F-keys, Caps Lock): an active CGEventTap that
///    swallows just that key;
///  - a lone modifier (Right ⌘, Right ⌥…): the same tap, firing on a clean tap
///    (press + release with nothing pressed in between) and swallowing nothing.
/// The tap is installed only for the last two shapes and inspects one key code.
final class HotkeyManager: ObservableObject {
    static let shared = HotkeyManager()

    @Published private(set) var displayString = ""
    @Published var recording = false
    /// Last problem or hint from recording / registering, shown under the shortcut.
    @Published var status = ""
    @Published var statusIsError = false

    var onTrigger: (() -> Void)?

    private(set) var keyCode: UInt32
    private(set) var modifiers: UInt32      // Carbon modifier mask
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    // Event-tap shapes (lone key / lone modifier).
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var retryTimer: Timer?
    private var keyHeld = false             // we swallowed the key-down; swallow its key-up
    private var modifierPending = false     // lone modifier is down and nothing else was pressed
    private var lastCapsFire: TimeInterval = 0
    private var pendingLone: UInt16?        // recorder: modifier pressed, waiting for its release

    private init() {
        let d = UserDefaults.standard
        keyCode = UInt32(d.object(forKey: "hotkey_keycode") as? Int ?? kVK_ANSI_K)
        modifiers = UInt32(d.object(forKey: "hotkey_modifiers") as? Int ?? (controlKey | optionKey))
        installHandler()
        register()
        refreshDisplay()
    }

    // MARK: - Shape rules (pure — unit-tested)

    static let capsLockKeyCode: UInt32 = 57

    /// Left/right ⌘ ⇧ ⌥ ⌃ and Caps Lock arrive as flagsChanged, never keyDown.
    static func isModifierKeyCode(_ kc: UInt32) -> Bool {
        [54, 55, 56, 57, 58, 59, 60, 61, 62].contains(kc)
    }

    /// Keys nobody types text with, safe to use bare: F1–F20.
    static let functionKeyCodes: Set<UInt32> =
        [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]

    /// Whether the hotkey needs the event tap rather than Carbon.
    static func needsTap(keyCode: UInt32, modifiers: UInt32) -> Bool {
        modifiers == 0 || isModifierKeyCode(keyCode)
    }

    /// Which shortcuts the recorder accepts. With a modifier, any ordinary key.
    /// Without one, only F-keys, Caps Lock and a lone modifier — a bare "A" or Space
    /// would stop working for typing everywhere.
    static func isAllowed(keyCode: UInt32, modifiers: UInt32) -> Bool {
        if isModifierKeyCode(keyCode) { return modifiers == 0 }
        if modifiers != 0 { return true }
        return functionKeyCodes.contains(keyCode)
    }

    /// Is this keyDown the configured hotkey? The keyboard monitor uses it to keep
    /// the hotkey press out of the typed-word buffer (it can't assume ⌃/⌘ anymore).
    func isHotkeyKeyDown(keyCode kc: Int, flags: CGEventFlags) -> Bool {
        guard UInt32(kc) == keyCode, !Self.isModifierKeyCode(keyCode) else { return false }
        return Self.carbonModifiers(from: flags) == modifiers
    }

    // MARK: - Registration

    private func installHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            DispatchQueue.main.async { HotkeyManager.shared.onTrigger?() }
            return noErr
        }, 1, &spec, nil, &eventHandlerRef)
    }

    /// Installs whichever mechanism the current hotkey needs. Returns false if the
    /// system refused it (combo already taken, or no Accessibility for the tap).
    @discardableResult
    private func register() -> Bool {
        if let ref = hotKeyRef { UnregisterEventHotKey(ref); hotKeyRef = nil }
        removeTap()
        retryTimer?.invalidate(); retryTimer = nil
        keyHeld = false; modifierPending = false
        if recording { return true }   // the old hotkey must not fire while recording a new one

        if Self.needsTap(keyCode: keyCode, modifiers: modifiers) {
            if installTap() { return true }
            // Accessibility not granted yet (e.g. first launch) — keep trying quietly.
            retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                guard let self, self.installTap() else { return }
                self.retryTimer?.invalidate(); self.retryTimer = nil
            }
            return false
        }

        let id = EventHotKeyID(signature: OSType(0x4B524754 /* 'KRGT' */), id: 1)
        var ref: EventHotKeyRef?
        if RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr {
            hotKeyRef = ref
            return true
        }
        return false
    }

    /// Switch to a new hotkey; on failure the previous one is kept.
    @discardableResult
    func update(keyCode newKey: UInt32, modifiers newMods: UInt32) -> Bool {
        let oldKey = keyCode, oldMods = modifiers
        keyCode = newKey
        modifiers = newMods
        guard register() else {
            keyCode = oldKey
            modifiers = oldMods
            register()
            return false
        }
        UserDefaults.standard.set(Int(newKey), forKey: "hotkey_keycode")
        UserDefaults.standard.set(Int(newMods), forKey: "hotkey_modifiers")
        refreshDisplay()
        return true
    }

    // MARK: - Event tap (lone key / lone modifier)

    private func installTap() -> Bool {
        guard tap == nil else { return true }
        guard AXIsProcessTrusted() else { return false }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap,                 // active: it may swallow the lone key
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                return me.handleTap(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        tapSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    private func removeTap() {
        if let src = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        tap = nil; tapSource = nil
    }

    private func handleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        }
        // Kright's own synthetic keystrokes (terminal replacer) never count.
        if event.getIntegerValueField(.eventSourceUserData) == KeystrokeReplacer.marker { return pass }

        let kc = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .flagsChanged:
            guard kc == keyCode, Self.isModifierKeyCode(kc) else { modifierPending = false; return pass }
            if kc == Self.capsLockKeyCode {
                // Caps Lock: fire, then put the lock back (the toggle can't be swallowed).
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastCapsFire > 0.5 {
                    lastCapsFire = now
                    DispatchQueue.main.async { [weak self] in
                        self?.onTrigger?()
                        Self.setCapsLock(false)
                    }
                }
            } else if Self.flag(forModifierKeyCode: kc).map({ event.flags.contains($0) }) ?? false {
                modifierPending = true                                    // pressed
            } else if modifierPending {
                modifierPending = false                                   // released with nothing between
                DispatchQueue.main.async { [weak self] in self?.onTrigger?() }
            }
            return pass
        case .keyDown:
            modifierPending = false                                       // a chord, not a tap
            if kc == keyCode, !Self.isModifierKeyCode(keyCode), modifiers == 0,
               Self.carbonModifiers(from: event.flags) == 0 {
                if !keyHeld {
                    keyHeld = true
                    DispatchQueue.main.async { [weak self] in self?.onTrigger?() }
                }
                return nil                                                // swallow
            }
            return pass
        case .keyUp:
            if kc == keyCode, keyHeld { keyHeld = false; return nil }
            return pass
        default:                                                          // mouse click
            modifierPending = false
            return pass
        }
    }

    private static func flag(forModifierKeyCode kc: UInt32) -> CGEventFlags? {
        switch kc {
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        default: return nil
        }
    }

    /// Turn the Caps Lock state on/off explicitly. Swallowing the flagsChanged event
    /// does not stop the lock from toggling, so after Caps Lock fires the hotkey we
    /// reset it, and typing never ends up in capitals by accident.
    static func setCapsLock(_ on: Bool) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS else { return }
        defer { IOServiceClose(connect) }
        IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), on)
    }

    // MARK: - Recording a new shortcut

    func startRecording() {
        guard !recording else { return }
        recording = true
        pendingLone = nil
        register()          // suspends the current hotkey while recording
        setStatus("Press any combination, F1–F20, Caps Lock, or tap a single modifier (e.g. Right ⌘).", error: false)
        installMonitors()
    }

    private func installMonitors() {
        removeMonitors()
        let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in
            self?.capture(e); return nil   // swallow so it doesn't type
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] e in
            self?.capture(e)
        }
    }

    private func removeMonitors() {
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
    }

    func stopRecording() {
        guard recording else { return }
        recording = false
        pendingLone = nil
        removeMonitors()
        register()
    }

    private func capture(_ event: NSEvent) {
        let kc = UInt32(event.keyCode)
        if event.type == .flagsChanged {
            guard Self.isModifierKeyCode(kc) else { return }
            if kc == Self.capsLockKeyCode {
                commit(keyCode: kc, modifiers: 0)
                return
            }
            let down = Self.flag(forModifierKeyCode: kc).map {
                CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)).contains($0)
            } ?? false
            if down {
                // A second modifier joining means a chord is starting, not a lone tap.
                pendingLone = (pendingLone == nil) ? UInt16(kc) : nil
            } else if pendingLone == UInt16(kc) {
                pendingLone = nil
                commit(keyCode: kc, modifiers: 0)       // released alone → lone modifier
            }
            return
        }
        pendingLone = nil
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if kc == UInt32(kVK_Escape), mods.isEmpty { stopRecording(); return }
        commit(keyCode: kc, modifiers: Self.carbonModifiers(from: mods))
    }

    private func commit(keyCode kc: UInt32, modifiers mods: UInt32) {
        guard Self.isAllowed(keyCode: kc, modifiers: mods) else {
            setStatus("“\(Self.describe(keyCode: kc, carbonModifiers: mods))” can't be used alone — it would stop working for typing. Add ⌃, ⌥, ⇧ or ⌘.", error: true)
            return
        }
        recording = false           // so register() installs the new hotkey for real
        pendingLone = nil
        if update(keyCode: kc, modifiers: mods) {
            removeMonitors()
            if kc == Self.capsLockKeyCode {
                setStatus("Caps Lock now fixes the layout. If it also switches your input language, turn off “Use Caps Lock to switch…” in System Settings → Keyboard → Input Sources. Very short taps may be ignored by the keyboard.", error: false)
            } else {
                setStatus("Shortcut set to \(displayString).", error: false)
            }
            return
        }
        // Refused — stay in recording mode so another one can be picked.
        if Self.needsTap(keyCode: kc, modifiers: mods), !AXIsProcessTrusted() {
            setStatus("Grant Accessibility access to Kright to use a single key as the shortcut.", error: true)
        } else {
            setStatus("\(Self.describe(keyCode: kc, carbonModifiers: mods)) is already used by the system or another app — pick a different one.", error: true)
        }
        recording = true
        register()
        installMonitors()
    }

    private func setStatus(_ text: String, error: Bool) {
        status = text
        statusIsError = error
    }

    // MARK: - Display

    private func refreshDisplay() {
        displayString = Self.describe(keyCode: keyCode, carbonModifiers: modifiers)
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option)  { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift)   { m |= UInt32(shiftKey) }
        return m
    }

    static func carbonModifiers(from flags: CGEventFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.maskCommand)   { m |= UInt32(cmdKey) }
        if flags.contains(.maskAlternate) { m |= UInt32(optionKey) }
        if flags.contains(.maskControl)   { m |= UInt32(controlKey) }
        if flags.contains(.maskShift)     { m |= UInt32(shiftKey) }
        return m
    }

    static func describe(keyCode: UInt32, carbonModifiers: UInt32) -> String {
        var s = ""
        if carbonModifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if carbonModifiers & UInt32(optionKey)  != 0 { s += "⌥" }
        if carbonModifiers & UInt32(shiftKey)   != 0 { s += "⇧" }
        if carbonModifiers & UInt32(cmdKey)     != 0 { s += "⌘" }
        return s + keyName(keyCode)
    }

    private static let specialNames: [UInt32: String] = [
        57: "⇪ Caps Lock", 54: "Right ⌘", 55: "Left ⌘", 56: "Left ⇧", 60: "Right ⇧",
        58: "Left ⌥", 61: "Right ⌥", 59: "Left ⌃", 62: "Right ⌃",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
        106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
        49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 53: "Esc", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
    ]

    private static func keyName(_ keyCode: UInt32) -> String {
        if let name = specialNames[keyCode] { return name }
        if let en = KeyboardLanguage.firstEnglish(),
           let ch = KeyboardLayoutMap.forwardMap(en.id)[UInt16(keyCode)] {
            return ch.uppercased()
        }
        return "key\(keyCode)"
    }
}
