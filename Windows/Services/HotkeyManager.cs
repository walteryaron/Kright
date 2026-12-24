using System.Runtime.InteropServices;
using System.Windows.Interop;
using Kright.Native;

namespace Kright.Services;

/// <summary>The global "fix layout" hotkey. Three shapes, routed by the stored values:
/// <list type="bullet">
/// <item>modifiers + key (Ctrl+Alt+K) — <c>RegisterHotKey</c>, the OS owns it;</item>
/// <item>a lone key with no modifiers (Caps Lock, F-keys, Pause…) — a narrow
/// low-level keyboard hook that swallows just that key;</item>
/// <item>a lone modifier (Right Ctrl, Right Alt…) — the same hook, firing on a clean
/// tap (press+release with no other key between) and swallowing nothing.</item>
/// </list>
/// The hook is installed only for the last two and looks at one virtual-key code; it
/// never reads, stores or forwards what is typed.</summary>
public sealed class HotkeyManager : IDisposable
{
    private const int HotkeyId = 1;

    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int vKey);
    private const int VkControl = 0x11, VkMenu = 0x12, VkLWin = 0x5B, VkRWin = 0x5C;
    private const uint LlkhfInjected = 0x10;
    /// <summary>Virtual-key code of Caps Lock.</summary>
    public const uint CapsLockVk = 0x14;
    private readonly HwndSource _source;
    public event Action? Triggered;

    public uint Modifiers { get; private set; }   // MOD_* flags
    public uint VirtualKey { get; private set; }

    // Low-level hook state (lone-key / lone-modifier shapes only).
    private IntPtr _hook = IntPtr.Zero;
    private NativeMethods.LowLevelKeyboardProc? _hookProc;   // kept alive for the OS
    private bool _keyHeld;          // we swallowed the key-down; swallow its key-up too
    private bool _modifierPending;  // lone modifier is down and nothing else was pressed
    private bool _suspended;

    public HotkeyManager()
    {
        // Message-only window (HWND_MESSAGE = -3).
        var p = new HwndSourceParameters("KrightHotkey")
        {
            ParentWindow = new IntPtr(-3),
            WindowStyle = 0
        };
        _source = new HwndSource(p);
        _source.AddHook(WndProc);

        Modifiers = AppSettings.Current.HotkeyModifiers;
        VirtualKey = AppSettings.Current.HotkeyVk;
        Register();
    }

    public string DisplayString => Describe(Modifiers, VirtualKey);

    /// <summary>Pause the hotkey (e.g. while the user records a new one, so pressing
    /// the old key doesn't fire or get swallowed).</summary>
    public bool Suspended
    {
        get => _suspended;
        set { _suspended = value; Register(); }
    }

    /// <summary>Switch to a new hotkey. Returns false — and keeps the previous one —
    /// if the OS refuses it (another app already owns that combination).</summary>
    public bool Update(uint modifiers, uint vk)
    {
        uint oldMods = Modifiers, oldVk = VirtualKey;
        Modifiers = modifiers;
        VirtualKey = vk;
        if (!Register())
        {
            Modifiers = oldMods;
            VirtualKey = oldVk;
            Register();
            return false;
        }
        AppSettings.Current.HotkeyModifiers = modifiers;
        AppSettings.Current.HotkeyVk = vk;
        AppSettings.Save();
        return true;
    }

    /// <summary>Registers the current hotkey. Returns false if it could not be
    /// installed (e.g. another app already owns that combo).</summary>
    public bool Register()
    {
        NativeMethods.UnregisterHotKey(_source.Handle, HotkeyId);
        RemoveHook();
        _keyHeld = _modifierPending = false;
        if (_suspended) return true;

        if (NeedsHook(Modifiers, VirtualKey)) return InstallHook();
        return NativeMethods.RegisterHotKey(_source.Handle, HotkeyId,
            Modifiers | NativeMethods.MOD_NOREPEAT, VirtualKey);
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == NativeMethods.WM_HOTKEY && wParam.ToInt32() == HotkeyId)
        {
            Triggered?.Invoke();
            handled = true;
        }
        return IntPtr.Zero;
    }

    // ---- Low-level hook (lone key / lone modifier) ----

    private bool InstallHook()
    {
        _hookProc = HookProc;
        _hook = NativeMethods.SetWindowsHookEx(NativeMethods.WH_KEYBOARD_LL, _hookProc,
            NativeMethods.GetModuleHandle(null), 0);
        return _hook != IntPtr.Zero;
    }

    private void RemoveHook()
    {
        if (_hook != IntPtr.Zero) NativeMethods.UnhookWindowsHookEx(_hook);
        _hook = IntPtr.Zero;
    }

    private IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            var k = Marshal.PtrToStructure<NativeMethods.KBDLLHOOKSTRUCT>(lParam);
            bool ours = (k.flags & LlkhfInjected) != 0
                        || (ulong)k.dwExtraInfo == (ulong)NativeMethods.KRIGHT_MARKER;
            if (!ours)
            {
                int msg = wParam.ToInt32();
                bool down = msg is NativeMethods.WM_KEYDOWN or NativeMethods.WM_SYSKEYDOWN;
                bool up = msg is NativeMethods.WM_KEYUP or NativeMethods.WM_SYSKEYUP;

                if (k.vkCode == VirtualKey)
                {
                    if (IsModifierKey(VirtualKey))
                    {
                        // Lone modifier: a clean tap fires; never swallowed (Ctrl+C must keep working).
                        if (down) _modifierPending = true;
                        else if (up && _modifierPending) { _modifierPending = false; Fire(); }
                    }
                    else if (down && NoChordModifiersHeld())
                    {
                        if (!_keyHeld) { _keyHeld = true; Fire(); }   // ignore auto-repeat
                        return (IntPtr)1;                              // swallow (keeps Caps Lock from toggling)
                    }
                    else if (up && _keyHeld)
                    {
                        _keyHeld = false;
                        return (IntPtr)1;
                    }
                }
                else if (down)
                {
                    _modifierPending = false;   // another key joined: it's a chord, not a tap
                }
            }
        }
        return NativeMethods.CallNextHookEx(_hook, nCode, wParam, lParam);
    }

    private static bool NoChordModifiersHeld() =>
        (GetAsyncKeyState(VkControl) & 0x8000) == 0
        && (GetAsyncKeyState(VkMenu) & 0x8000) == 0
        && (GetAsyncKeyState(VkLWin) & 0x8000) == 0
        && (GetAsyncKeyState(VkRWin) & 0x8000) == 0;

    /// <summary>Hooks must return fast (the OS silently drops slow ones) and the fix
    /// does UI Automation calls — so hand it to the dispatcher.</summary>
    private void Fire() =>
        System.Windows.Application.Current?.Dispatcher.BeginInvoke(() => Triggered?.Invoke());

    /// <summary>Press and release one key, tagged as Kright's own (the hook ignores
    /// it). Used to undo a Caps Lock toggle made while recording a shortcut.</summary>
    public static void TapKey(ushort vk)
    {
        foreach (bool up in new[] { false, true })
        {
            var input = new NativeMethods.INPUT
            {
                type = NativeMethods.INPUT_KEYBOARD,
                u = new NativeMethods.InputUnion
                {
                    ki = new NativeMethods.KEYBDINPUT
                    {
                        wVk = vk,
                        dwFlags = up ? NativeMethods.KEYEVENTF_KEYUP : 0,
                        dwExtraInfo = NativeMethods.KRIGHT_MARKER,
                    }
                }
            };
            NativeMethods.SendInput(1, new[] { input }, Marshal.SizeOf<NativeMethods.INPUT>());
        }
    }

    // ---- Shape rules (pure, tested) ----

    /// <summary>Whether the hotkey needs the low-level hook rather than RegisterHotKey.</summary>
    public static bool NeedsHook(uint mods, uint vk) => mods == 0 || IsModifierKey(vk);

    public static bool IsModifierKey(uint vk) =>
        vk is 0xA0 or 0xA1 or 0xA2 or 0xA3 or 0xA4 or 0xA5 or 0x5B or 0x5C;   // L/R Shift, Ctrl, Alt, Win

    /// <summary>Which hotkeys the recorder accepts. With a modifier, any non-modifier
    /// key. Without one, only keys nobody types text with — otherwise the key would
    /// stop working everywhere (a bare "A", Space, Enter…).</summary>
    public static bool IsAllowed(uint mods, uint vk)
    {
        if (vk == 0) return false;
        if (IsModifierKey(vk)) return mods == 0;                  // a lone modifier tap
        if (mods != 0) return true;
        return vk is 0x14 or 0x13 or 0x91 or 0x90 or 0x5D         // Caps, Pause, ScrollLock, NumLock, Menu
            || (vk >= 0x70 && vk <= 0x87);                         // F1–F24
    }

    // ---- Names ----

    public static string Describe(uint mods, uint vk)
    {
        string s = "";
        if ((mods & NativeMethods.MOD_CONTROL) != 0) s += "Ctrl+";
        if ((mods & NativeMethods.MOD_ALT) != 0) s += "Alt+";
        if ((mods & NativeMethods.MOD_SHIFT) != 0) s += "Shift+";
        if ((mods & NativeMethods.MOD_WIN) != 0) s += "Win+";
        return s + KeyName(vk);
    }

    public static string KeyName(uint vk)
    {
        if (vk >= 0x41 && vk <= 0x5A) return ((char)vk).ToString();           // A-Z
        if (vk >= 0x30 && vk <= 0x39) return ((char)vk).ToString();           // 0-9
        if (vk >= 0x70 && vk <= 0x87) return $"F{vk - 0x6F}";                 // F1-F24
        return vk switch
        {
            0x14 => "Caps Lock", 0x13 => "Pause", 0x91 => "Scroll Lock", 0x90 => "Num Lock",
            0x5D => "Menu", 0x20 => "Space", 0x0D => "Enter", 0x09 => "Tab", 0x1B => "Esc",
            0x08 => "Backspace", 0x2E => "Delete", 0x2D => "Insert", 0x24 => "Home", 0x23 => "End",
            0x21 => "Page Up", 0x22 => "Page Down",
            0x25 => "Left", 0x26 => "Up", 0x27 => "Right", 0x28 => "Down",
            0xA0 => "Left Shift", 0xA1 => "Right Shift", 0xA2 => "Left Ctrl", 0xA3 => "Right Ctrl",
            0xA4 => "Left Alt", 0xA5 => "Right Alt", 0x5B => "Left Win", 0x5C => "Right Win",
            0xBA => ";", 0xBB => "=", 0xBC => ",", 0xBD => "-", 0xBE => ".", 0xBF => "/",
            0xC0 => "`", 0xDB => "[", 0xDC => "\\", 0xDD => "]", 0xDE => "'",
            _ => $"VK{vk:X2}",
        };
    }

    public void Dispose()
    {
        NativeMethods.UnregisterHotKey(_source.Handle, HotkeyId);
        RemoveHook();
        _source.Dispose();
    }
}
