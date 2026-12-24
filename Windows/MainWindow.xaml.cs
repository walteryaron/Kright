using System.ComponentModel;
using System.Diagnostics;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Kright.Native;
using Kright.Services;
using InputLanguage = Kright.Services.InputLanguage;
using Color = System.Windows.Media.Color;
using Brushes = System.Windows.Media.Brushes;
using ComboBox = System.Windows.Controls.ComboBox;
using Button = System.Windows.Controls.Button;

namespace Kright;

public partial class MainWindow : Window
{
    private readonly DispatcherTimer _timer;
    private bool _recording;
    private LayoutSuggestion? _suggestion;
    private DispatcherTimer? _statusTimer;

    public MainWindow()
    {
        InitializeComponent();
        _timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(800) };
        _timer.Tick += (_, _) => RefreshDetect();
        IsVisibleChanged += (_, _) => { if (IsVisible) _timer.Start(); else _timer.Stop(); };

        HotkeyText.Text = App.Hotkey.DisplayString;
        AutoLangCheck.IsChecked = App.Enforcer.Enabled;

        DebugCheck.IsChecked = AppSettings.Current.DebugMode;
        ApplyDebugMode(AppSettings.Current.DebugMode);

        var v = System.Reflection.Assembly.GetExecutingAssembly().GetName().Version;
        VersionText.Text = $"Kright {v?.ToString(3) ?? "1.0.0"}";

        // Per-app keyboard section
        AppLangCheck.IsChecked = App.AppEnforcer.Enabled;
        foreach (var lang in LanguageManager.Enabled())
            AddLayoutCombo.Items.Add(new ComboBoxItem { Content = lang.Name, Tag = lang });
        if (AddLayoutCombo.Items.Count > 0) AddLayoutCombo.SelectedIndex = 0;
        RefreshRulesList();

        // Per-contact keyboard section
        ContactLangCheck.IsChecked = App.ContactEnforcer.Enabled;
        foreach (var lang in LanguageManager.Enabled())
            ContactLayoutCombo.Items.Add(new ComboBoxItem { Content = lang.Name, Tag = lang });
        if (ContactLayoutCombo.Items.Count > 0) ContactLayoutCombo.SelectedIndex = 0;
        RefreshContactRulesList();

