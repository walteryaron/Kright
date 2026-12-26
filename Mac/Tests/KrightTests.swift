import XCTest
import Carbon
@testable import Kright

/// Pure-logic tests — no OS permissions, input sources, or AX needed.

final class LayoutConverterTests: XCTestCase {

    func testScriptDetection() {
        XCTAssertTrue(LayoutConverter.isHebrew("ש"))
        XCTAssertTrue(LayoutConverter.isHebrew("ת"))
        XCTAssertFalse(LayoutConverter.isHebrew("a"))
        XCTAssertTrue(LayoutConverter.isLatin("a"))
        XCTAssertTrue(LayoutConverter.isLatin("Z"))
        XCTAssertFalse(LayoutConverter.isLatin("ש"))
        XCTAssertFalse(LayoutConverter.isLatin("5"))
    }

    func testEnglishToHebrewAndBack() {
        // "exit" typed on a Hebrew layout comes out "קסןא" (e→ק x→ס i→ן t→א).
        XCTAssertEqual(LayoutConverter.enToHebrew("exit"), "קסןא")
        XCTAssertEqual(LayoutConverter.heToEnglish("קסןא"), "exit")
    }

    func testRoundTripLatin() {
        for word in ["hello", "world", "keyboard", "shalom", "right"] {
            XCTAssertEqual(LayoutConverter.heToEnglish(LayoutConverter.enToHebrew(word)), word,
                           "round-trip failed for \(word)")
        }
    }

    func testSpacesAndUnmappedPassThrough() {
        XCTAssertEqual(LayoutConverter.enToHebrew("a b"), "ש נ")   // space passes through
        XCTAssertEqual(LayoutConverter.enToHebrew("a1"), "ש1")     // digit passes through
    }
}

final class LanguageModelTests: XCTestCase {

    func testBundledModelsPresent() {
        for code in ["he", "ru", "uk", "bg", "sr", "mk", "el", "fa", "hy", "ka"] {
            XCTAssertNotNil(LanguageModelData.byLang[code], "missing bundled model: \(code)")
        }
    }

    /// Each model should score real words of its language well above random
    /// strings from the same alphabet — that's what powers the detector.
    func testModelsScoreRealWordsHigher() {
        func model(_ code: String) -> BigramModel { BigramModel(entry: LanguageModelData.byLang[code]!) }

        let ru = model("ru")
        XCTAssertGreaterThan(ru.score("мама"), ru.score("ъыь"))
        XCTAssertGreaterThan(ru.score("россия"), ru.score("щщщщ"))

        let he = model("he")
        XCTAssertGreaterThan(he.score("שלום"), he.score("ךךךך"))

        let el = model("el")
        XCTAssertGreaterThan(el.score("καλη"), el.score("ψψψψ"))
    }
}

final class KeyboardLanguageTests: XCTestCase {

    func testLatinLanguages() {
        for code in ["en", "en-US", "fr", "de", "es", "it", "pt", "nl", "tr", "vi", ""] {
            XCTAssertTrue(KeyboardLanguage.isLatinLanguage(code), "\(code) should be Latin")
        }
    }

    func testNonLatinLanguages() {
        for code in ["he", "iw", "ar", "fa", "ru", "uk", "el", "hy", "ka",
                     "zh", "zh-Hans", "ja", "ko", "th", "hi"] {
            XCTAssertFalse(KeyboardLanguage.isLatinLanguage(code), "\(code) should be non-Latin")
        }
    }
}

// MARK: - Punctuation key mappings (EN↔HE fallback table)

final class LayoutConverterPunctuationTests: XCTestCase {

    // ---- Individual keys ----

    func testSemicolon_enToHe() { XCTAssertEqual(LayoutConverter.enToHebrew(";"),  "ף") }
    func testSemicolon_heToEn() { XCTAssertEqual(LayoutConverter.heToEnglish("ף"), ";") }

    func testApostrophe_enToHe() { XCTAssertEqual(LayoutConverter.enToHebrew("'"),  ",") }
    func testApostrophe_heToEn() { XCTAssertEqual(LayoutConverter.heToEnglish(","), "'") }

    func testComma_enToHe() { XCTAssertEqual(LayoutConverter.enToHebrew(","),  "ת") }
    func testComma_heToEn() { XCTAssertEqual(LayoutConverter.heToEnglish("ת"), ",") }

