using System.Text;
using Kright.Native;

namespace Kright.Services;

/// <summary>
/// Reads the REAL character each virtual key produces under a given keyboard
/// layout (HKL) via ToUnicodeEx, so wrong-layout conversion matches what the
/// user's keyboard actually types — for any language pair. Equivalent to the
/// macOS UCKeyTranslate approach.
/// </summary>
public static class KeyboardLayoutMap
{
    // Virtual-key codes that produce text: letters, digits, and common OEM keys.
    private static readonly uint[] VKeys = BuildVKeyList();

    // hkl -> (vk -> char). Layouts are static, so cache.
    private static readonly Dictionary<IntPtr, Dictionary<uint, string>> ForwardCache = new();
    private static readonly Dictionary<IntPtr, Dictionary<uint, string>> ShiftedCache = new();

    public static string? Convert(string text, IntPtr fromHkl, IntPtr toHkl) =>
        Convert(text, ForwardMap(fromHkl), ShiftedForwardMap(fromHkl),
                ForwardMap(toHkl), ShiftedForwardMap(toHkl));

    /// <summary>Pure core of <see cref="Convert(string, IntPtr, IntPtr)"/>: each character
    /// is mapped to the key AND layer (plain / Shift) that types it and re-emitted from the
    /// same layer of the target layout, so "Ghbdtn" becomes "Привет" (not "Gривет") and
    /// Shift-layer symbols follow their key. The plain layer wins when both layers type the
    /// same character.</summary>
    public static string? Convert(string text,
        IReadOnlyDictionary<uint, string> fromBase, IReadOnlyDictionary<uint, string> fromShifted,
        IReadOnlyDictionary<uint, string> toBase, IReadOnlyDictionary<uint, string> toShifted)
    {
        var reverse = new Dictionary<char, (uint Vk, bool Shifted)>();
        foreach (var vk in fromBase.Keys.OrderBy(k => k))
            if (fromBase[vk].Length == 1 && !reverse.ContainsKey(fromBase[vk][0])) reverse[fromBase[vk][0]] = (vk, false);
        foreach (var vk in fromShifted.Keys.OrderBy(k => k))
            if (fromShifted[vk].Length == 1 && !reverse.ContainsKey(fromShifted[vk][0])) reverse[fromShifted[vk][0]] = (vk, true);
        if (reverse.Count == 0 || toBase.Count == 0) return null;

        var sb = new StringBuilder(text.Length);
        bool changed = false;
        foreach (var ch in text)
        {
            if (reverse.TryGetValue(ch, out var key) &&
                (key.Shifted ? toShifted : toBase).TryGetValue(key.Vk, out var mapped) && mapped.Length > 0)
            {
                if (mapped[0] != ch) changed = true;
                sb.Append(mapped[0]);
            }
            else sb.Append(ch);
        }
        return changed ? sb.ToString() : null;
    }

    public static Dictionary<uint, string> ForwardMap(IntPtr hkl) => Map(hkl, shifted: false, ForwardCache);

    /// <summary>The character each key types with Shift held (also the Caps Lock layer for letters).</summary>
    public static Dictionary<uint, string> ShiftedForwardMap(IntPtr hkl) => Map(hkl, shifted: true, ShiftedCache);

    private static Dictionary<uint, string> Map(IntPtr hkl, bool shifted, Dictionary<IntPtr, Dictionary<uint, string>> cache)
    {
        if (cache.TryGetValue(hkl, out var cached)) return cached;
        var map = new Dictionary<uint, string>();
        foreach (var vk in VKeys)
        {
            var ch = CharFor(vk, hkl, shifted);
            if (!string.IsNullOrEmpty(ch) && ch != " ")
                map[vk] = ch!;
        }
        cache[hkl] = map;
        return map;
    }

    private static string? CharFor(uint vk, IntPtr hkl, bool shifted)
    {
        uint scan = NativeMethods.MapVirtualKeyEx(vk, NativeMethods.MAPVK_VK_TO_VSC, hkl);
        var keyState = new byte[256]; // all up: base character
        if (shifted) keyState[0x10] = 0x80; // VK_SHIFT down
        var sb = new StringBuilder(8);
        int rc = NativeMethods.ToUnicodeEx(vk, scan, keyState, sb, sb.Capacity, 0, hkl);
        // rc > 0: that many chars written. rc < 0: dead key. 0: no translation.
        return rc > 0 ? sb.ToString() : null;
    }

    private static uint[] BuildVKeyList()
    {
        var list = new List<uint>();
        for (uint k = 0x30; k <= 0x39; k++) list.Add(k); // 0-9
        for (uint k = 0x41; k <= 0x5A; k++) list.Add(k); // A-Z
        // OEM punctuation keys that differ across layouts.
        uint[] oem = { 0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xDB, 0xDC, 0xDD, 0xDE, 0xE2 };
        list.AddRange(oem);
        return list.ToArray();
    }
}