        RefreshLayoutMap();
    }

    protected override void OnActivated(EventArgs e)
    {
        base.OnActivated(e);
        UpdateAddButtonLabel();
        UpdateAddContactButtonLabel();
    }

    public void SelectTab(int index)
    {
        // Detect (index 0) may be hidden — fall back to Settings.
        if (index == 0 && DetectTab.Visibility != Visibility.Visible) index = 1;
        Tabs.SelectedIndex = index;
    }

    private void ApplyDebugMode(bool on)
    {
        DetectTab.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        if (!on && ReferenceEquals(Tabs.SelectedItem, DetectTab)) Tabs.SelectedIndex = 1; // Settings
    }

    // Keep the app alive (tray) when the window is closed.
    protected override void OnClosing(CancelEventArgs e)
    {
        e.Cancel = true;
        Hide();
    }

    // ---- Detect tab ----

    private void RefreshLayoutMap()
    {
        var langs = LanguageManager.Enabled();
        var latin = langs.FirstOrDefault(l => LanguageManager.IsLatin(l.Hkl));
        var other = langs.FirstOrDefault(l => !LanguageManager.IsLatin(l.Hkl));
        if (latin == null || other == null)
        {
            LayoutMapText.Text = "Install a Latin + a non-Latin keyboard layout to view the map.";
            return;
        }

        var latinFwd = KeyboardLayoutMap.ForwardMap(latin.Hkl);
        var otherFwd = KeyboardLayoutMap.ForwardMap(other.Hkl);

        var sb = new StringBuilder();
        sb.AppendLine($"{latin.Name}  ↔  {other.Name}");

        // Letter rows (QWERTY order)
        (uint vk, string key)[][] letterRows =
        [
            [(0x51,"Q"),(0x57,"W"),(0x45,"E"),(0x52,"R"),(0x54,"T"),
             (0x59,"Y"),(0x55,"U"),(0x49,"I"),(0x4F,"O"),(0x50,"P")],
            [(0x41,"A"),(0x53,"S"),(0x44,"D"),(0x46,"F"),(0x47,"G"),
             (0x48,"H"),(0x4A,"J"),(0x4B,"K"),(0x4C,"L")],
            [(0x5A,"Z"),(0x58,"X"),(0x43,"C"),(0x56,"V"),(0x42,"B"),
             (0x4E,"N"),(0x4D,"M")],
        ];
        foreach (var row in letterRows)
        {
            foreach (var (vk, name) in row)
            {
                var oc = otherFwd.TryGetValue(vk, out var v) ? v : "?";
                sb.Append($"{name}:{oc}  ");
            }
            sb.AppendLine();
        }

        // Punctuation keys — show both EN and HE since neither is obvious
        sb.AppendLine();
        sb.AppendLine("Punctuation  (KEY: English→Hebrew)");
        (uint vk, string key)[] punctKeys =
        [
            (0xBA, ";"), (0xDE, "'"), (0xBC, ","), (0xBE, "."), (0xBF, "/"), (0xC0, "`"),
        ];
        foreach (var (vk, name) in punctKeys)
        {
            var lc = latinFwd.TryGetValue(vk, out var lv) ? lv : "?";
            var oc = otherFwd.TryGetValue(vk, out var ov) ? ov : "?";
            sb.Append($"{name}: {lc}→{oc}   ");
        }

        LayoutMapText.Text = sb.ToString();
    }

    private void RefreshDetect()
    {
        var field = FocusInspector.Focused();
        if (field is null)
        {
            AppLabel.Text = "No field focused";
            return;
        }
        AppLabel.Text = $"{field.ControlType}  ·  {field.Name}";
        GuessText.Text = field.Guess;

        var langs = LanguageManager.Enabled();
        LanguagesText.Text = string.Join("   ",
            langs.Select(l => l.IsCurrent ? $"[{l.Name}]" : l.Name));

        _suggestion = LayoutConverter.Suggest(field.Value);
        if (_suggestion is { IsMeaningful: true } s)
        {
            TypedText.Text = $"Typed: {s.Original}   ({s.FromLayout} → {s.ToLayout})";
            ConvertedText.Text = s.Converted;
            ReplaceButton.IsEnabled = true;

            var v = GibberishDetector.LooksWrongLayout(s.Original, s.Converted, s.FromLang, s.ToLang);
            GibberishText.Text = v.Wrong
                ? $"🧠 Likely wrong layout — {(int)(v.Confidence * 100)}% confident"
                : "🧠 Looks intentional — probably not a layout mistake";
            GibberishText.Foreground = v.Wrong
                ? System.Windows.Media.Brushes.LightGreen
                : System.Windows.Media.Brushes.Gray;
        }
        else
        {
            TypedText.Text = "Type ≥3 letters in a field to see a suggestion.";
            ConvertedText.Text = "";
            GibberishText.Text = "";
            ReplaceButton.IsEnabled = false;
        }

        if (App.Enforcer.LastAction is { } a) AutoLangStatus.Text = a;
    }

    private void ReplaceButton_Click(object sender, RoutedEventArgs e)
    {
        if (_suggestion is not { } s) return;
        bool ok = FocusInspector.TrySetFocusedValue(s.FullReplacement);
        ReplaceResult.Text = ok ? "Replaced ✓" : "Field is read-only — use the global hotkey instead.";
        ReplaceResult.Foreground = ok
            ? System.Windows.Media.Brushes.LightGreen
            : System.Windows.Media.Brushes.IndianRed;
    }

    // ---- Settings tab ----

    private void RecordButton_Click(object sender, RoutedEventArgs e)
    {
        if (_recording) StopRecording(); else StartRecording();
    }

    // A lone modifier or Caps Lock is only a candidate until it is released with no
    // other key pressed — the user may be starting a chord like Ctrl+Alt+K.
    private Key? _pendingLoneKey;
    private bool _capsWasOn;

    private void StartRecording()
    {
        _recording = true;
        _pendingLoneKey = null;
        _capsWasOn = Keyboard.IsKeyToggled(Key.CapsLock);
        App.Hotkey.Suspended = true;      // the old hotkey must not fire or swallow keys now
        RecordButton.Content = "Cancel (Esc)";
        HotkeyText.Text = "Press the new shortcut…";
        SetHotkeyStatus("Any combination, or Caps Lock, F1–F24, or a single modifier (e.g. Right Ctrl).", error: false);
    }

    protected override void OnPreviewKeyDown(System.Windows.Input.KeyEventArgs e)
    {
        if (!_recording) { base.OnPreviewKeyDown(e); return; }
        e.Handled = true;

        // When Alt is held, the key arrives as Key.System with the real key in
        // SystemKey — resolve that first so the checks below see the actual key.
        Key key = e.Key == Key.System ? e.SystemKey : e.Key;

        if (key == Key.Escape) { StopRecording(); return; }
        if (key is Key.System or Key.None or Key.DeadCharProcessed) return;

        if (IsModifier(key) || key == Key.CapsLock)
        {
            // Wait for the release to know whether it was a lone tap.
            if (!e.IsRepeat && _pendingLoneKey is null) _pendingLoneKey = key;
            return;
        }
        _pendingLoneKey = null;

        // Read each modifier's physical key state directly (both L/R variants).
        // This is more reliable than Keyboard.Modifiers when Alt routes the event
        // through Key.System, and on layouts where AltGr reports as Ctrl+Alt.
        uint fs = 0;
        if (Keyboard.IsKeyDown(Key.LeftCtrl) || Keyboard.IsKeyDown(Key.RightCtrl)) fs |= NativeMethods.MOD_CONTROL;
        if (Keyboard.IsKeyDown(Key.LeftAlt) || Keyboard.IsKeyDown(Key.RightAlt)) fs |= NativeMethods.MOD_ALT;
        if (Keyboard.IsKeyDown(Key.LeftShift) || Keyboard.IsKeyDown(Key.RightShift)) fs |= NativeMethods.MOD_SHIFT;
        if (Keyboard.IsKeyDown(Key.LWin) || Keyboard.IsKeyDown(Key.RWin)) fs |= NativeMethods.MOD_WIN;

        TryCommit(fs, (uint)KeyInterop.VirtualKeyFromKey(key));
    }

    protected override void OnPreviewKeyUp(System.Windows.Input.KeyEventArgs e)
    {
        if (!_recording) { base.OnPreviewKeyUp(e); return; }
        e.Handled = true;

        Key key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (_pendingLoneKey is Key lone && key == lone)
        {
            _pendingLoneKey = null;
            // Pressing Caps Lock while recording toggled it; put it back as it was.
            bool restoreCaps = lone == Key.CapsLock && Keyboard.IsKeyToggled(Key.CapsLock) != _capsWasOn;
            TryCommit(0, (uint)KeyInterop.VirtualKeyFromKey(lone));
            if (restoreCaps) HotkeyManager.TapKey((ushort)HotkeyManager.CapsLockVk);
        }
    }

    private static bool IsModifier(Key k) =>
        k is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt
          or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin;

    /// <returns>true if the shortcut was accepted and saved.</returns>
    private bool TryCommit(uint modifiers, uint vk)
    {
        if (!HotkeyManager.IsAllowed(modifiers, vk))
        {
            SetHotkeyStatus($"\"{HotkeyManager.Describe(modifiers, vk)}\" can't be used alone — it would stop working for typing. Add Ctrl, Alt, Shift or Win.", error: true);
            return false;
        }
        App.Hotkey.Suspended = false;
        if (!App.Hotkey.Update(modifiers, vk))
        {
            App.Hotkey.Suspended = true;   // stay in recording mode so they can pick another
            SetHotkeyStatus($"{HotkeyManager.Describe(modifiers, vk)} is already used by another app — pick a different one.", error: true);
            return false;
        }
        StopRecording();
        SetHotkeyStatus($"Shortcut set to {App.Hotkey.DisplayString}.", error: false);
        return true;
    }

    private void StopRecording()
    {
        _recording = false;
        _pendingLoneKey = null;
        App.Hotkey.Suspended = false;
        RecordButton.Content = "Change…";
        HotkeyText.Text = App.Hotkey.DisplayString;
    }

    private void SetHotkeyStatus(string text, bool error)
    {
        HotkeyStatus.Text = text;
        HotkeyStatus.Foreground = error ? System.Windows.Media.Brushes.IndianRed
                                        : new SolidColorBrush(Color.FromRgb(0x88, 0x88, 0x88));
        HotkeyStatus.Visibility = text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void AutoLangCheck_Click(object sender, RoutedEventArgs e)
        => App.Enforcer.Enabled = AutoLangCheck.IsChecked == true;

    private void DebugCheck_Click(object sender, RoutedEventArgs e)
    {
        bool on = DebugCheck.IsChecked == true;
        AppSettings.Current.DebugMode = on;
        AppSettings.Save();
        ApplyDebugMode(on);
    }

    private void Quit_Click(object sender, RoutedEventArgs e)
        => System.Windows.Application.Current.Shutdown();

    private void Hyperlink_RequestNavigate(object sender, System.Windows.Navigation.RequestNavigateEventArgs e)
    {
        System.Diagnostics.Process.Start(
            new System.Diagnostics.ProcessStartInfo(e.Uri.AbsoluteUri) { UseShellExecute = true });
        e.Handled = true;
    }

    // ---- Per-app keyboard ----

    private void AppLangCheck_Click(object sender, RoutedEventArgs e)
        => App.AppEnforcer.Enabled = AppLangCheck.IsChecked == true;

    private void AddAppButton_Click(object sender, RoutedEventArgs e)
    {
        var exePath = App.AppEnforcer.LastExternalExePath;
        var appName = App.AppEnforcer.LastExternalAppName;
        if (exePath == null || appName == null)
        {
            ShowAddStatus("Switch to an app first, then click Add.");
            return;
        }
        if (AppSettings.Current.AppLanguageRules.Any(r =>
            string.Equals(r.ExePath, exePath, StringComparison.OrdinalIgnoreCase)))
        {
            ShowAddStatus($"{appName} is already in the list.");
            return;
        }
        if (AddLayoutCombo.SelectedItem is not ComboBoxItem { Tag: InputLanguage lang })
        {
            ShowAddStatus("Pick a layout first.");
            return;
        }
        AppSettings.Current.AppLanguageRules.Add(new AppLanguageRule
        {
            ExePath = exePath,
            AppName = appName,
            HklValue = (long)lang.Hkl,
            LayoutName = lang.Name
        });
        AppSettings.Save();
        RefreshRulesList();
        ShowAddStatus($"Added {appName}.");
    }

    private void RefreshRulesList()
    {
        RulesPanel.Children.Clear();
        var langs = LanguageManager.Enabled();
        foreach (var rule in AppSettings.Current.AppLanguageRules)
            RulesPanel.Children.Add(BuildRuleRow(rule, langs));
        UpdateAddButtonLabel();
    }

    private void UpdateAddButtonLabel()
    {
        AddAppButton.Content = App.AppEnforcer.LastExternalAppName is { } n
            ? $"+ Add \"{n}\""
            : "+ Add current app";
    }

    private UIElement BuildRuleRow(AppLanguageRule rule, List<InputLanguage> langs)
    {
        var grid = new Grid { Margin = new Thickness(0, 2, 0, 2) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(22) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(80) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(24) });

        var icon = LoadAppIcon(rule.ExePath);
        if (icon != null)
        {
            var img = new System.Windows.Controls.Image
                { Source = icon, Width = 16, Height = 16, VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(img, 0);
            grid.Children.Add(img);
        }

        var name = new TextBlock
        {
            Text = rule.AppName, FontSize = 11, VerticalAlignment = VerticalAlignment.Center,
            Foreground = new SolidColorBrush(Color.FromRgb(0xCC, 0xCC, 0xCC)),
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        Grid.SetColumn(name, 1);
        grid.Children.Add(name);

        var combo = new ComboBox { FontSize = 11, VerticalAlignment = VerticalAlignment.Center };
        foreach (var lang in langs)
        {
            var item = new ComboBoxItem { Content = lang.Name, Tag = lang };
            combo.Items.Add(item);
            if ((long)lang.Hkl == rule.HklValue) combo.SelectedItem = item;
        }
        combo.SelectionChanged += (_, _) =>
        {
            if (combo.SelectedItem is ComboBoxItem { Tag: InputLanguage l })
            {
                rule.HklValue = (long)l.Hkl;
                rule.LayoutName = l.Name;
                AppSettings.Save();
            }
        };
        Grid.SetColumn(combo, 2);
        grid.Children.Add(combo);

        var del = new Button
        {
            Content = "✕", Width = 20, Height = 20, FontSize = 11,
            Background = Brushes.Transparent, BorderThickness = new Thickness(0),
            Foreground = new SolidColorBrush(Color.FromRgb(0x66, 0x66, 0x66)),
            VerticalAlignment = VerticalAlignment.Center
        };
        del.Click += (_, _) =>
        {
            AppSettings.Current.AppLanguageRules.Remove(rule);
            AppSettings.Save();
            RefreshRulesList();
        };
        Grid.SetColumn(del, 3);
        grid.Children.Add(del);

        return grid;
    }

    private static BitmapSource? LoadAppIcon(string exePath)
    {
        try
        {
            using var icon = System.Drawing.Icon.ExtractAssociatedIcon(exePath);
            if (icon == null) return null;
            return System.Windows.Interop.Imaging.CreateBitmapSourceFromHIcon(
                icon.Handle, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
        }
        catch { return null; }
    }

    private void ShowAddStatus(string msg)
    {
        AddAppStatus.Text = msg;
        AddAppStatus.Visibility = Visibility.Visible;
        _statusTimer?.Stop();
        _statusTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
        _statusTimer.Tick += (_, _) =>
        {
            _statusTimer.Stop();
            AddAppStatus.Visibility = Visibility.Collapsed;
        };
        _statusTimer.Start();
    }

    // ---- Per-contact keyboard ----

    private DispatcherTimer? _contactStatusTimer;

    private void ContactLangCheck_Click(object sender, RoutedEventArgs e)
        => App.ContactEnforcer.Enabled = ContactLangCheck.IsChecked == true;

    private void AddContactButton_Click(object sender, RoutedEventArgs e)
    {
        var app = App.ContactEnforcer.LastContactApp;
        var contact = App.ContactEnforcer.LastContactName;
        if (app == null || string.IsNullOrEmpty(contact))
        {
            ShowContactStatus("Open a Teams chat first, then click Add.");
            return;
        }
        if (AppSettings.Current.ContactLanguageRules.Any(r =>
            r.App == app.Value && r.ContactName == contact))
        {
            ShowContactStatus($"{contact} is already in the list.");
            return;
        }
        if (ContactLayoutCombo.SelectedItem is not ComboBoxItem { Tag: InputLanguage lang })
        {
            ShowContactStatus("Pick a layout first.");
            return;
        }
        AppSettings.Current.ContactLanguageRules.Add(new ContactLanguageRule
        {
            App = app.Value,
            ContactName = contact,
            HklValue = (long)lang.Hkl,
            LayoutName = lang.Name
        });
        AppSettings.Save();
        RefreshContactRulesList();
        ShowContactStatus($"Added {contact}.");
    }

    private void RefreshContactRulesList()
    {
        ContactRulesPanel.Children.Clear();
        var langs = LanguageManager.Enabled();
        foreach (var rule in AppSettings.Current.ContactLanguageRules)
            ContactRulesPanel.Children.Add(BuildContactRuleRow(rule, langs));
        UpdateAddContactButtonLabel();
    }

    private void UpdateAddContactButtonLabel()
    {
        AddContactButton.Content = App.ContactEnforcer.LastContactName is { } n
            ? $"+ Add \"{n}\""
            : "+ Add current Teams chat";
    }

    private UIElement BuildContactRuleRow(ContactLanguageRule rule, List<InputLanguage> langs)
    {
        var grid = new Grid { Margin = new Thickness(0, 2, 0, 2) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(80) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(24) });

        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(new TextBlock
        {
            Text = rule.ContactName, FontSize = 11,
            Foreground = new SolidColorBrush(Color.FromRgb(0xCC, 0xCC, 0xCC)),
            TextTrimming = TextTrimming.CharacterEllipsis
        });
        text.Children.Add(new TextBlock
        {
            Text = rule.App.DisplayName(), FontSize = 9,
            Foreground = new SolidColorBrush(Color.FromRgb(0x66, 0x66, 0x66))
        });
        Grid.SetColumn(text, 0);
        grid.Children.Add(text);

        var combo = new ComboBox { FontSize = 11, VerticalAlignment = VerticalAlignment.Center };
        foreach (var lang in langs)
        {
            var item = new ComboBoxItem { Content = lang.Name, Tag = lang };
            combo.Items.Add(item);
            if ((long)lang.Hkl == rule.HklValue) combo.SelectedItem = item;
        }
        combo.SelectionChanged += (_, _) =>
        {
            if (combo.SelectedItem is ComboBoxItem { Tag: InputLanguage l })
            {
                rule.HklValue = (long)l.Hkl;
                rule.LayoutName = l.Name;
                AppSettings.Save();
            }
        };
        Grid.SetColumn(combo, 1);
        grid.Children.Add(combo);

        var del = new Button
        {
            Content = "✕", Width = 20, Height = 20, FontSize = 11,
            Background = Brushes.Transparent, BorderThickness = new Thickness(0),
            Foreground = new SolidColorBrush(Color.FromRgb(0x66, 0x66, 0x66)),
            VerticalAlignment = VerticalAlignment.Center
        };
        del.Click += (_, _) =>
        {
            AppSettings.Current.ContactLanguageRules.Remove(rule);
            AppSettings.Save();
            RefreshContactRulesList();
        };
        Grid.SetColumn(del, 2);
        grid.Children.Add(del);

        return grid;
    }

    private void ShowContactStatus(string msg)
    {
        AddContactStatus.Text = msg;
        AddContactStatus.Visibility = Visibility.Visible;
        _contactStatusTimer?.Stop();
        _contactStatusTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
        _contactStatusTimer.Tick += (_, _) =>
        {
            _contactStatusTimer.Stop();
            AddContactStatus.Visibility = Visibility.Collapsed;
        };
        _contactStatusTimer.Start();
    }
}