    func testPeriod_enToHe() { XCTAssertEqual(LayoutConverter.enToHebrew("."),  "ץ") }
    func testPeriod_heToEn() { XCTAssertEqual(LayoutConverter.heToEnglish("ץ"), ".") }

    func testSlash_enToHe() { XCTAssertEqual(LayoutConverter.enToHebrew("/"),  ".") }
    func testSlash_heToEn() { XCTAssertEqual(LayoutConverter.heToEnglish("."), "/") }

    func testGrave_enToHe() { XCTAssertEqual(LayoutConverter.enToHebrew("`"),  ";") }
    func testGrave_heToEn() { XCTAssertEqual(LayoutConverter.heToEnglish(";"), "`") }

    // W key: real Israeli keyboard produces Hebrew Geresh ׳ (U+05F3), not ASCII apostrophe.
    func testW_enToHe() { XCTAssertEqual(LayoutConverter.enToHebrew("w"),  "׳") }
    func testW_heToEn() { XCTAssertEqual(LayoutConverter.heToEnglish("׳"), "w") }

    // ---- Phrases with punctuation ----

    func testPhrase_helloComma_enToHe() {
        // h→י e→ק l→ך l→ך o→ם ,→ת
        XCTAssertEqual(LayoutConverter.enToHebrew("hello,"), "יקךךםת")
    }

    func testPhrase_helloComma_heToEn() {
        XCTAssertEqual(LayoutConverter.heToEnglish("יקךךםת"), "hello,")
    }

    func testPhrase_dont_enToHe() {
        // apostrophe key in Hebrew layout produces comma: '→,
        XCTAssertEqual(LayoutConverter.enToHebrew("don't"), "גםמ,א")
    }

    func testPhrase_dont_heToEn() {
        XCTAssertEqual(LayoutConverter.heToEnglish("גםמ,א"), "don't")
    }

    // ---- Round-trips ----

    func testAllPunctuationRoundTrip() {
        // Every punctuation key: EN→HE→EN must return to original.
        let keys = ";',./" + "`" + "w"
        XCTAssertEqual(LayoutConverter.heToEnglish(LayoutConverter.enToHebrew(keys)), keys)
    }
}

final class CaretAfterReplaceTests: XCTestCase {
    func testCaretAfterTheReplacedWordMovesByLengthDelta() {
        // "abc def|" → replace "def" (3..6) with "xy": caret 7→ 6 (shifts by -1).
        XCTAssertEqual(AXInspector.caretAfterReplace(caret: 7, found: NSRange(location: 4, length: 3), newLength: 2), 6)
    }

    func testCaretInsideTheWordLandsAfterTheNewText() {
        XCTAssertEqual(AXInspector.caretAfterReplace(caret: 5, found: NSRange(location: 4, length: 3), newLength: 3), 7)
    }

    func testCaretBeforeTheWordIsUntouched() {
        XCTAssertEqual(AXInspector.caretAfterReplace(caret: 2, found: NSRange(location: 4, length: 3), newLength: 5), 2)
    }

    func testUnknownCaretEndsAfterTheNewText() {
        XCTAssertEqual(AXInspector.caretAfterReplace(caret: nil, found: NSRange(location: 4, length: 3), newLength: 3), 7)
    }
}

final class WordValidatorTests: XCTestCase {
    func testWordCoreDropsTypedPunctuation() {
        XCTAssertEqual(GibberishDetector.wordCore(of: "приветб", matching: "ghbdtn,"), "привет")
        XCTAssertEqual(GibberishDetector.wordCore(of: "привет", matching: "ghbdtn"), "привет")
    }

    func testSystemDictionaryKnowsCommonWords() throws {
        guard WordValidator.spellLanguage(for: "ru") != nil else { throw XCTSkip("no ru dictionary") }
        XCTAssertEqual(WordValidator.isValid("еще", lang: "ru"), true)
        XCTAssertEqual(WordValidator.isValid("ghbdtn", lang: "en"), false)
    }

