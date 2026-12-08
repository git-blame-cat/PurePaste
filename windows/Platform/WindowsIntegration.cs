using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using Microsoft.Win32;
using PurePaste.Storage;

namespace PurePaste.Platform;

public readonly record struct ParsedShortcut(bool Ctrl, bool Alt, bool Shift, bool Win, uint VirtualKey)
{
    public static bool TryParse(string? text, out ParsedShortcut parsed)
    {
        parsed = default;
        if (string.IsNullOrWhiteSpace(text)) return false;
        var parts = text.Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (parts.Length < 2) return false;

        bool ctrl = false, alt = false, shift = false, win = false;
        for (var i = 0; i < parts.Length - 1; i++)
        {
            switch (parts[i].ToLowerInvariant())
            {
                case "ctrl" or "control": ctrl = true; break;
                case "alt": alt = true; break;
                case "shift": shift = true; break;
                case "win" or "meta": win = true; break;
                default: return false;
            }
        }
        if (!(ctrl || alt || shift || win)) return false;
        if (!TryParseKey(parts[^1], out var vk)) return false;
        parsed = new ParsedShortcut(ctrl, alt, shift, win, vk);
        return true;
    }

    public string FormatCanonical()
    {
        var list = new List<string>(5);
        if (Ctrl) list.Add("Ctrl");
        if (Alt) list.Add("Alt");
        if (Shift) list.Add("Shift");
        if (Win) list.Add("Win");
        list.Add(FormatKey(VirtualKey));
        return string.Join('+', list);
    }

    private static bool TryParseKey(string token, out uint vk)
    {
        vk = 0;
        if (token.Length == 1)
        {
            var ch = char.ToUpperInvariant(token[0]);
            if (ch is >= 'A' and <= 'Z' or >= '0' and <= '9')
            {
                vk = ch;
                return true;
            }
            return false;
        }
        if (token.StartsWith("F", StringComparison.OrdinalIgnoreCase)
            && int.TryParse(token[1..], out var fn) && fn is >= 1 and <= 12)
        {
            vk = (uint)(0x6F + fn);
            return true;
        }
        switch (token.ToLowerInvariant())
        {
            case "space": vk = 0x20; return true;
            case "tab": vk = 0x09; return true;
            case "enter": vk = 0x0D; return true;
            case "esc" or "escape": vk = 0x1B; return true;
            default: return false;
        }
    }

    private static string FormatKey(uint vk) => vk switch
    {
        >= 'A' and <= 'Z' => ((char)vk).ToString(),
        >= '0' and <= '9' => ((char)vk).ToString(),
        >= 0x70 and <= 0x7B => $"F{vk - 0x6F}",
        0x20 => "Space",
        0x09 => "Tab",
        0x0D => "Enter",
        0x1B => "Esc",
        _ => vk.ToString()
    };
}

public enum DockKeyboardMode
{
    Inactive,
    Navigation,
    SearchHandoff,
    Editing
}

public sealed partial class GlobalShortcutService : IDisposable
{
    private const int MaxHandoffBuffer = 32;
    private const long HandoffTimeoutMs = 350;

    private readonly Action _toggleDock;
    private readonly Action _openSettings;
    private readonly Action<uint, bool, bool>? _onDockNavigationKey;
    private readonly Action<long>? _onRequestSearchHandoff;
    private readonly Action<bool>? _onDockCtrlStateChanged;
    private readonly Win32Native.LowLevelKeyboardProc _callback;
    private readonly object _handoffLock = new();
    private readonly List<(ushort Vk, ushort Scan, bool IsKeyUp, bool IsExtended)> _handoffBuffer = [];
    private IntPtr _hook;
    private ParsedShortcut _openShortcut = new(false, true, false, false, 'C');
    private ParsedShortcut _settingsShortcut = new(false, true, false, false, 'X');
    private bool _takeOverWinV;
    private bool _suppressAltMenu;
    private volatile DockKeyboardMode _dockMode = DockKeyboardMode.Inactive;
    private long _handoffSessionId;
    private long _handoffStartedTick;
    private bool _disposed;

    public GlobalShortcutService(
        Window window,
        Action toggleDock,
        Action openSettings,
        Action<uint, bool, bool>? onDockNavigationKey = null,
        Action<long>? onRequestSearchHandoff = null,
        Action<bool>? onDockCtrlStateChanged = null)
    {
        _ = new WindowInteropHelper(window).Handle;
        _toggleDock = toggleDock;
        _openSettings = openSettings;
        _onDockNavigationKey = onDockNavigationKey;
        _onRequestSearchHandoff = onRequestSearchHandoff;
        _onDockCtrlStateChanged = onDockCtrlStateChanged;
        _callback = KeyboardHook;
        _hook = Win32Native.SetWindowsHookEx(Win32Native.WH_KEYBOARD_LL, _callback, IntPtr.Zero, 0);
        if (_hook == IntPtr.Zero)
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    }

    public void SetDockKeyboardMode(DockKeyboardMode mode)
    {
        lock (_handoffLock)
        {
            if (mode != DockKeyboardMode.SearchHandoff)
            {
                _handoffBuffer.Clear();
                _handoffSessionId++;
            }
            _dockMode = mode;
        }
    }

