import Cocoa
import ApplicationServices

/// Reads the system-wide focused UI element and all its Accessibility attributes,
/// and can write a corrected value back into it.
enum AXInspector {

    /// Most recent focused element that wasn't Kright itself, kept so we can write
    /// back even after Kright steals focus. AX value-setting doesn't require focus.
    static var lastFocusedElement: AXUIElement?

    static func isTrusted() -> Bool { AXIsProcessTrusted() }

    @discardableResult
    static func requestAccess() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func focusedField(ignoring ownPid: pid_t) -> FocusedField {
        guard AXIsProcessTrusted() else { return .empty }

        let systemWide = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedUIElementAttribute as CFString, &focused)

        guard err == .success, let focusedRef = focused else {
            return FocusedField(trusted: true, hasElement: false, isSelf: false,
                                appName: nil, pid: nil, attributes: [:])
        }
        let element = focusedRef as! AXUIElement

        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if pid == ownPid {
            return FocusedField(trusted: true, hasElement: false, isSelf: true,
                                appName: nil, pid: Int(pid), attributes: [:])
        }

        lastFocusedElement = element

        var appName: String?
        if let app = NSRunningApplication(processIdentifier: pid) {
            appName = app.localizedName
        }

        var attributes: [String: String] = [:]
        var namesRef: CFArray?
        if AXUIElementCopyAttributeNames(element, &namesRef) == .success,
           let names = namesRef as? [String] {
            for name in names {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
                   let value = value {
                    attributes[name] = stringify(value)
                }
            }
        }
        return FocusedField(trusted: true, hasElement: true, isSelf: false,
                            appName: appName, pid: Int(pid), attributes: attributes)
    }

    /// Cheap read of only the type-relevant attributes of the focused element —
    /// for the background language enforcer (avoids enumerating everything).
    /// Returns nil if not trusted, no element, or the element is Kright itself.
    static func focusedFieldLight(ignoring ownPid: pid_t) -> FocusedField? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let ref = focused else { return nil }
        let element = ref as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if pid == ownPid { return nil }

        var attrs: [String: String] = [:]
        let keys = ["AXRole", "AXSubrole", "AXPlaceholderValue", "AXTitle",
                    "AXDescription", "AXHelp", "AXRoleDescription",
                    // Web inputs often carry their purpose only here (id="email").
                    "AXIdentifier", "AXDOMIdentifier"]
        for key in keys {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, key as CFString, &v) == .success,
               let s = v as? String {
                attrs[key] = s
            }
        }
        return FocusedField(trusted: true, hasElement: true, isSelf: false,
                            appName: nil, pid: Int(pid), attributes: attrs)
    }

    /// Reads the currently focused (non-Kright) element and its text value, fresh —
    /// used by the global hotkey, which fires while the target app is focused
    /// (no panel open, so `lastFocusedElement` may be stale).
    static func focusedValue() -> (element: AXUIElement, value: String)? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let ref = focused else { return nil }
        let element = ref as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if pid == getpid() { return nil }
        var v: CFTypeRef?
        let value = (AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &v) == .success
                     ? (v as? String) : nil) ?? ""
        return (element, value)
    }

    /// Writes `text` into a specific element. Returns success + error.
    @discardableResult
    static func setValue(_ text: String, on element: AXUIElement) -> (ok: Bool, error: String) {
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        if settable == false { return (false, "value not settable on this field") }
        let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFTypeRef)
        return (err == .success, describe(error: err))
    }

    // MARK: - Caret-preserving replace

    /// The element's current selection / caret as a UTF-16 range, if exposed.
    static func selectedRange(of element: AXUIElement) -> NSRange? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &v) == .success,
              let raw = v, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    @discardableResult
    static func setSelectedRange(_ range: NSRange, on element: AXUIElement) -> Bool {
        var cf = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cf) else { return false }
        return AXUIElementSetAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    /// Whether the last occurrence of `word` in `value` is followed by whitespace.
    static func spaceFollows(word: String, in value: String) -> Bool {
        guard let r = value.range(of: word, options: .backwards),
              r.upperBound < value.endIndex else { return false }
        return value[r.upperBound].isWhitespace
    }

    /// Where the caret should land after `old` (at `found`) is replaced by `new`
    /// while it sat at `caret`. Pure, so it can be unit-tested.
    static func caretAfterReplace(caret: Int?, found: NSRange, newLength: Int) -> Int {
        let end = found.location + found.length
        guard let caret else { return found.location + newLength }
        if caret >= end { return caret + (newLength - found.length) }
        if caret > found.location { return found.location + newLength }
        return caret
    }

    /// Processes whose AXSelectedText write reports success but changes nothing
    /// (some Chromium editors) — they go straight to the whole-value write.
    private static var selectedTextIgnored = Set<pid_t>()

    /// Replaces the last occurrence of `old` (preferring one that ends at/before the
    /// caret) with `new` inside `element`, keeping the caret where the user left it.
    ///
    /// Writing the whole AXValue makes most apps reset the caret to the start of the
    /// field — the "word jumps to the first position" bug. So we first try to
    /// replace only that range through the selection (the caret naturally ends up
    /// after the new text) and verify it took; otherwise we write the whole value
    /// and put the caret back ourselves.
    static func replace(_ old: String, with new: String, in value: String,
                        on element: AXUIElement) -> Bool {
        let ns = value as NSString
        let caret = selectedRange(of: element)
        let limit = min(ns.length, (caret?.location ?? ns.length) + (caret?.length ?? 0))
        var found = ns.range(of: old, options: .backwards, range: NSRange(location: 0, length: limit))
        if found.location == NSNotFound {
            found = ns.range(of: old, options: .backwards)
        }
        guard found.location != NSNotFound else { return false }

        let expected = ns.replacingCharacters(in: found, with: new)
        let newCaret = caretAfterReplace(caret: caret?.location, found: found,
                                         newLength: (new as NSString).length)

        // Put the user's selection/caret back if we bail out after touching it —
        // a leftover selection would make a fallback's first Backspace delete the word.
        let restoreSelection = {
            _ = setSelectedRange(caret ?? NSRange(location: found.location + found.length, length: 0), on: element)
        }

        // 1) Selection-based replace: select just the old text and type over it.
        var selectable: DarwinBoolean = false
        var textSettable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &selectable)
        AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &textSettable)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if !selectedTextIgnored.contains(pid),
           selectable.boolValue, textSettable.boolValue, setSelectedRange(found, on: element),
           AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, new as CFTypeRef) == .success {
            // Chromium/Electron apply AX writes asynchronously, so an immediate read
            // still shows the old text — wait briefly for it to land. Some Chromium
            // editors report success but ignore AXSelectedText entirely, so keep this
            // short and fall through to the whole-value write.
            if waitForValue(expected, on: element, timeoutMs: 80) {
                placeCaret(newCaret, on: element)
                return true
            }
            // Nothing changed at all → this app ignores the write; don't wait on it again.
            var now: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &now) == .success,
               (now as? String) == value { selectedTextIgnored.insert(pid) }
        }

        // 2) Whole-value write, then restore the caret.
        restoreSelection()
        guard setValue(expected, on: element).ok else { return false }
        if !waitForValue(expected, on: element) {
            // Rich-text fields (Chromium contenteditable) drop a trailing plain space
            // when the value is written. A no-break space survives and looks the same.
            let trimmed = String(expected.reversed().drop(while: { $0 == " " }).reversed())
            if trimmed != expected, currentValue(of: element) == trimmed {
                let kept = trimmed + String(repeating: "\u{00A0}", count: expected.count - trimmed.count)
                if setValue(kept, on: element).ok { _ = waitForValue(kept, on: element) }
            }
        }
        placeCaret(newCaret, on: element)
        return true
    }

    private static func currentValue(of element: AXUIElement) -> String? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &v) == .success
            ? (v as? String) : nil
    }

    /// Polls until the element's value equals `expected` (async AX writes).
    /// The first read is immediate, so synchronous apps (AppKit) pay nothing.
    private static func waitForValue(_ expected: String, on element: AXUIElement,
                                     timeoutMs: UInt64 = 400) -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutMs * 1_000_000
        var sleepUs: useconds_t = 2_000
        while true {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &v) == .success,
               (v as? String) == expected { return true }
            if DispatchTime.now().uptimeNanoseconds >= deadline { return false }
            usleep(sleepUs)
            sleepUs = min(sleepUs * 2, 20_000)
        }
    }

    /// Puts the caret at `location`. Rich-text editors (Chromium contenteditable) can
    /// reset the selection to the start a moment after a write, so when the first
    /// read-back doesn't match we keep re-asserting it briefly. Synchronous apps
    /// match on the first read and return at once.
    private static func placeCaret(_ location: Int, on element: AXUIElement) {
        let target = NSRange(location: location, length: 0)
        func landed() -> Bool {
            guard let now = selectedRange(of: element) else { return true }
            return now.location == location && now.length == 0
        }
        setSelectedRange(target, on: element)
        if landed() { return }
        for _ in 0..<6 {
            usleep(15_000)
            setSelectedRange(target, on: element)
            if landed() { return }
        }
    }

    /// Writes `text` into the last focused (non-Kright) field. Returns success + error.
    static func setFocusedValue(_ text: String) -> (ok: Bool, error: String) {
        guard AXIsProcessTrusted() else { return (false, "not trusted") }
        guard let el = lastFocusedElement else { return (false, "no remembered element") }

        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        if settable == false { return (false, "value not settable on this field") }

        let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, text as CFTypeRef)
        return (err == .success, describe(error: err))
    }

    // MARK: - Helpers

    private static func stringify(_ value: CFTypeRef) -> String {
        let typeID = CFGetTypeID(value)
        if typeID == CFStringGetTypeID() { return value as! String }
        if typeID == CFBooleanGetTypeID() { return (value as! Bool) ? "true" : "false" }
        if typeID == CFNumberGetTypeID() { return "\(value as! NSNumber)" }
        if typeID == AXUIElementGetTypeID() {
            let el = value as! AXUIElement
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) == .success,
               let r = role as? String {
                return "<\(r)>"
            }
            return "<AXUIElement>"
        }
        if typeID == AXValueGetTypeID() { return describe(axValue: value as! AXValue) }
        if typeID == CFArrayGetTypeID() {
            let arr = value as! [AnyObject]
            return "[\(arr.count) items]"
        }
        return "\(value)"
    }

    private static func describe(axValue: AXValue) -> String {
        switch AXValueGetType(axValue) {
        case .cgPoint:
            var p = CGPoint.zero; AXValueGetValue(axValue, .cgPoint, &p)
            return "(\(Int(p.x)), \(Int(p.y)))"
        case .cgSize:
            var s = CGSize.zero; AXValueGetValue(axValue, .cgSize, &s)
            return "\(Int(s.width))×\(Int(s.height))"
        case .cgRect:
            var r = CGRect.zero; AXValueGetValue(axValue, .cgRect, &r)
            return "(\(Int(r.origin.x)), \(Int(r.origin.y))) \(Int(r.size.width))×\(Int(r.size.height))"
        case .cfRange:
            var range = CFRange(location: 0, length: 0); AXValueGetValue(axValue, .cfRange, &range)
            return "loc \(range.location), len \(range.length)"
        default:
            return "<AXValue>"
        }
    }

    private static func describe(error: AXError) -> String {
        switch error {
        case .success: return "success"
        case .noValue: return "noValue"
        case .attributeUnsupported: return "attributeUnsupported"
        case .cannotComplete: return "cannotComplete"
        case .notImplemented: return "notImplemented"
        case .apiDisabled: return "apiDisabled"
        case .invalidUIElement: return "invalidUIElement"
        default: return "axError(\(error.rawValue))"
        }
    }
}