    /// Regression: short real Russian words ("еще", "был", "оно", "поэтому") must
    /// never be reported as wrong-layout, while real wrong-layout words still are.
    func testRealRussianWordsAreNotLayoutMistakes() throws {
        let sources = KeyboardLanguage.enabledSources()
        guard sources.contains(where: { $0.lang.hasPrefix("en") }),
              sources.contains(where: { $0.lang.hasPrefix("ru") }),
              WordValidator.spellLanguage(for: "ru") != nil else {
            throw XCTSkip("needs English + Russian layouts and the ru dictionary")
        }
        let detector = GibberishDetector.shared
        let deadline = Date().addingTimeInterval(20)
        while !detector.ready, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(detector.ready)

        func wrong(_ w: String) -> Bool {
            guard let s = LayoutConverter.suggest(w), s.isMeaningful else { return false }
            return detector.looksWrongLayout(typed: w, converted: s.converted,
                                             fromLang: s.fromLang, toLang: s.toLang).wrong
        }
        for w in ["еще", "был", "оно", "поэтому", "что", "это", "привет", "Еще", "еще."] {
            XCTAssertFalse(wrong(w), "\(w) is a real word, not a layout mistake")
        }
        for w in ["ghbdtn", "ghbdtn,", "gj'njve"] {
            XCTAssertTrue(wrong(w), "\(w) is Russian typed on the English layout")
        }
    }
}

final class HotkeyShapeTests: XCTestCase {
    private let ctrl = UInt32(controlKey), opt = UInt32(optionKey)

    func testComboWithModifierIsAllowedAndUsesCarbon() {
        XCTAssertTrue(HotkeyManager.isAllowed(keyCode: UInt32(kVK_ANSI_K), modifiers: ctrl | opt))
        XCTAssertFalse(HotkeyManager.needsTap(keyCode: UInt32(kVK_ANSI_K), modifiers: ctrl | opt))
    }

    func testLoneKeysThatAreSafeToUseBare() {
        XCTAssertTrue(HotkeyManager.isAllowed(keyCode: HotkeyManager.capsLockKeyCode, modifiers: 0))
        XCTAssertTrue(HotkeyManager.isAllowed(keyCode: UInt32(kVK_F5), modifiers: 0))
        XCTAssertTrue(HotkeyManager.isAllowed(keyCode: 54 /* right ⌘ */, modifiers: 0))
        XCTAssertTrue(HotkeyManager.needsTap(keyCode: HotkeyManager.capsLockKeyCode, modifiers: 0))
        XCTAssertTrue(HotkeyManager.needsTap(keyCode: 54, modifiers: 0))
    }

    func testBareTypingKeysAreRefused() {
        XCTAssertFalse(HotkeyManager.isAllowed(keyCode: UInt32(kVK_ANSI_A), modifiers: 0))
        XCTAssertFalse(HotkeyManager.isAllowed(keyCode: UInt32(kVK_Space), modifiers: 0))
        XCTAssertFalse(HotkeyManager.isAllowed(keyCode: UInt32(kVK_Return), modifiers: 0))
        XCTAssertFalse(HotkeyManager.isAllowed(keyCode: 54, modifiers: ctrl))   // modifier + modifier
    }

    func testNames() {
        XCTAssertEqual(HotkeyManager.describe(keyCode: HotkeyManager.capsLockKeyCode, carbonModifiers: 0), "⇪ Caps Lock")
        XCTAssertEqual(HotkeyManager.describe(keyCode: UInt32(kVK_F5), carbonModifiers: 0), "F5")
        XCTAssertEqual(HotkeyManager.describe(keyCode: 54, carbonModifiers: 0), "Right ⌘")
        XCTAssertEqual(HotkeyManager.describe(keyCode: UInt32(kVK_Space), carbonModifiers: ctrl), "⌃Space")
    }

    func testCarbonModifiersFromCGFlags() {
        XCTAssertEqual(HotkeyManager.carbonModifiers(from: CGEventFlags([.maskControl, .maskAlternate])), ctrl | opt)
        XCTAssertEqual(HotkeyManager.carbonModifiers(from: CGEventFlags([])), 0)
    }
}


