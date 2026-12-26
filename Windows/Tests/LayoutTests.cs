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
