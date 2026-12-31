using System.Collections.Concurrent;
using System.Globalization;
using System.Windows;
using System.Windows.Media;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;

namespace PurePaste.Views;

/// <summary>Windows 视图层共享的字体、画刷、字节、时间与平台图标格式化工具。</summary>
internal static class UiHelpers
{
    private static readonly ConcurrentDictionary<uint, SolidColorBrush> BrushCache = new();
    private static readonly Dictionary<(long W, long H, long R), Geometry> ContinuousRectCache = new();
    private static readonly FontFamily FallbackUiFontFamily = new("Microsoft YaHei UI, Segoe UI Variable Text, Segoe UI");
    private static readonly FontFamily FallbackMonoFontFamily = new("Consolas, Microsoft YaHei UI");

    public static FontFamily UiFontFamily =>
        Application.Current?.TryFindResource("PurePasteFontFamily") as FontFamily ?? FallbackUiFontFamily;

    public static FontFamily MonoFontFamily =>
        Application.Current?.TryFindResource("PurePasteMonoFontFamily") as FontFamily ?? FallbackMonoFontFamily;

    private static readonly Brush LightPrimaryText = FrozenBrush(Color.FromRgb(0x17, 0x17, 0x17));
    private static readonly Brush DarkPrimaryText = FrozenBrush(Color.FromRgb(0xF5, 0xF5, 0xF5));
    private static readonly Brush LightSecondaryText = FrozenBrush(Color.FromRgb(0x5C, 0x60, 0x66));
    private static readonly Brush DarkSecondaryText = FrozenBrush(Color.FromRgb(0xA6, 0xAA, 0xB0));
    private static readonly Brush LightMutedText = FrozenBrush(Color.FromRgb(0x78, 0x7D, 0x85));
    private static readonly Brush DarkMutedText = FrozenBrush(Color.FromRgb(0x8C, 0x91, 0x99));

    public static Brush PrimaryTextBrush(bool dark) => dark ? DarkPrimaryText : LightPrimaryText;
    public static Brush SecondaryTextBrush(bool dark) => dark ? DarkSecondaryText : LightSecondaryText;
    public static Brush MutedTextBrush(bool dark) => dark ? DarkMutedText : LightMutedText;

    public static void ApplyStandardTypography(Window window)
    {
        window.FontFamily = UiFontFamily;
        window.UseLayoutRounding = true;
        window.SnapsToDevicePixels = true;
        TextOptions.SetTextFormattingMode(window, TextFormattingMode.Display);
        TextOptions.SetTextRenderingMode(window, TextRenderingMode.ClearType);
    }

    public static Brush FrozenBrush(Color color)
    {
        var key = ((uint)color.A << 24) | ((uint)color.R << 16) | ((uint)color.G << 8) | color.B;
        if (BrushCache.TryGetValue(key, out var cached)) return cached;
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        if (BrushCache.Count < 512) BrushCache.TryAdd(key, brush);
        return brush;
    }

    // 用同一条连续圆角曲线裁剪卡片、预览玻璃和图片，按量化尺寸共享冻结几何避免重复构图。
    public static Geometry ContinuousRect(System.Windows.Size size, double radius)
    {
        var w = size.Width;
        var h = size.Height;
        if (!(w > 0 && h > 0)) return Geometry.Empty;

        var key = (
            (long)Math.Round(w * 100),
            (long)Math.Round(h * 100),
            (long)Math.Round(radius * 100));
        lock (ContinuousRectCache)
        {
            if (ContinuousRectCache.TryGetValue(key, out var cached)) return cached;
        }

        var span = Math.Min(radius * 1.5, Math.Min(w, h) / 2);
        var control = span * (4.6 / 24);
        var clip = new StreamGeometry();
        using (var path = clip.Open())
        {
            path.BeginFigure(new(span, 0), isFilled: true, isClosed: true);
            path.LineTo(new(w - span, 0), true, false);
            path.BezierTo(new(w - control, 0), new(w, control), new(w, span), true, false);
            path.LineTo(new(w, h - span), true, false);
            path.BezierTo(new(w, h - control), new(w - control, h), new(w - span, h), true, false);
            path.LineTo(new(span, h), true, false);
            path.BezierTo(new(control, h), new(0, h - control), new(0, h - span), true, false);
            path.LineTo(new(0, span), true, false);
            path.BezierTo(new(0, control), new(control, 0), new(span, 0), true, false);
        }
        clip.Freeze();

        lock (ContinuousRectCache)
        {
            if (ContinuousRectCache.Count >= 64) ContinuousRectCache.Clear();
            ContinuousRectCache[key] = clip;
        }
        return clip;
    }

    public static string PlatformToGlyph(string platform) => platform.ToLowerInvariant() switch
    {
        "android" => "Smartphone",
        "macos" => "Laptop",
        _ => "Monitor"
    };

    public static string FormatBytes(long bytes) =>
        bytes < 1024 ? $"{bytes} B"
        : bytes < 1024 * 1024 ? $"{bytes / 1024d:F1} KiB"
        : bytes < 1024L * 1024 * 1024 ? $"{bytes / 1024d / 1024d:F1} MiB"
        : $"{bytes / 1024d / 1024d / 1024d:F2} GiB";

    public static string FriendlyTime(string? value) =>
        !string.IsNullOrWhiteSpace(value)
        && DateTimeOffset.TryParse(value, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var dt)
            ? dt.ToLocalTime().ToString("MM-dd HH:mm:ss")
            : (value ?? "未知");

    public static string FriendlyCardTime(string value) =>
        DateTimeOffset.TryParse(value, out var time)
            ? time.ToLocalTime().ToString(
                time.LocalDateTime.Date == DateTime.Today
                    ? "HH:mm"
                    : time.Year == DateTime.Today.Year
                        ? "MM-dd HH:mm"
                        : "yyyy-MM-dd")
            : value;
}
