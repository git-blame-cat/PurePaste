using System.Globalization;
using System.Windows.Media;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;

namespace PurePaste.Views;

/// <summary>Windows 视图层共享的画刷、字节、时间与平台图标格式化工具。</summary>
internal static class UiHelpers
{
    public static Brush FrozenBrush(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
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
