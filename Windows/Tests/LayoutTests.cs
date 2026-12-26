using Kright.Services;
using Xunit;

namespace Kright.Tests;

// Pure-logic tests — no Win32/UIA/keyboard-layout calls needed.

public class LayoutConverterTests
{
    [Theory]
    [InlineData('ש', true)]
    [InlineData('ת', true)]
    [InlineData('א', true)]
    [InlineData('a', false)]
    [InlineData('5', false)]
    public void IsHebrew_DetectsHebrewBlock(char c, bool expected)
        => Assert.Equal(expected, LayoutConverter.IsHebrew(c));

    [Theory]
    [InlineData('a', true)]
    [InlineData('z', true)]
    [InlineData('Z', true)]
    [InlineData('ש', false)]
    [InlineData('5', false)]
    [InlineData(' ', false)]
    public void IsLatin_DetectsAsciiLetters(char c, bool expected)
        => Assert.Equal(expected, LayoutConverter.IsLatin(c));
}

public class LanguageModelTests
{
    [Theory]
    [InlineData("en")]
    [InlineData("he")]
    [InlineData("ru")]
    [InlineData("uk")]
    [InlineData("bg")]
    [InlineData("sr")]
    [InlineData("mk")]
    [InlineData("el")]
    [InlineData("fa")]
    [InlineData("hy")]
    [InlineData("ka")]
    public void BundledModel_Exists(string code)
        => Assert.True(LanguageModelData.ByLang.ContainsKey(code));

    [Fact]
    public void Models_ScoreRealWordsHigherThanRandom()
    {
        var ru = BigramModel.FromEntry(LanguageModelData.ByLang["ru"]);
        Assert.True(ru.Score("мама") > ru.Score("ъыь"));

        var he = BigramModel.FromEntry(LanguageModelData.ByLang["he"]);
        Assert.True(he.Score("שלום") > he.Score("ךךךך"));
    }
}

// Hebrew final-form letters appear on the same physical keys as punctuation.
// IsHebrew must recognise them correctly so the conversion direction is set right.
public class LayoutConverterPunctuationTests
{
    [Theory]
    [InlineData('ף', true)]   // Final Pe   — semicolon key in Hebrew
    [InlineData('ת', true)]   // Tav        — comma key in Hebrew
    [InlineData('ץ', true)]   // Final Tsade — period key in Hebrew
    [InlineData('ם', true)]   // Final Mem  — O key in Hebrew
    [InlineData('ן', true)]   // Final Nun  — I key in Hebrew
    [InlineData('ך', true)]   // Final Kaf  — L key in Hebrew
    [InlineData('נ', true)]   // Nun        — B key in Hebrew
    public void IsHebrew_FinalLetters(char c, bool expected)
        => Assert.Equal(expected, LayoutConverter.IsHebrew(c));

    // ASCII punctuation produced by the same physical keys in the Hebrew layout
    // must NOT be detected as Hebrew — they indicate a layout mismatch, not Hebrew input.
    [Theory]
    [InlineData(',')]   // apostrophe key in Hebrew → comma (convert back to ')
    [InlineData('.')]   // slash key in Hebrew → period (convert back to /)
    [InlineData(';')]   // backtick key in Hebrew → semicolon (convert back to `)
    public void IsHebrew_AsciiPunctuation_IsFalse(char c)
        => Assert.False(LayoutConverter.IsHebrew(c));
}

public class LanguageManagerTests
{
    [Theory]
    [InlineData("en", true)]
    [InlineData("EN", true)]
    [InlineData("fr", true)]
    [InlineData("de", true)]
    [InlineData("es", true)]
    [InlineData("", true)]      // unknown → don't disrupt
    public void IsLatinLanguage_LatinScripts(string code, bool expected)
        => Assert.Equal(expected, LanguageManager.IsLatinLanguage(code));

