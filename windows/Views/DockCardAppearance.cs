using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Effects;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;

namespace PurePaste.Views;

/// <summary>卡片条布局和卡片绘制共用的 DIP 尺寸。静态画刷和效果均冻结后共享。</summary>
public static class DockCardAppearance
{
    public const double CornerRadius = 16;
    public const double Lift = 12;
    public const double IconSize = 38;
    public static GridLength IconColumn => new(IconSize);
    public static GridLength ToolbarHeight => new(52);
    public static GridLength HeaderHeight => new(46);

    // 与 SwiftUI 的 2pt 壳边一致。上下间距由容器和卡片分别取整。
    private const double Shell = 2;
    private const double HalfGap = 8;
    public static Thickness ItemMargin => new(HalfGap, ToolbarHeight.Value + Shell, HalfGap, 0);
    public static Thickness FirstItemMargin => new(24, ItemMargin.Top, HalfGap, 0);
    public static Thickness BottomMargin => new(0, 0, 0, 10 + Shell);
    public static double WidthForStrip(double height) =>
        Math.Max(180, height - ItemMargin.Top - BottomMargin.Bottom - Shell);

    // 1:1 对齐 macOS（padding horizontal 6 / top 14 / bottom 1 + offset y 11）：光晕仅从卡片下方托起，顶部严禁外溢到顶栏上方。
    public static Thickness GlowMargin => new(6, 36, 6, -10);
    public static CornerRadius GlowCornerRadius => new(18);
    public static BlurEffect GlowBlur { get; } = CreateGlowBlur();

    private static BlurEffect CreateGlowBlur()
    {
        var blur = new BlurEffect { Radius = 48, RenderingBias = RenderingBias.Quality };
        blur.Freeze();
        return blur;
    }

    // 投影源内缩，保证实色底永远不进入半透明描边。
    public sealed record Shadow(Thickness Margin, DropShadowEffect Effect);
    private static readonly Shadow LightIdle = CreateShadow(0.05, 8, 1);
    private static readonly Shadow DarkIdle = CreateShadow(0.18, 8, 1);
    private static readonly Shadow LightHover = CreateShadow(0.09, 14, 2);
    private static readonly Shadow DarkHover = CreateShadow(0.30, 14, 2);
    private static readonly Shadow LightSelected = CreateShadow(0.20, 48, 14, true, Color.FromRgb(0x0F, 0x17, 0x2A));
    private static readonly Shadow DarkSelected = CreateShadow(0.56, 48, 14, true);

    public static Shadow ShadowFor(bool dark, bool selected, bool hovered)
    {
        if (selected) return dark ? DarkSelected : LightSelected;
        if (hovered) return dark ? DarkHover : LightHover;
        return dark ? DarkIdle : LightIdle;
    }

    private static Shadow CreateShadow(double opacity, double blur, double depth, bool selected = false, Color? color = null)
    {
        var effect = new DropShadowEffect
        {
            Color = color ?? Colors.Black, Opacity = opacity, BlurRadius = blur,
            ShadowDepth = depth, Direction = 270,
            RenderingBias = selected ? RenderingBias.Quality : RenderingBias.Performance
        };
        effect.Freeze();
        // 选中/悬停态投影源顶部内缩，配合向下 ShadowDepth 消除卡片顶栏上方的上溢暗影，同时保留下方与两侧的浮起阴影。
        var margin = selected
            ? new Thickness(3, 18, 3, 3)
            : (blur > 10 ? new Thickness(1, 6, 1, 1) : new Thickness(1));
        return new Shadow(margin, effect);
    }

    private static readonly Brush LightCardBg = UiHelpers.FrozenBrush(Color.FromRgb(0xFF, 0xFF, 0xFF));
    private static readonly Brush DarkCardBg = UiHelpers.FrozenBrush(Color.FromRgb(0x26, 0x26, 0x26));
    private static readonly Brush LightCheckerboard = CreateCheckerboard(Color.FromRgb(0xF4, 0xF4, 0xF5), Color.FromRgb(0xFF, 0xFF, 0xFF));
    private static readonly Brush DarkCheckerboard = CreateCheckerboard(Color.FromRgb(0x2B, 0x2B, 0x30), Color.FromRgb(0x23, 0x23, 0x27));
    private static readonly Brush LightOutline = UiHelpers.FrozenBrush(Color.FromArgb(0x0D, 0, 0, 0));
    private static readonly Brush DarkOutline = UiHelpers.FrozenBrush(Color.FromArgb(0x14, 255, 255, 255));

    public static Brush Surface(bool dark) => dark ? DarkCardBg : LightCardBg;
    public static Brush Checkerboard(bool dark) => dark ? DarkCheckerboard : LightCheckerboard;
    public static Brush Outline(bool dark) => dark ? DarkOutline : LightOutline;
    // 同一应用在历史记录中会出现多次。只共享冻结的画刷，限制外部配色占用的缓存空间。
    private static readonly Dictionary<(string Hex, bool Dark), (Brush Start, Brush Glow)> Accents = new();

    internal static (Brush Start, Brush Glow) AccentBrushes(string hex, bool dark)
    {
        lock (Accents)
        {
            if (Accents.TryGetValue((hex, dark), out var cached)) return cached;
            var accent = ParseAccentColor(hex);
            var glow = Color.FromArgb(dark ? (byte)0x80 : (byte)0x47, accent.R, accent.G, accent.B);
            if (Accents.Count >= 256) Accents.Clear();
            return Accents[(hex, dark)] = (UiHelpers.FrozenBrush(accent), UiHelpers.FrozenBrush(glow));
        }
    }

    private static Color ParseAccentColor(string hex)
    {
        try
        {
            if (System.Windows.Media.ColorConverter.ConvertFromString(hex) is Color c)
                return c;
        }
        catch { }
        return Color.FromRgb(0x25, 0x63, 0xEB);
    }

    private static Brush CreateCheckerboard(Color c1, Color c2)
    {
        var group = new DrawingGroup();
        group.Children.Add(new GeometryDrawing(UiHelpers.FrozenBrush(c2), null, new RectangleGeometry(new Rect(0, 0, 16, 16))));
        var darkSquares = new GeometryGroup();
        darkSquares.Children.Add(new RectangleGeometry(new Rect(0, 0, 8, 8)));
        darkSquares.Children.Add(new RectangleGeometry(new Rect(8, 8, 8, 8)));
        group.Children.Add(new GeometryDrawing(UiHelpers.FrozenBrush(c1), null, darkSquares));
        var brush = new DrawingBrush(group)
        {
            Viewport = new Rect(0, 0, 16, 16),
            ViewportUnits = BrushMappingMode.Absolute,
            // 以内容区底边为平铺原点，避免最后一排只露出与描边等宽的窄条。
            RelativeTransform = new TranslateTransform(0, 1),
            TileMode = TileMode.Tile
        };
        brush.Freeze();
        return brush;
    }
}