final class SpaceFollowsTests: XCTestCase {
    func testSpaceAfterWord() {
        XCTAssertTrue(AXInspector.spaceFollows(word: "ghbdtn", in: "hi ghbdtn "))
        XCTAssertTrue(AXInspector.spaceFollows(word: "ghbdtn", in: "ghbdtn world"))
    }
    func testNoSpaceYet() {
        XCTAssertFalse(AXInspector.spaceFollows(word: "ghbdtn", in: "hi ghbdtn"))
        XCTAssertFalse(AXInspector.spaceFollows(word: "ghbdtn", in: "hello"))
    }
    func testUsesLastOccurrence() {
        XCTAssertFalse(AXInspector.spaceFollows(word: "ab", in: "ab ab"))
        XCTAssertTrue(AXInspector.spaceFollows(word: "ab", in: "ab ab "))
    }
}


/// Case and Shift-layer handling needs the machine's real ABC + Russian layouts.
final class ConvertCaseTests: XCTestCase {
    private func ids() throws -> (en: String, ru: String) {
        let en = "com.apple.keylayout.ABC", ru = "com.apple.keylayout.RussianWin"
        let have = Set(KeyboardLanguage.enabledSources().map { $0.id })
        try XCTSkipUnless(have.contains(en) && have.contains(ru), "needs ABC + RussianWin layouts")
        return (en, ru)
    }
    func testCapitalisedWordKeepsItsCase() throws {
        let (en, ru) = try ids()
        XCTAssertEqual(KeyboardLayoutMap.convert("Ghbdtn", fromID: en, toID: ru), "Привет")
        XCTAssertEqual(KeyboardLayoutMap.convert("GHBDTN", fromID: en, toID: ru), "ПРИВЕТ")
        XCTAssertEqual(KeyboardLayoutMap.convert("Привет", fromID: ru, toID: en), "Ghbdtn")
    }
    func testShiftedPunctuationUsesTheShiftLayer() throws {
        let (en, ru) = try ids()
        XCTAssertEqual(KeyboardLayoutMap.convert("ghbdtn:", fromID: en, toID: ru), "приветЖ")
        XCTAssertEqual(KeyboardLayoutMap.convert("Руддщ", fromID: ru, toID: en), "Hello")
    }
    func testLowercaseUnchanged() throws {
        let (en, ru) = try ids()
        XCTAssertEqual(KeyboardLayoutMap.convert("ghbdtn", fromID: en, toID: ru), "привет")
    }
}


final class TrailingPunctuationTests: XCTestCase {
    func testKeepsTypedCommaWhenWordWithoutItIsValid() throws {
        try XCTSkipUnless(WordValidator.spellLanguage(for: "ru") != nil, "no ru dictionary")
        XCTAssertEqual(LayoutConverter.keepTypedTrailingPunctuation(typed: "ghbdtn,", converted: "приветб", toLang: "ru"), "привет,")
        XCTAssertEqual(LayoutConverter.keepTypedTrailingPunctuation(typed: "ghbdtn.", converted: "приветю", toLang: "ru"), "привет.")
    }
    func testGenuineLetterEndingIsKept() throws {
        try XCTSkipUnless(WordValidator.spellLanguage(for: "ru") != nil, "no ru dictionary")
        XCTAssertEqual(LayoutConverter.keepTypedTrailingPunctuation(typed: "uhj,", converted: "гроб", toLang: "ru"), "гроб")
        XCTAssertEqual(LayoutConverter.keepTypedTrailingPunctuation(typed: "ltkf.", converted: "делаю", toLang: "ru"), "делаю")
    }
    func testAllCapsIsNotTreatedAsAcronym() throws {
        try XCTSkipUnless(WordValidator.spellLanguage(for: "en") != nil, "no en dictionary")
        XCTAssertEqual(WordValidator.isValid("GHBDTN", lang: "en"), false)
        XCTAssertEqual(WordValidator.isValid("HELLO", lang: "en"), true)
    }
}