    public bool ConfirmSearchHandoff(long sessionId)
    {
        List<(ushort Vk, ushort Scan, bool IsKeyUp, bool IsExtended)> replay;
        lock (_handoffLock)
        {
            if (_dockMode != DockKeyboardMode.SearchHandoff || _handoffSessionId != sessionId)
                return false;
            replay = [.. _handoffBuffer];
            _handoffBuffer.Clear();
            _dockMode = DockKeyboardMode.Editing;
        }
        if (replay.Count > 0)
            Win32Native.ReplayPhysicalKeys(replay);
        return true;
    }

    public void CancelSearchHandoff(long? sessionId = null, DockKeyboardMode fallbackMode = DockKeyboardMode.Navigation)
    {
        lock (_handoffLock)
        {
            if (sessionId.HasValue && _handoffSessionId != sessionId.Value) return;
            _handoffBuffer.Clear();
            if (_dockMode == DockKeyboardMode.SearchHandoff)
                _dockMode = fallbackMode;
        }
    }

    public void Configure(RuntimeSettings settings)
    {
        if (ParsedShortcut.TryParse(settings.OpenShortcut, out var open))
            _openShortcut = open;
        if (ParsedShortcut.TryParse(settings.SettingsShortcut, out var cfg))
            _settingsShortcut = cfg;
        _takeOverWinV = settings.TakeOverWinV;
    }

