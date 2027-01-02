using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Threading;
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

public sealed partial class GlobalShortcutService : IDisposable
{
    private sealed record ShortcutConfig(ParsedShortcut Open, ParsedShortcut Settings, bool TakeOverWinV);

    private readonly Dispatcher _dispatcher;
    private readonly Action _toggleDock;
    private readonly Action _openSettings;
    private readonly Win32Native.LowLevelKeyboardProc _callback;
    private readonly Thread _hookThread;
    private readonly ManualResetEventSlim _ready = new();
    private IntPtr _hook;
    private uint _hookThreadId;
    private int _hookError;
    private volatile ShortcutConfig _config = new(
        new(false, true, false, false, 'C'),
        new(false, true, false, false, 'X'),
        false);
    private bool _suppressAltMenu;
    private volatile bool _disposed;

    public GlobalShortcutService(Window window, Action toggleDock, Action openSettings)
    {
        _ = new WindowInteropHelper(window).Handle;
        _dispatcher = window.Dispatcher;
        _toggleDock = toggleDock;
        _openSettings = openSettings;
        _callback = KeyboardHook;

        // 钩子必须运行在独立的轻量 Win32 消息循环线程上，避免 WPF UI 线程冷启动/渲染阻塞传导为系统级按键冻结
        _hookThread = new Thread(HookThreadLoop)
        {
            IsBackground = true,
            Name = "PurePaste Keyboard Hook",
            Priority = ThreadPriority.AboveNormal
        };
        _hookThread.Start();
        _ready.Wait();
        if (_hook == IntPtr.Zero)
            throw new System.ComponentModel.Win32Exception(_hookError);
    }

    public void Configure(RuntimeSettings settings)
    {
        var current = _config;
        var open = ParsedShortcut.TryParse(settings.OpenShortcut, out var parsedOpen) ? parsedOpen : current.Open;
        var cfg = ParsedShortcut.TryParse(settings.SettingsShortcut, out var parsedCfg) ? parsedCfg : current.Settings;
        _config = new ShortcutConfig(open, cfg, settings.TakeOverWinV);
    }

    private void HookThreadLoop()
    {
        _hookThreadId = Win32Native.GetCurrentThreadId();
        // 强制创建线程消息队列，确保 _ready.Set() 之后立即调用 PostThreadMessage(WM_QUIT) 必达
        _ = Win32Native.PeekMessage(out _, IntPtr.Zero, 0, 0, 0);
        var hook = Win32Native.SetWindowsHookEx(Win32Native.WH_KEYBOARD_LL, _callback, IntPtr.Zero, 0);
        _hook = hook;
        if (hook == IntPtr.Zero)
        {
            _hookError = Marshal.GetLastWin32Error();
            _ready.Set();
            return;
        }
        _ready.Set();

        while (!_disposed && Win32Native.GetMessage(out var msg, IntPtr.Zero, 0, 0) > 0)
        {
            Win32Native.TranslateMessage(ref msg);
            Win32Native.DispatchMessage(ref msg);
        }

        if (_hook != IntPtr.Zero)
        {
            Win32Native.UnhookWindowsHookEx(_hook);
            _hook = IntPtr.Zero;
        }
    }

    private IntPtr KeyboardHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0 || _disposed) return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
        var message = wParam.ToInt32();
        var data = Marshal.PtrToStructure<Win32Native.KBDLLHOOKSTRUCT>(lParam);

        if (message is Win32Native.WM_KEYUP or Win32Native.WM_SYSKEYUP)
        {
            if (_suppressAltMenu && data.VkCode is Win32Native.VK_MENU or Win32Native.VK_LMENU or Win32Native.VK_RMENU)
            {
                _suppressAltMenu = false;
                Win32Native.SendNeutralKeyMask();
            }
            return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
        }

        if (message is not (Win32Native.WM_KEYDOWN or Win32Native.WM_SYSKEYDOWN))
            return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);

        var ctrl = IsPressed(Win32Native.VK_CONTROL);
        var alt = (data.Flags & Win32Native.LLKHF_ALTDOWN) != 0 || IsPressed(Win32Native.VK_MENU);
        var shift = IsPressed(Win32Native.VK_SHIFT);
        var win = IsPressed(Win32Native.VK_LWIN) || IsPressed(Win32Native.VK_RWIN);
        var cfg = _config;

        if (cfg.TakeOverWinV && win && !ctrl && !alt && !shift && data.VkCode == Win32Native.VK_V)
        {
            _ = _dispatcher.BeginInvoke(_toggleDock, DispatcherPriority.Send);
            return (IntPtr)1;
        }

        if (Matches(cfg.Open, ctrl, alt, shift, win, data.VkCode))
        {
            if (alt) _suppressAltMenu = true;
            _ = _dispatcher.BeginInvoke(_toggleDock, DispatcherPriority.Send);
            return (IntPtr)1;
        }

        if (Matches(cfg.Settings, ctrl, alt, shift, win, data.VkCode))
        {
            if (alt) _suppressAltMenu = true;
            _ = _dispatcher.BeginInvoke(_openSettings, DispatcherPriority.Send);
            return (IntPtr)1;
        }

        return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
    }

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
        if (_hookThreadId != 0)
            _ = Win32Native.PostThreadMessage(_hookThreadId, Win32Native.WM_QUIT, IntPtr.Zero, IntPtr.Zero);
        if (_hookThread.IsAlive)
            _hookThread.Join(TimeSpan.FromMilliseconds(500));
        _ready.Dispose();
        GC.SuppressFinalize(this);
    }
}

public static class UacHandoffService
{
    public static bool TargetNeedsElevation(IntPtr target) =>
        !Win32Native.IsCurrentProcessElevated() && Win32Native.IsWindowProcessElevated(target);

    public static bool RestartElevated(string arg = "--elevated-handoff")
    {
        var executable = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(executable)) return false;
        try
        {
            Process.Start(new ProcessStartInfo(executable)
            {
                UseShellExecute = true,
                Verb = "runas",
                Arguments = arg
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
        key.SetValue(ValueName, $"\"{executable}\"");
    }
}
