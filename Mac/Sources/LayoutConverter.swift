import Foundation

/// Converts text between English (QWERTY) and Hebrew (standard Israeli) keyboard
/// layouts — same physical keys, different characters. "exit" typed while Hebrew
/// is active comes out "קסןא".
enum LayoutConverter {
    static let enToHe: [Character: Character] = [
        "q": "/", "w": "׳", "e": "ק", "r": "ר", "t": "א", "y": "ט", "u": "ו",
        "i": "ן", "o": "ם", "p": "פ", "a": "ש", "s": "ד", "d": "ג", "f": "כ",
        "g": "ע", "h": "י", "j": "ח", "k": "ל", "l": "ך", "z": "ז", "x": "ס",
        "c": "ב", "v": "ה", "b": "נ", "n": "מ", "m": "צ",
        ",": "ת", ".": "ץ", ";": "ף", "'": ",", "/": ".", "`": ";",
    ]

    static let heToEn: [Character: Character] = {
        var m: [Character: Character] = [:]
        for (k, v) in enToHe { m[v] = k }
        return m
    }()

    static func enToHebrew(_ s: String) -> String {
        String(s.map { ch in
            let lower = Character(ch.lowercased())
            return enToHe[lower] ?? ch
        })
    }

    static func heToEnglish(_ s: String) -> String {
        String(s.map { heToEn[$0] ?? $0 })
    }

    static func isHebrew(_ c: Character) -> Bool {
        guard let u = c.unicodeScalars.first?.value else { return false }
        return u >= 0x0590 && u <= 0x05FF
    }

    static func isLatin(_ c: Character) -> Bool {
        guard let u = Character(c.lowercased()).unicodeScalars.first?.value else { return false }
        return u >= 0x61 && u <= 0x7A
    }

    /// Returns a wrong-layout correction candidate, or nil if nothing to fix.
    /// Operates on the LAST whitespace-delimited word, so it works even when the
    /// field value is a whole buffer (e.g. Terminal). Requires ≥3 letters.
    /// Used by the panel, which reads a raw AX value of unknown extent.
    static func suggest(_ fullText: String) -> LayoutSuggestion? {
        guard let token = fullText.split(whereSeparator: { $0.isWhitespace }).last else { return nil }
        return build(unit: String(token), within: fullText)
    }

    /// Converts an ENTIRE typed phrase (which may span several words separated by
    /// spaces), not just the last word — for the layout-fix hotkey, where we hold
    /// the precise run of characters the user just typed. Spaces are preserved.
    static func suggestPhrase(_ phrase: String) -> LayoutSuggestion? {
        guard !phrase.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return build(unit: phrase, within: phrase)
    }

    /// The non-English layout to convert to/from. With several (Russian + Hebrew…)
    /// a non-Latin word belongs to the layout whose keys actually produce its
    /// letters — not blindly the first one, which mangles the other script.
    private static func pickOther(for letters: [Character], typedIsLatin: Bool) -> InputSource? {
        let candidates = KeyboardLanguage.enabledSources().filter { !$0.lang.hasPrefix("en") }
        guard candidates.count > 1, !typedIsLatin else { return candidates.first }
        let wanted = Set(letters.map { Character($0.lowercased()) })
        func coverage(_ src: InputSource) -> Int {
            let produced = Set(KeyboardLayoutMap.forwardMap(src.id).values.compactMap { $0.first })
            return wanted.filter { produced.contains($0) }.count
        }
        return candidates.max { coverage($0) < coverage($1) }
    }

    /// "ghbdtn," converts key-for-key to "приветб" — the comma key is "б" in Russian —
    /// but the user almost certainly typed a real comma. When the trailing
    /// punctuation-keys-turned-letters make the word invalid yet the word without
    /// them is valid, keep what was typed ("привет,"). A genuine word ending in
    /// that letter ("хлеб" from "[ktb,") is valid as a whole and left alone.
    static func keepTypedTrailingPunctuation(typed: String, converted: String, toLang: String) -> String {
        let t = Array(typed), c = Array(converted)
        guard t.count == c.count else { return converted }
        var k = 0
        while k < t.count, k < 3, !t[t.count - 1 - k].isLetter, c[c.count - 1 - k].isLetter { k += 1 }
        guard k > 0, k < t.count else { return converted }
        let core = String(c[0..<(c.count - k)])
        func lastToken(_ x: String) -> String {
            x.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? x
        }
        guard WordValidator.isValid(lastToken(core), lang: toLang) == true,
              WordValidator.isValid(lastToken(converted), lang: toLang) == false else { return converted }
        return core + String(t[(t.count - k)...])
    }

    /// Converts one short token that `suggest` would refuse (it needs 3 letters) — used
    /// when the surrounding run is already known to be mistyped ("d" → "в").
    static func suggestToken(_ token: String) -> LayoutSuggestion? {
        build(unit: token, within: token, minLetters: 1)
    }

