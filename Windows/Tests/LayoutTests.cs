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
