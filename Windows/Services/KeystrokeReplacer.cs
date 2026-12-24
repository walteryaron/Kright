using System.Threading;
using Kright.Native;

namespace Kright.Services;

/// <summary>Replaces text by simulating keystrokes (SendInput), for fields that
/// reject UIA writes — consoles (cmd, PowerShell, Windows Terminal), etc. Sends
/// N backspaces then types the correction as Unicode input. Injected events are
/// tagged via dwExtraInfo so the keyboard hook can ignore Kright's own input.</summary>
public static class KeystrokeReplacer
{
    /// <param name="target">The foreground window the text was read from. Keystrokes
    /// go to whatever has focus, so nothing is sent once that window is no longer
    /// in front. Pass the HWND captured BEFORE the field was read.</param>
    /// <returns>false if it gave up (focus moved, modifiers stuck) — nothing, or only
    /// part of the deletion, was sent; the caller should signal that.</returns>
    /// <param name="sameField">Re-checked before the deletion, during it and right
    /// before typing: must return true only while the field the text was read from
    /// is still focused (and isn't a password field).</param>
    public static bool ReplaceLastWord(int originalLength, string replacement, IntPtr target,
                                       Func<bool> sameField)
    {
        if (originalLength <= 0 || target == IntPtr.Zero) return false;
        // Never inject control characters (Enter, Tab, Esc…) as "text".
        if (replacement.Any(char.IsControl)) return false;
        bool Unchanged() => NativeMethods.GetForegroundWindow() == target && sameField();
        if (!Unchanged()) return false;

        // The hotkey that triggered us may still be held; Ctrl+Alt+Backspace is not
        // "delete one character". Wait for the modifiers to be released, and give up
        // (rather than send chords) if they never are.
        if (!WaitForModifiersReleased(TimeSpan.FromMilliseconds(1000))) return false;
        if (!Unchanged()) return false;

        for (int i = 0; i < originalLength; i++)
        {
            // Re-check every few keys: the user may Alt-Tab away mid-replace.
            if (i % 4 == 0 && !Unchanged()) return false;
            SendKey(NativeMethods.VK_BACK, '\0', keyUp: false);
            SendKey(NativeMethods.VK_BACK, '\0', keyUp: true);
            Thread.Sleep(6);
        }
        Thread.Sleep(10);
        // The replacement goes out as ONE SendInput call right after the final
        // check, so it can't be split by a focus change half-way through.
        if (!Unchanged()) return false;
        var inputs = new NativeMethods.INPUT[replacement.Length * 2];
        for (int i = 0; i < replacement.Length; i++)
        {
            inputs[i * 2] = MakeInput(0, replacement[i], keyUp: false, unicode: true);
            inputs[i * 2 + 1] = MakeInput(0, replacement[i], keyUp: true, unicode: true);
        }
        if (inputs.Length > 0)
            NativeMethods.SendInput((uint)inputs.Length, inputs,
                System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.INPUT>());
        return true;
    }

    /// <summary>Ctrl+End in <paramref name="target"/> — used after a value write when
    /// the caret position is unknown, to leave it at the end of the field.</summary>
    public static bool MoveCaretToEnd(IntPtr target, Func<bool> sameField)
    {
        if (target == IntPtr.Zero || !WaitForModifiersReleased(TimeSpan.FromMilliseconds(1000))) return false;
        if (NativeMethods.GetForegroundWindow() != target || !sameField()) return false;
        var seq = new[]
        {
            MakeInput(NativeMethods.VK_CONTROL, '\0', keyUp: false, unicode: false),
            MakeInput(NativeMethods.VK_END, '\0', keyUp: false, unicode: false),
            MakeInput(NativeMethods.VK_END, '\0', keyUp: true, unicode: false),
            MakeInput(NativeMethods.VK_CONTROL, '\0', keyUp: true, unicode: false),
        };
        NativeMethods.SendInput((uint)seq.Length, seq,
            System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.INPUT>());
        return true;
    }

    /// <returns>true once every modifier is up; false if one is still held at the timeout.</returns>
    private static bool WaitForModifiersReleased(TimeSpan timeout)
    {
        int[] mods = { NativeMethods.VK_CONTROL, NativeMethods.VK_MENU, NativeMethods.VK_SHIFT,
                       NativeMethods.VK_LWIN, NativeMethods.VK_RWIN };
        bool AnyDown() => mods.Any(m => (NativeMethods.GetAsyncKeyState(m) & 0x8000) != 0);
        var until = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < until && AnyDown()) Thread.Sleep(10);
        return !AnyDown();
    }

    private static void SendKey(ushort vk, char ch, bool keyUp, bool unicode = false)
    {
        var input = MakeInput(vk, ch, keyUp, unicode);
        NativeMethods.SendInput(1, new[] { input }, System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.INPUT>());
    }

    private static NativeMethods.INPUT MakeInput(ushort vk, char ch, bool keyUp, bool unicode) => new()
    {
        type = NativeMethods.INPUT_KEYBOARD,
        u = new NativeMethods.InputUnion
        {
            ki = new NativeMethods.KEYBDINPUT
            {
                wVk = unicode ? (ushort)0 : vk,
                wScan = unicode ? ch : (ushort)0,
                dwFlags = (unicode ? NativeMethods.KEYEVENTF_UNICODE : 0)
                          | (keyUp ? NativeMethods.KEYEVENTF_KEYUP : 0),
                time = 0,
                dwExtraInfo = NativeMethods.KRIGHT_MARKER,
            }
        }
    };
}