final class SiblingLanguageTests: XCTestCase {
    func testRussianAcceptsUkrainianWords() throws {
        let en = "com.apple.keylayout.ABC", ru = "com.apple.keylayout.RussianWin"
        let have = Set(KeyboardLanguage.enabledSources().map { $0.id })
        try XCTSkipUnless(have.contains(en) && have.contains(ru)
                          && WordValidator.spellLanguage(for: "uk") != nil
                          && WordValidator.spellLanguage(for: "ru") != nil, "needs ABC+RussianWin and ru/uk dictionaries")
        let deadline = Date().addingTimeInterval(10)
        while !GibberishDetector.shared.ready, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        let s = try XCTUnwrap(LayoutConverter.suggest("dhexye"))
        XCTAssertEqual(s.converted, "вручну")
        XCTAssertTrue(GibberishDetector.shared.looksWrongLayout(typed: "dhexye", converted: s.converted, fromLang: s.fromLang, toLang: s.toLang).wrong)
    }
    func testSiblings() {
        XCTAssertEqual(GibberishDetector.siblingLanguages(of: "ru"), ["uk"])
        XCTAssertEqual(GibberishDetector.siblingLanguages(of: "uk-UA"), ["ru"])
        XCTAssertTrue(GibberishDetector.siblingLanguages(of: "en").isEmpty)
    }
}


final class DotIsLetterTests: XCTestCase {
    func testTrailingDotCanBeTheLetterYu() throws {
        let en = "com.apple.keylayout.ABC", ru = "com.apple.keylayout.RussianWin"
        let have = Set(KeyboardLanguage.enabledSources().map { $0.id })
        try XCTSkipUnless(have.contains(en) && have.contains(ru) && WordValidator.spellLanguage(for: "ru") != nil, "needs ABC+RussianWin and ru dictionary")
        let deadline = Date().addingTimeInterval(10)
        while !GibberishDetector.shared.ready, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        for (typed, want) in [("rhfcye.", "красную"), ("dhexye.", "вручную"), ("ltkf.", "делаю")] {
            let s = try XCTUnwrap(LayoutConverter.suggest(typed))
            XCTAssertEqual(s.converted, want)
            XCTAssertTrue(GibberishDetector.shared.looksWrongLayout(typed: typed, converted: s.converted, fromLang: s.fromLang, toLang: s.toLang).wrong, typed)
        }
    }
}


final class RunConversionTests: XCTestCase {
    func testSuggestRunSkipsFixedWordsAndConvertsShortOnes() throws {
        let en = "com.apple.keylayout.ABC", ru = "com.apple.keylayout.RussianWin"
        let have = Set(KeyboardLanguage.enabledSources().map { $0.id })
        try XCTSkipUnless(have.contains(en) && have.contains(ru), "needs ABC + RussianWin layouts")
        XCTAssertEqual(LayoutConverter.suggestRun("d обоих режимах ", fixedTokens: [1, 2])?.converted, "в обоих режимах ")
        XCTAssertEqual(LayoutConverter.suggestRun("d j,jb[ режимах ", fixedTokens: [2])?.converted, "в обоих режимах ")
        XCTAssertNil(LayoutConverter.suggestRun("привет ", fixedTokens: [0]))
    }
    func testWordWithInnerPunctuationIsNotADictionaryWord() throws {
        try XCTSkipUnless(WordValidator.spellLanguage(for: "en") != nil, "no en dictionary")
        XCTAssertEqual(WordValidator.isValid("j,jb[", lang: "en"), false)
    }
    func testBorderlineWordIsPromotedByTheDictionary() throws {
        let en = "com.apple.keylayout.ABC", ru = "com.apple.keylayout.RussianWin"
        let have = Set(KeyboardLanguage.enabledSources().map { $0.id })
        try XCTSkipUnless(have.contains(en) && have.contains(ru)
                          && WordValidator.spellLanguage(for: "ru") != nil
                          && WordValidator.spellLanguage(for: "en") != nil, "needs layouts and dictionaries")
        let deadline = Date().addingTimeInterval(10)
        while !GibberishDetector.shared.ready, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        let s = try XCTUnwrap(LayoutConverter.suggest("j,jb["))
        XCTAssertEqual(s.converted, "обоих")
        XCTAssertTrue(GibberishDetector.shared.looksWrongLayout(typed: "j,jb[", converted: s.converted, fromLang: s.fromLang, toLang: s.toLang).wrong)
        // ...without turning ordinary tech words into Russian.
        for w in ["kubectl", "alexey", "docker"] {
            let c = try XCTUnwrap(LayoutConverter.suggest(w))
            XCTAssertFalse(GibberishDetector.shared.looksWrongLayout(typed: w, converted: c.converted, fromLang: c.fromLang, toLang: c.toLang).wrong, w)
        }
    }
}