    [Theory]
    [InlineData("he")]
    [InlineData("iw")]
    [InlineData("ar")]
    [InlineData("fa")]
    [InlineData("ru")]
    [InlineData("uk")]
    [InlineData("el")]
    [InlineData("hy")]
    [InlineData("ka")]
    [InlineData("zh")]
    [InlineData("ja")]
    [InlineData("ko")]
    [InlineData("th")]
    [InlineData("hi")]
    public void IsLatinLanguage_NonLatinScripts(string code)
        => Assert.False(LanguageManager.IsLatinLanguage(code));
}

public class ReplacePlannerTests
{
    [Fact]
    public void WordAtEndWithCaretAtEnd_RetypesSoCaretStays()
    {
        var p = ReplacePlanner.Plan("hello ghbdtn", "ghbdtn", "привет", 12);
        Assert.Equal(ReplaceMode.Keystrokes, p.Mode);
        Assert.Equal(6, p.DeleteCount);
        Assert.Equal("привет", p.TypeText);
    }

    [Fact]
    public void TrailingSpace_IsRetypedToo()
    {
        var p = ReplacePlanner.Plan("ghbdtn ", "ghbdtn", "привет", 7);
        Assert.Equal(ReplaceMode.Keystrokes, p.Mode);
        Assert.Equal(7, p.DeleteCount);
        Assert.Equal("привет ", p.TypeText);
    }

    [Fact]
    public void CaretInTheMiddle_WritesValueAndRestoresCaret()
    {
        var p = ReplacePlanner.Plan("ghbdtn world", "ghbdtn", "привет", 6);
        Assert.Equal(ReplaceMode.SetValue, p.Mode);
        Assert.Equal(6, p.CaretAfter);
    }

    [Fact]
    public void LongUnit_FallsBackToSetValueWithCaretAtEnd()
    {
        var text = new string('a', 60);
        var p = ReplacePlanner.Plan(text, text, new string('б', 60), 60);
        Assert.Equal(ReplaceMode.SetValue, p.Mode);
        Assert.Equal(60, p.CaretAfter);
    }

    [Fact]
    public void NewlineAfterUnit_IsNeverBackspaced()
    {
        var p = ReplacePlanner.Plan("ghbdtn\r\n", "ghbdtn", "привет", 8);
        Assert.Equal(ReplaceMode.SetValue, p.Mode);
    }

    [Fact]
    public void UnknownCaret_NeverBackspacesBlind()
    {
        var p = ReplacePlanner.Plan("hello ghbdtn", "ghbdtn", "привет", null);
        Assert.Equal(ReplaceMode.SetValue, p.Mode);
        Assert.True(p.CaretToEnd);
    }

    [Fact]
    public void KeystrokeFallback_IsOnlySafeForTheTailOfTheField()
    {
        // Known caret in the middle: if the value write fails, do NOT backspace.
        Assert.False(ReplacePlanner.Plan("ghbdtn world", "ghbdtn", "привет", 6).KeystrokeFallbackSafe);
        // Unknown caret but the unit is the tail: fine, same as before.
        Assert.True(ReplacePlanner.Plan("hello ghbdtn", "ghbdtn", "привет", null).KeystrokeFallbackSafe);
        // Long units are never retyped.
        var text = new string('a', 60);
        Assert.False(ReplacePlanner.Plan(text, text, new string('б', 60), null).KeystrokeFallbackSafe);
    }

    [Fact]
    public void UnknownCaret_WithTextAfterUnit_IsLeftAlone()
    {
        var p = ReplacePlanner.Plan("ghbdtn world", "ghbdtn", "привет", null);
        Assert.Equal(ReplaceMode.SetValue, p.Mode);
        Assert.False(p.CaretToEnd);
    }
}

public class HotkeyShapeTests
{
    private const uint Ctrl = 0x0002, Alt = 0x0001;

