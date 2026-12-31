using System.Windows;
using System.Windows.Interop;
using Microsoft.Win32;
using PurePaste.Views;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfControl = System.Windows.Controls.Control;

namespace PurePaste.Platform;

/// <summary>
/// Windows 10/11 原生 DWM 暗色标题栏与材质服务：
/// - 浮窗（DockWindow / 气泡浮窗）使用 LiquidGlassBackdrop 提供 Win10/Win11 统一矢量抗锯齿大圆角毛玻璃与柔和阴影；
/// - 设置页与普通窗口使用 DWMSBT_MAINWINDOW (Mica)，在 Windows 10 或禁用透明时平滑回退到暗/浅色标题栏与实色背景。
/// </summary>
public static class WindowMaterialService
{
    // 缓存深色模式与系统透明开关（-1 未初始化 / 0 否 / 1 是），避免每次唤出重复同步读注册表
    private static int _cachedDarkMode = -1;
    private static int _cachedTransparency = -1;

    static WindowMaterialService()
    {
        SystemEvents.UserPreferenceChanged += (_, e) =>
        {
            if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle)
                InvalidateThemeCache();
        };
    }

    public static void InvalidateThemeCache()
    {
        Volatile.Write(ref _cachedDarkMode, -1);
        Volatile.Write(ref _cachedTransparency, -1);
    }

    public static bool Apply(IntPtr hwnd) => ApplyBackdrop(hwnd, Win32Native.DWMSBT_TRANSIENTWINDOW);

    public static bool ApplyMica(IntPtr hwnd) => ApplyBackdrop(hwnd, Win32Native.DWMSBT_MAINWINDOW);

    public static bool IsTransparencyAllowed() =>
        !SystemParameters.HighContrast
        && IsTransparencyEnabled()
        && Win32Native.DwmIsCompositionEnabled(out var composition) == 0
        && composition;

    public static void AttachMica(Window window)
    {
        UiHelpers.ApplyStandardTypography(window);

        void Refresh()
        {
            var hwnd = new WindowInteropHelper(window).Handle;
            if (hwnd == IntPtr.Zero) return;
            var mica = ApplyMica(hwnd);
            if (mica)
            {
                window.Background = WpfBrushes.Transparent;
            }
            else
            {
                window.SetResourceReference(WpfControl.BackgroundProperty, "ApplicationBackgroundBrush");
            }
        }

        void OnUserPreferenceChanged(object? sender, UserPreferenceChangedEventArgs e)
        {
            if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle)
            {
                window.Dispatcher.BeginInvoke(Refresh);
            }
        }

        if (new WindowInteropHelper(window).Handle != IntPtr.Zero)
        {
            Refresh();
        }
        else
        {
            window.SourceInitialized += (_, _) => Refresh();
        }

        SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;
        window.Closed += (_, _) => SystemEvents.UserPreferenceChanged -= OnUserPreferenceChanged;
    }

    public static bool IsDarkMode()
    {
        var cached = Volatile.Read(ref _cachedDarkMode);
        if (cached >= 0) return cached == 1;
        using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        var dark = Convert.ToInt32(key?.GetValue("AppsUseLightTheme", 1)) == 0;
        Volatile.Write(ref _cachedDarkMode, dark ? 1 : 0);
        return dark;
    }

    private static bool ApplyBackdrop(IntPtr hwnd, int targetBackdrop)
    {
        var darkValue = IsDarkMode() ? 1 : 0;
        _ = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkValue, sizeof(int));

        var forceNoMica = string.Equals(
            Environment.GetEnvironmentVariable("PUREPASTE_FORCE_NO_MICA"),
            "1",
            StringComparison.Ordinal);

        var backdropAllowed = !forceNoMica
            && Environment.OSVersion.Version.Build >= 22621
            && !SystemParameters.HighContrast
            && IsTransparencyEnabled()
            && Win32Native.DwmIsCompositionEnabled(out var composition) == 0
            && composition;

        var backdrop = backdropAllowed ? targetBackdrop : Win32Native.DWMSBT_NONE;
        var result = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_SYSTEMBACKDROP_TYPE, ref backdrop, sizeof(int));
        if (backdropAllowed && result != 0)
        {
            backdrop = Win32Native.DWMSBT_NONE;
            _ = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_SYSTEMBACKDROP_TYPE, ref backdrop, sizeof(int));
        }
        return backdropAllowed && result == 0;
    }

    private static bool IsTransparencyEnabled()
    {
        var cached = Volatile.Read(ref _cachedTransparency);
        if (cached >= 0) return cached == 1;
        using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        var enabled = Convert.ToInt32(key?.GetValue("EnableTransparency", 1)) != 0;
        Volatile.Write(ref _cachedTransparency, enabled ? 1 : 0);
        return enabled;
    }
}
