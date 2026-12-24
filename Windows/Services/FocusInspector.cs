using System.Windows.Automation;
using System.Windows.Automation.Text;

namespace Kright.Services;

public record FocusedField(
    string ControlType, string Name, string HelpText, bool IsPassword, string Value,
    string AutomationId = "", int? Caret = null, int[]? RuntimeId = null)
{
    /// <summary>Best-effort field-type inference (mirrors the macOS guess).</summary>
    public string Guess
    {
        get
        {
            if (IsPassword) return "Password";
            // Web inputs often expose their purpose only via the id (AutomationId),
            // e.g. id="email", so fold it into the keyword haystack too.
            string hay = (Name + " " + HelpText + " " + AutomationId).ToLowerInvariant();
            bool Any(params string[] n) => n.Any(hay.Contains);
            if (Any("search")) return "Search";
            if (Any("phone", "tel", "mobile")) return "Phone number";
            if (Any("email", "e-mail", "mail")) return "Email";
            if (Any("url", "website", "http")) return "URL";
            if (Any("card", "cvv", "expiry")) return "Payment";
            if (Any("address", "street", "city", "zip", "postal")) return "Address";
            if (Any("name")) return "Name";
            bool textish = ControlType is "edit" or "document" or "text" or "combobox";
            return textish ? "Generic text field" : "Not a text field";
        }
    }
}

/// <summary>Reads and writes the focused UI element via UI Automation (the
/// Windows analogue of macOS Accessibility / AXUIElement).</summary>
public static class FocusInspector
{
    public static FocusedField? Focused(bool withCaret = false)
    {
        try
        {
            var el = AutomationElement.FocusedElement;
            if (el is null) return null;
            var info = el.Current;
            string value = "";
            try
            {
                if (el.TryGetCurrentPattern(ValuePattern.Pattern, out var p))
                    value = ((ValuePattern)p).Current.Value ?? "";
            }
            catch { }

            return new FocusedField(
                ControlType: info.ControlType?.LocalizedControlType ?? "",
                Name: info.Name ?? "",
                HelpText: info.HelpText ?? "",
                IsPassword: info.IsPassword,
                Value: value,
                AutomationId: info.AutomationId ?? "",
                Caret: withCaret ? CaretOffset(el) : null,
                RuntimeId: TryRuntimeId(el));
        }
        catch { return null; }
    }

    private static int[]? TryRuntimeId(AutomationElement el)
    {
        try { return el.GetRuntimeId(); } catch { return null; }
    }

    /// <summary>True while the focused element is still the one with
    /// <paramref name="runtimeId"/> and is not a password field. Used to gate
    /// keystroke injection, which would otherwise land in whatever got focus.</summary>
    public static bool StillFocused(int[]? runtimeId)
    {
        if (runtimeId is null) return false;
        try
        {
            var el = AutomationElement.FocusedElement;
            if (el is null || el.Current.IsPassword) return false;
            return el.GetRuntimeId().AsSpan().SequenceEqual(runtimeId);
        }
        catch { return false; }
    }

    /// <summary>Caret offset (characters from the start of the text) via UIA
    /// TextPattern, or null if the control doesn't expose it or has a selection.</summary>
    public static int? CaretOffset(AutomationElement el)
    {
        try
        {
            if (!el.TryGetCurrentPattern(TextPattern.Pattern, out var p)) return null;
            var tp = (TextPattern)p;
            var sel = tp.GetSelection();
            if (sel.Length != 1) return null;
            var caret = sel[0];
            if (caret.GetText(1).Length != 0) return null;   // a real selection, not a caret
            var head = tp.DocumentRange.Clone();
            head.MoveEndpointByRange(TextPatternRangeEndpoint.End, caret, TextPatternRangeEndpoint.Start);
            return head.GetText(-1).Length;
        }
        catch { return null; }
    }

    /// <summary>Put the caret back at <paramref name="offset"/> after a ValuePattern
    /// write reset it to the start. Best effort — controls without TextPattern
    /// can't be repositioned.</summary>
    public static bool TrySetCaret(AutomationElement el, int offset)
    {
        try
        {
            if (!el.TryGetCurrentPattern(TextPattern.Pattern, out var p)) return false;
            var r = ((TextPattern)p).DocumentRange.Clone();
            r.MoveEndpointByRange(TextPatternRangeEndpoint.End, r, TextPatternRangeEndpoint.Start); // collapse to start
            r.Move(TextUnit.Character, offset);
            r.Select();
            return true;
        }
        catch { return false; }
    }

    /// <summary>Try to set the focused element's value via UIA ValuePattern.
    /// Returns false if the field is read-only / unsupported (e.g. console),
    /// in which case the caller should fall back to keystroke simulation.</summary>
    /// <param name="expectedRuntimeId">The element the text was read from (required). The write
    /// is refused unless that same element is still focused and not a password
    /// field — so focus moving between the read and the write can't redirect it.</param>
    public static bool TrySetFocusedValue(string text, int[]? expectedRuntimeId, int? caretAfter = null)
    {
        try
        {
            // Fail closed: no known source element, or a different/password one → no write.
            if (expectedRuntimeId is null) return false;
            var el = AutomationElement.FocusedElement;
            if (el is null || el.Current.IsPassword) return false;
            if (!el.GetRuntimeId().AsSpan().SequenceEqual(expectedRuntimeId)) return false;
            if (!el.TryGetCurrentPattern(ValuePattern.Pattern, out var p)) return false;
            var vp = (ValuePattern)p;
            if (vp.Current.IsReadOnly) return false;
            vp.SetValue(text);
            // SetValue resets the caret to the start in most controls — put it back.
            if (caretAfter is int c) TrySetCaret(el, Math.Clamp(c, 0, text.Length));
            return true;
        }
        catch { return false; }
    }
}