    [Theory]
    [InlineData(Ctrl | Alt, 0x4Bu, true)]    // Ctrl+Alt+K
    [InlineData(Ctrl, 0x20u, true)]          // Ctrl+Space
    [InlineData(0u, 0x14u, true)]            // Caps Lock alone
    [InlineData(0u, 0x7Au, true)]            // F11 alone
    [InlineData(0u, 0xA3u, true)]            // Right Ctrl alone (tap)
    [InlineData(0u, 0x41u, false)]           // bare "A" would stop typing
    [InlineData(0u, 0x20u, false)]           // bare Space
    [InlineData(0u, 0x0Du, false)]           // bare Enter
    [InlineData(Ctrl, 0xA3u, false)]         // modifier + modifier is not a hotkey
    [InlineData(0u, 0u, false)]
    public void IsAllowed_RejectsKeysThatWouldBreakTyping(uint mods, uint vk, bool expected)
        => Assert.Equal(expected, HotkeyManager.IsAllowed(mods, vk));

    [Theory]
    [InlineData(Ctrl | Alt, 0x4Bu, false)]   // RegisterHotKey handles combos
    [InlineData(0u, 0x14u, true)]            // lone key → hook
    [InlineData(0u, 0xA3u, true)]            // lone modifier → hook
    public void NeedsHook_OnlyForLoneKeys(uint mods, uint vk, bool expected)
        => Assert.Equal(expected, HotkeyManager.NeedsHook(mods, vk));

    [Theory]
    [InlineData(Ctrl | Alt, 0x4Bu, "Ctrl+Alt+K")]
    [InlineData(0u, 0x14u, "Caps Lock")]
    [InlineData(0u, 0x74u, "F5")]
    [InlineData(0u, 0xA3u, "Right Ctrl")]
    [InlineData(Ctrl, 0xBAu, "Ctrl+;")]
    public void Describe_UsesReadableNames(uint mods, uint vk, string expected)
        => Assert.Equal(expected, HotkeyManager.Describe(mods, vk));
}



public class LayerConversionTests
{
    // A tiny stand-in for ABC / Russian: g,h on VK 0x47/0x48 plus Shift symbols on 0xBA.
    private static readonly Dictionary<uint, string> EnBase = new() { [0x47] = "g", [0x48] = "h", [0xBA] = ";", [0xBF] = "/" };
    private static readonly Dictionary<uint, string> EnShift = new() { [0x47] = "G", [0x48] = "H", [0xBA] = ":", [0xBF] = "?" };
    private static readonly Dictionary<uint, string> RuBase = new() { [0x47] = "п", [0x48] = "р", [0xBA] = "ж", [0xBF] = "." };
    private static readonly Dictionary<uint, string> RuShift = new() { [0x47] = "П", [0x48] = "Р", [0xBA] = "Ж", [0xBF] = "," };

    [Fact]
    public void Capitals_KeepTheirCase()
    {
        Assert.Equal("Пр", KeyboardLayoutMap.Convert("Gh", EnBase, EnShift, RuBase, RuShift));
        Assert.Equal("ПР", KeyboardLayoutMap.Convert("GH", EnBase, EnShift, RuBase, RuShift));
        Assert.Equal("Gh", KeyboardLayoutMap.Convert("Пр", RuBase, RuShift, EnBase, EnShift));
    }

    [Fact]
    public void ShiftLayerSymbols_FollowTheirKey()
    {
        Assert.Equal("прЖ", KeyboardLayoutMap.Convert("gh:", EnBase, EnShift, RuBase, RuShift));
        Assert.Equal("пр,", KeyboardLayoutMap.Convert("gh?", EnBase, EnShift, RuBase, RuShift));
    }

    [Fact]
    public void LowercaseUnchanged() =>
        Assert.Equal("пр", KeyboardLayoutMap.Convert("gh", EnBase, EnShift, RuBase, RuShift));

    [Fact]
    public void NothingMapped_ReturnsNull() =>
        Assert.Null(KeyboardLayoutMap.Convert("123", EnBase, EnShift, RuBase, RuShift));
}
