namespace Kright.Services;

public enum ReplaceMode
{
    /// <summary>Backspace the old text and type the new one. The caret stays where
    /// the user is typing, and undo/scroll are untouched.</summary>
    Keystrokes,
    /// <summary>Write the whole field value (UIA ValuePattern). Resets the caret to
    /// the start in most controls, so the caller must put it back.</summary>
    SetValue,
}

/// <param name="DeleteCount">Backspaces to send (Keystrokes mode).</param>
/// <param name="TypeText">Text to type afterwards (Keystrokes mode).</param>
/// <param name="CaretAfter">Where the caret belongs after a SetValue write, or null
/// when it is unknown (nothing to restore).</param>
/// <param name="CaretToEnd">The caret is unknown but the unit was the tail of the
/// field, so after a SetValue write send Ctrl+End to put it back at the end.</param>
/// <param name="KeystrokeFallbackSafe">If the value write fails (read-only field), it is
/// still safe to backspace + retype: the unit is the tail of the field and the caret
/// is not known to be anywhere else. When false the caller must give up instead.</param>
public readonly record struct ReplacePlan(ReplaceMode Mode, int DeleteCount, string TypeText, int? CaretAfter,
                                          bool CaretToEnd = false, bool KeystrokeFallbackSafe = false);

/// <summary>Decides HOW to swap a wrong-layout unit for its conversion without
/// moving the user's caret. Writing the whole field value sends the caret to the
/// start ("the corrected word jumps to the first position"), so we only do that
/// when typing over the text isn't safe. Pure logic — no UIA, easy to test.</summary>
public static class ReplacePlanner
{
    /// <summary>Longest unit we are willing to retype key by key (each key costs a
    /// few ms); longer ones go through SetValue + caret restore.</summary>
    public const int MaxKeystrokeLength = 48;

    /// <param name="value">The field's current text.</param>
    /// <param name="unit">The text being replaced (last word or whole phrase).</param>
    /// <param name="converted">What it becomes.</param>
    /// <param name="caret">Caret offset in <paramref name="value"/>, null if unknown.</param>
    public static ReplacePlan Plan(string value, string unit, string converted, int? caret)
    {
        int idx = value.LastIndexOf(unit, StringComparison.Ordinal);
        if (idx < 0)
            return new ReplacePlan(ReplaceMode.SetValue, 0, converted, null);

        int end = idx + unit.Length;
        int delta = converted.Length - unit.Length;

        // Retyping (backspaces + typing) is only safe when the unit is the tail of a
        // short, single-line field. It then keeps the caret exactly where it is — but
        // only if the caret IS at the end. With an unknown caret we never backspace
        // blind (a wrong guess deletes unrelated text): write the value instead, and
        // send the caret to the end afterwards.
        string trailing = value.Substring(end);
        bool blankTail = string.IsNullOrWhiteSpace(trailing);
        bool tailTypingOk = blankTail
            && unit.Length + trailing.Length <= MaxKeystrokeLength
            && !unit.Contains('\n') && !unit.Contains('\r')
            && !trailing.Contains('\n') && !trailing.Contains('\r');
        if (tailTypingOk && caret == value.Length)
            return new ReplacePlan(ReplaceMode.Keystrokes, unit.Length + trailing.Length,
                                   converted + trailing, null, KeystrokeFallbackSafe: true);
        if (caret is null)
            return new ReplacePlan(ReplaceMode.SetValue, 0, converted, null, CaretToEnd: blankTail,
                                   KeystrokeFallbackSafe: tailTypingOk);

        int? after = caret switch
        {
            int cur when cur >= end => cur + delta,
            int cur when cur > idx => idx + converted.Length,
            int cur => cur,
            _ => null,
        };
        return new ReplacePlan(ReplaceMode.SetValue, 0, converted, after);
    }
}