    /// Like `suggestPhrase`, but leaves the words auto-fix already converted (by token
    /// index, tokens split on single spaces) alone and converts every other word on its
    /// own, so a run like "d обоих режимах" or "d j,jb[ режимах" can be finished with
    /// the hotkey without turning the already-correct Cyrillic back into Latin.
    static func suggestRun(_ phrase: String, fixedTokens: Set<Int>) -> LayoutSuggestion? {
        if fixedTokens.isEmpty { return suggestPhrase(phrase) }
        let tokens = phrase.components(separatedBy: " ")
        var out: [String] = []
        var first: LayoutSuggestion?
        for (i, tok) in tokens.enumerated() {
            if fixedTokens.contains(i) { out.append(tok); continue }
            if let s = suggestToken(tok), s.isMeaningful {
                if first == nil { first = s }
                out.append(s.converted)
            } else { out.append(tok) }
        }
        guard let f = first else { return nil }
        let joined = out.joined(separator: " ")
        return LayoutSuggestion(original: phrase, converted: joined, fullReplacement: joined,
                                fromLayout: f.fromLayout, toLayout: f.toLayout, toLayoutID: f.toLayoutID,
                                fromLang: f.fromLang, toLang: f.toLang)
    }

    /// Shared core: decide the conversion direction from the letters in `unit`,
    /// convert the whole `unit` (spaces and other non-mapped chars pass through),
    /// and rebuild `fullText` with `unit` swapped in place.
    private static func build(unit: String, within fullText: String, minLetters: Int = 3) -> LayoutSuggestion? {
        guard unit.count <= 240 else { return nil }

        // Direction is decided by Latin vs ANY non-Latin script (Hebrew, Cyrillic,
        // Greek, Arabic…), so it works for any installed layout pair — not just
        // Hebrew. (For Hebrew/Latin input the counts are identical to before.)
        let letters = unit.filter { $0.isLetter }
        guard letters.count >= minLetters else { return nil }
        let latinCount = letters.filter(isLatin).count
        let otherCount = letters.count - latinCount
        guard latinCount != otherCount else { return nil }
        let typedIsLatin = latinCount > otherCount
        let hebrewScript = letters.contains(where: isHebrew)

        // Prefer the REAL installed layouts (any language pair, incl. quirks like
        // Hebrew w → ׳). The built-in table is a Hebrew-only fallback for when a
        // source's layout data can't be read.
        let english = KeyboardLanguage.firstEnglish()
        let other = pickOther(for: Array(letters), typedIsLatin: typedIsLatin)

        let convertedOpt: String?
        let from: String, to: String, toID: String?, fromLang: String, toLang: String
        if typedIsLatin {
            // Latin was typed but the other language was meant → convert to it.
            from = english?.name ?? "English"; to = other?.name ?? "—"; toID = other?.id
            fromLang = english?.lang ?? "en"; toLang = other?.lang ?? ""
            let real = (english != nil && other != nil)
                ? KeyboardLayoutMap.convert(unit, fromID: english!.id, toID: other!.id) : nil
            convertedOpt = real ?? ((other?.lang.hasPrefix("he") ?? false) ? enToHebrew(unit) : nil)
        } else {
            // A non-Latin script was typed but English was meant → convert to it.
            from = other?.name ?? "—"; to = english?.name ?? "English"; toID = english?.id
            fromLang = other?.lang ?? ""; toLang = english?.lang ?? "en"
            let real = (english != nil && other != nil)
                ? KeyboardLayoutMap.convert(unit, fromID: other!.id, toID: english!.id) : nil
            convertedOpt = real ?? (hebrewScript ? heToEnglish(unit) : nil)
        }
        guard var converted = convertedOpt else { return nil }
        converted = keepTypedTrailingPunctuation(typed: unit, converted: converted, toLang: toLang)

        // Rebuild the full value with only the converted unit swapped, so Replace
        // doesn't wipe the rest of the field.
        var fullReplacement = converted
        if unit != fullText, let range = fullText.range(of: unit, options: .backwards) {
            fullReplacement = fullText.replacingCharacters(in: range, with: converted)
        }

        return LayoutSuggestion(original: unit, converted: converted,
                                fullReplacement: fullReplacement,
                                fromLayout: from, toLayout: to, toLayoutID: toID,
                                fromLang: fromLang, toLang: toLang)
    }
}

struct LayoutSuggestion {
    let original: String
    let converted: String
    let fullReplacement: String
    let fromLayout: String
    let toLayout: String
    /// Input-source id of the corrected text's layout, so the caller can switch
    /// the keyboard to it (continue typing in the right language). nil if the real
    /// layouts weren't available and the built-in table was used.
    var toLayoutID: String? = nil
    /// BCP-47 language codes of the text as typed (`fromLang`) and as corrected
    /// (`toLang`) — used to pick the right gibberish-detection model.
    var fromLang: String = ""
    var toLang: String = ""

    var isMeaningful: Bool {
        converted != original && !converted.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
