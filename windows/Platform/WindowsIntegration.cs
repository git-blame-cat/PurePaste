using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using Microsoft.Win32;
using PurePaste.Storage;

namespace PurePaste.Platform;

public static class WindowMaterialService
{
    public static bool Apply(IntPtr hwnd)
    {
        var dark = IsDarkMode();
        var darkValue = dark ? 1 : 0;
        _ = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkValue, sizeof(int));
        var acrylicAllowed = Environment.OSVersion.Version.Build >= 22621 && !SystemParameters.HighContrast && IsTransparencyEnabled() && Win32Native.DwmIsCompositionEnabled(out var composition) == 0 && composition;
        var backdrop = acrylicAllowed ? Win32Native.DWMSBT_TRANSIENTWINDOW : Win32Native.DWMSBT_NONE;
        var result = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_SYSTEMBACKDROP_TYPE, ref backdrop, sizeof(int));
        if (acrylicAllowed && result != 0)
        {
            backdrop = Win32Native.DWMSBT_NONE;
            _ = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_SYSTEMBACKDROP_TYPE, ref backdrop, sizeof(int));
        }
        return acrylicAllowed && result == 0;
    }

    private static bool IsTransparencyEnabled()
    {
        using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        return Convert.ToInt32(key?.GetValue("EnableTransparency", 1)) != 0;
    }

    private static bool IsDarkMode()
    {
        using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        return Convert.ToInt32(key?.GetValue("AppsUseLightTheme", 1)) == 0;
    }
}

public sealed partial class GlobalShortcutService : IDisposable
{
    private readonly IntPtr _window;
    private readonly Action _toggleDock;
    private readonly Action _openSettings;
    private readonly Win32Native.LowLevelKeyboardProc _callback;
    private IntPtr _hook;
    private string _openShortcut = "Alt+C";
    private string _settingsShortcut = "Alt+X";
    private bool _takeOverWinV;
    private bool _disposed;

    public GlobalShortcutService(Window window, Action toggleDock, Action openSettings)
    {
        _window = new WindowInteropHelper(window).Handle;
        _toggleDock = toggleDock;
        _openSettings = openSettings;
        _callback = KeyboardHook;
        _hook = Win32Native.SetWindowsHookEx(Win32Native.WH_KEYBOARD_LL, _callback, IntPtr.Zero, 0);
        if (_hook == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    }

    public void Configure(RuntimeSettings settings)
    {
        _openShortcut = settings.OpenShortcut;
        _settingsShortcut = settings.SettingsShortcut;
        _takeOverWinV = settings.TakeOverWinV;
    }

    private IntPtr KeyboardHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0 || _disposed) return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
        var message = wParam.ToInt32();
        if (message is not (Win32Native.WM_KEYDOWN or Win32Native.WM_SYSKEYDOWN)) return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
        var data = Marshal.PtrToStructure<Win32Native.KBDLLHOOKSTRUCT>(lParam);
        var altDown = (data.Flags & Win32Native.LLKHF_ALTDOWN) != 0;
        var winDown = (GetAsyncKeyState(Win32Native.VK_LWIN) & 0x8000) != 0 || (GetAsyncKeyState(Win32Native.VK_RWIN) & 0x8000) != 0;
        if (_takeOverWinV && winDown && data.VkCode == Win32Native.VK_V)
        {
            Application.Current.Dispatcher.BeginInvoke(_toggleDock);
            return (IntPtr)1;
        }
        if (altDown && Matches(_openShortcut, data.VkCode, "Alt"))
        {
            Application.Current.Dispatcher.BeginInvoke(_toggleDock);
            return (IntPtr)1;
        }
        if (altDown && Matches(_settingsShortcut, data.VkCode, "Alt"))
        {
            Application.Current.Dispatcher.BeginInvoke(_openSettings);
            return (IntPtr)1;
        }
        return Win32Native.CallNextHookEx(_hook, code, wParam, lParam);
    }

    private static bool Matches(string value, uint key, string modifier)
    {
        var parts = value.Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        return parts.Length == 2 && parts[0].Equals(modifier, StringComparison.OrdinalIgnoreCase) && parts[1].Length == 1 && char.ToUpperInvariant(parts[1][0]) == key;
    }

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
    public static bool TargetNeedsElevation(IntPtr target) => !Win32Native.IsCurrentProcessElevated() && Win32Native.IsWindowProcessElevated(target);

    public static bool RestartElevated()
    {
        var executable = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(executable)) return false;
        try
        {
            Process.Start(new ProcessStartInfo(executable) { UseShellExecute = true, Verb = "runas", Arguments = "--elevated-handoff" });
            return true;
        }
        catch (System.ComponentModel.Win32Exception) { return false; }
    }
}

public static class StartupRegistrationService
{
    private const string ValueName = "PurePaste";

    public static void Apply(bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run");
        if (!enabled) { key.DeleteValue(ValueName, false); return; }
        var executable = Environment.ProcessPath ?? throw new InvalidOperationException("executable_path_unavailable");
        key.SetValue(ValueName, $"\"{executable}\" --background");
    }
}