    private IntPtr KeyboardHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0 || _disposed) return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
        var message = wParam.ToInt32();
        var data = Marshal.PtrToStructure<Win32Native.KBDLLHOOKSTRUCT>(lParam);

        // 放行本应用焦点交接重放的物理按键，避免递归捕获
        if (data.ExtraInfo == Win32Native.ReplayExtraInfoTag)
            return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);

        var isKeyUp = message is Win32Native.WM_KEYUP or Win32Native.WM_SYSKEYUP;
        var isKeyDown = message is Win32Native.WM_KEYDOWN or Win32Native.WM_SYSKEYDOWN;

        if (isKeyUp)
        {
            if (_suppressAltMenu && data.VkCode is Win32Native.VK_MENU or Win32Native.VK_LMENU or Win32Native.VK_RMENU)
            {
                _suppressAltMenu = false;
                Win32Native.SendNeutralKeyMask();
            }

            if (_dockMode == DockKeyboardMode.Navigation
                && data.VkCode is Win32Native.VK_CONTROL or Win32Native.VK_LCONTROL or Win32Native.VK_RCONTROL)
            {
                _onDockCtrlStateChanged?.Invoke(false);
            }
            else if (_dockMode == DockKeyboardMode.SearchHandoff)
            {
                if (TryBufferHandoffEvent(data, isKeyUp: true))
                    return (IntPtr)1;
            }
            return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
        }

        if (!isKeyDown)
            return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);

        var ctrl = IsPressed(Win32Native.VK_CONTROL);
        var alt = (data.Flags & Win32Native.LLKHF_ALTDOWN) != 0 || IsPressed(Win32Native.VK_MENU);
        var shift = IsPressed(Win32Native.VK_SHIFT);
        var win = IsPressed(Win32Native.VK_LWIN) || IsPressed(Win32Native.VK_RWIN);

        if (_takeOverWinV && win && !ctrl && !alt && !shift && data.VkCode == Win32Native.VK_V)
        {
            Application.Current.Dispatcher.BeginInvoke(_toggleDock);
            return (IntPtr)1;
        }

        if (Matches(_openShortcut, ctrl, alt, shift, win, data.VkCode))
        {
            if (alt) _suppressAltMenu = true;
            Application.Current.Dispatcher.BeginInvoke(_toggleDock);
            return (IntPtr)1;
        }

        if (Matches(_settingsShortcut, ctrl, alt, shift, win, data.VkCode))
        {
            if (alt) _suppressAltMenu = true;
            Application.Current.Dispatcher.BeginInvoke(_openSettings);
            return (IntPtr)1;
        }

        var mode = _dockMode;
        if (mode == DockKeyboardMode.SearchHandoff)
        {
            if (data.VkCode == Win32Native.VK_ESCAPE)
            {
                CancelSearchHandoff(fallbackMode: DockKeyboardMode.Navigation);
                if (_onDockNavigationKey is not null)
                {
                    Application.Current.Dispatcher.BeginInvoke(() => _onDockNavigationKey(Win32Native.VK_ESCAPE, false, false));
                    return (IntPtr)1;
                }
            }
            if (TryBufferHandoffEvent(data, isKeyUp: false))
                return (IntPtr)1;
        }
        else if (mode == DockKeyboardMode.Navigation)
        {
            if (data.VkCode is Win32Native.VK_CONTROL or Win32Native.VK_LCONTROL or Win32Native.VK_RCONTROL)
            {
                _onDockCtrlStateChanged?.Invoke(true);
                return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
            }

            if (_onDockNavigationKey is not null && IsDockNavigationKey(data.VkCode, ctrl, alt, win))
            {
                var vk = data.VkCode;
                Application.Current.Dispatcher.BeginInvoke(() => _onDockNavigationKey(vk, ctrl, shift));
                return (IntPtr)1;
            }

            if (_onRequestSearchHandoff is not null && !ctrl && !alt && !win && IsPrintableTextKey(data.VkCode))
            {
                long sessionId;
                lock (_handoffLock)
                {
                    _dockMode = DockKeyboardMode.SearchHandoff;
                    sessionId = ++_handoffSessionId;
                    _handoffStartedTick = Environment.TickCount64;
                    _handoffBuffer.Clear();
                    _handoffBuffer.Add(((ushort)data.VkCode, (ushort)data.ScanCode, false, (data.Flags & Win32Native.LLKHF_EXTENDED) != 0));
                }
                Application.Current.Dispatcher.BeginInvoke(() => _onRequestSearchHandoff(sessionId));
                return (IntPtr)1;
            }
        }

        return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
    }

    private bool TryBufferHandoffEvent(Win32Native.KBDLLHOOKSTRUCT data, bool isKeyUp)
    {
        lock (_handoffLock)
        {
            if (_dockMode != DockKeyboardMode.SearchHandoff) return false;
            if (Environment.TickCount64 - _handoffStartedTick > HandoffTimeoutMs)
            {
                _handoffBuffer.Clear();
                _dockMode = DockKeyboardMode.Navigation;
                return false;
            }
            if (!IsPrintableTextKey(data.VkCode)
                && data.VkCode is not (Win32Native.VK_BACK or Win32Native.VK_SPACE or Win32Native.VK_SHIFT or Win32Native.VK_LSHIFT or Win32Native.VK_RSHIFT))
            {
                return false;
            }
            if (_handoffBuffer.Count < MaxHandoffBuffer)
                _handoffBuffer.Add(((ushort)data.VkCode, (ushort)data.ScanCode, isKeyUp, (data.Flags & Win32Native.LLKHF_EXTENDED) != 0));
            return true;
        }
    }

    private static bool IsDockNavigationKey(uint vk, bool ctrl, bool alt, bool win)
    {
        if (alt || win) return false;
        if (vk == Win32Native.VK_ESCAPE) return true;
        if (!ctrl)
        {
            return vk is Win32Native.VK_LEFT or Win32Native.VK_RIGHT or Win32Native.VK_UP or Win32Native.VK_DOWN
                or Win32Native.VK_RETURN or Win32Native.VK_SPACE or Win32Native.VK_DELETE or Win32Native.VK_TAB;
        }
        return vk is (>= '0' and <= '9')
            or 'F' or 'P' or 'K' or 'Q' or 'N' or 'O' or 'M' or 'D' or 'T' or 'C'
            or Win32Native.VK_RETURN or Win32Native.VK_BACK or Win32Native.VK_OEM_COMMA;
    }

    private static bool IsPrintableTextKey(uint vk) =>
        vk is (>= '0' and <= '9')
            or (>= 'A' and <= 'Z')
            or (>= 0x60 and <= 0x69) // Numpad 0-9
            or 0x6A or 0x6B or 0x6D or 0x6E or 0x6F // Numpad * + - . /
            or (>= 0xBA and <= 0xC0) // ; = , - . / `
            or (>= 0xDB and <= 0xDF) // [ \ ] '
            or 0xE2;

    private static bool Matches(
        ParsedShortcut shortcut, bool ctrl, bool alt, bool shift, bool win, uint vk) =>
        shortcut.VirtualKey == vk
        && shortcut.Ctrl == ctrl
        && shortcut.Alt == alt
        && shortcut.Shift == shift
        && shortcut.Win == win;

    private static bool IsPressed(int vk) => (GetAsyncKeyState(vk) & 0x8000) != 0;

    [LibraryImport("user32.dll")]
    private static partial short GetAsyncKeyState(int virtualKey);

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_hook != IntPtr.Zero) Win32Native.UnhookWindowsHookEx(_hook);
        _hook = IntPtr.Zero;
        GC.SuppressFinalize(this);
    }
}

public static class UacHandoffService
{
    public static bool TargetNeedsElevation(IntPtr target) =>
        !Win32Native.IsCurrentProcessElevated() && Win32Native.IsWindowProcessElevated(target);

    public static bool RestartElevated()
    {
        var executable = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(executable)) return false;
        try
        {
            Process.Start(new ProcessStartInfo(executable)
            {
                UseShellExecute = true,
                Verb = "runas",
                Arguments = "--elevated-handoff"
            });
            return true;
        }
        catch (System.ComponentModel.Win32Exception)
        {
            return false;
        }
    }
}

public static class StartupRegistrationService
{
    private const string ValueName = "PurePaste";

    public static void Apply(bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run");
        if (!enabled)
        {
            key.DeleteValue(ValueName, false);
            return;
        }
        var executable = Environment.ProcessPath ?? throw new InvalidOperationException("executable_path_unavailable");
        key.SetValue(ValueName, $"\"{executable}\" --background");
    }
}
